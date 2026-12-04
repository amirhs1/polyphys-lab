#!/bin/bash
# Submits a variant's runs, each from its run folder: minimize.sh where the
# folder holds a minimize input, then production.sh once it has succeeded
# (--dependency=afterok). A run's resources are its size class's, from
# resources.sh. pipeline/1-simulate/README.md is the runbook.
#
#   submit.sh STUDY VARIANT --root DIR [--run GLOB]...
#
# With LAB_DRY_RUN=1 the sbatch commands are printed, and nothing is
# submitted or written. stdout, tab-separated, one line per run: status
# (SUBMITTED, SKIP, ERROR, or DRY), run, the minimize job (or -), the
# production job, cores, memory per core, time. Exit codes: 0 every run
# submitted or skipped, 1 a run failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: submit.sh STUDY VARIANT --root DIR [--run GLOB]..."
}

# submit_job: lab_sbatch --parsable with the given arguments. Sets JOB to
# the job's id, or to a placeholder in a dry run, where the command goes
# to stderr.
submit_job() {
    local out
    out="$(lab_sbatch --parsable "$@")" || return 1
    if [[ "${LAB_DRY_RUN:-}" == 1 ]]; then
        printf '%s\n' "${out}" >&2
        JOB="<job id>"
        return 0
    fi
    JOB="${out%%;*}"
    [[ "${JOB}" =~ ^[0-9]+$ ]] || {
        lab__error "sbatch gave no job id: '${out}'"
        return 1
    }
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" globs=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root_arg="$2"
            shift 2
            ;;
        --run)
            (($# >= 2)) || usage
            globs+=("$2")
            shift 2
            ;;
        *) usage ;;
    esac
done
[[ -n "${root_arg}" ]] || usage

[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

sweep="$("${BASH}" "${here}/sweep.sh" "${study}" "${variant}")" || exit 2
mapfile -t lines <<<"${sweep}"
# The tables of resources are checked before any job is submitted.
minimize_line="$("${BASH}" "${here}/resources.sh" "${study}" "${variant}" --minimize)" || exit 2
IFS=$'\t' read -r -a minimize <<<"${minimize_line}"

failed=0 matched=0
for line in "${lines[@]:1}"; do
    IFS=$'\t' read -r -a f <<<"${line}"
    run="${f[0]}"
    if ((${#globs[@]})); then
        keep=0
        for glob in "${globs[@]}"; do
            # shellcheck disable=SC2053  # a glob, on purpose
            [[ "${run}" == ${glob} ]] && keep=1
        done
        ((keep)) || continue
    fi
    matched=1

    dirs=()
    for dir in "${ROOT}"/simsAll/*-simsAll/"${run}"; do
        [[ -d "${dir}" ]] && dirs+=("${dir}")
    done
    if ((${#dirs[@]} == 0)); then
        # A run that 2-restart took over has part folders and no run folder.
        for dir in "${ROOT}"/simsAll/*-simsAll/"${run}"-*; do
            [[ -d "${dir}" ]] && dirs+=("${dir##*/}")
        done
        if ((${#dirs[@]})); then
            lab_log "${run}: restarted (${dirs[*]}); skipped"
            printf 'SKIP\t%s\t-\t-\t-\t-\t-\n' "${run}"
            continue
        fi
    fi
    if ((${#dirs[@]} != 1)); then
        lab__error "${run}: ${#dirs[@]} run folders under ${ROOT}/simsAll; generate.sh makes the one"
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi
    dir="${dirs[0]}"
    # A run folder put together from a restarted run's parts holds no job.
    if [[ -f "${dir}/assembled.tsv" ]]; then
        lab_log "${run}: restarted and assembled; skipped"
        printf 'SKIP\t%s\t-\t-\t-\t-\t-\n' "${run}"
        continue
    fi
    if [[ ! -f "${dir}/input.lmp" ]]; then
        lab__error "${run}: no input.lmp in ${dir}"
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi

    # A run that was submitted is never submitted again here.
    outputs=()
    for path in "${dir}"/jobs.tsv "${dir}"/slurm-*.out "${dir}"/minimize-*.out; do
        [[ -e "${path}" ]] && outputs+=("${path##*/}")
    done
    if ((${#outputs[@]})); then
        lab_log "${run}: already submitted (${outputs[*]}); skipped"
        printf 'SKIP\t%s\t-\t-\t-\t-\t-\n' "${run}"
        continue
    fi

    # The size class.
    rc=0
    class_line="$("${BASH}" "${here}/resources.sh" "${study}" "${variant}" "${run}" <<<"${sweep}")" || rc=$?
    ((rc != 2)) || exit 2
    if ((rc)); then
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi
    IFS=$'\t' read -r -a class <<<"${class_line}"

    min_job="-" pro_job="-" status=SUBMITTED dep=()
    [[ "${LAB_DRY_RUN:-}" != 1 ]] || status=DRY
    if [[ -f "${dir}/minimize_initial_config.lmp" ]]; then
        if submit_job --chdir="${dir}" --job-name="${run}" \
            --output="${dir}/minimize-%j.out" --ntasks=1 \
            --mem-per-cpu="${minimize[1]}" --time="${minimize[2]}" \
            "${here}/minimize.sh" "${study}" "${variant}"; then
            min_job="${JOB}"
            dep=("--dependency=afterok:${JOB}" --kill-on-invalid-dep=yes)
        else
            status=ERROR
        fi
    fi
    if [[ "${status}" != ERROR ]]; then
        if submit_job --chdir="${dir}" --job-name="${run}" \
            --output="${dir}/slurm-%j.out" --nodes=1 --ntasks="${class[0]}" \
            --mem-per-cpu="${class[1]}" --time="${class[2]}" "${dep[@]}" \
            "${here}/production.sh" "${study}" "${variant}"; then
            pro_job="${JOB}"
        else
            status=ERROR
        fi
    fi
    # The record of the submission, beside the run's files.
    if [[ "${LAB_DRY_RUN:-}" != 1 && "${min_job}${pro_job}" != "--" ]]; then
        {
            [[ "${min_job}" == - ]] || printf 'minimize\t%s\t%s\n' "${min_job}" "$(lab__now)"
            [[ "${pro_job}" == - ]] || printf 'production\t%s\t%s\n' "${pro_job}" "$(lab__now)"
        } >>"${dir}/jobs.tsv"
    fi
    [[ "${status}" != ERROR ]] || failed=1
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${status}" "${run}" "${min_job}" "${pro_job}" "${class[@]}"
done
((matched)) || lab_die -c 2 "no run of ${study}/${variant} matches --run"
exit "${failed}"
