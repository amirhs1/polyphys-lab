#!/bin/bash
# Submits a variant's runs, each from its run folder: minimize.sh where the
# folder holds a minimize input, then production.sh once it has succeeded
# (--dependency=afterok). A run's resources are its size class's, from the
# variant's study.conf. pipeline/1-simulate/README.md is the runbook.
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

# keyword_value NAME KEYWORD: the whole number that follows KEYWORD in a
# run's name, where KEYWORD starts the name or follows a digit; nothing
# when there is none.
keyword_value() {
    [[ "$1" =~ (^|[0-9])$2([0-9]+)([^0-9.]|\.[^0-9]|$) ]] || return 0
    printf '%s' "$((10#${BASH_REMATCH[2]}))"
}

# check_resources WHAT CORES MEMORY TIME: refuse a row that sbatch could
# not take.
check_resources() {
    [[ "${2-}" =~ ^[1-9][0-9]*$ && "${3-}" =~ ^[1-9][0-9]*[KMGT]?$ &&
        "${4-}" =~ ^([0-9]+-)?[0-9]+(:[0-9]+){0,2}$ ]] ||
        lab_die -c 2 "$1 is not cores, memory per core, and time: '${*:2}'"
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

unset RESOURCES NOCROWD_RESOURCES MINIMIZE_RESOURCES PARTICLE_COLUMNS CROWD_KEYWORD
lab_load_study "${study}" "${variant}"
lab_require PARTICLE_COLUMNS NOCROWD_RESOURCES MINIMIZE_RESOURCES
if [[ "$(declare -p RESOURCES 2>/dev/null)" != "declare -a"* ]] || ((${#RESOURCES[@]} == 0)); then
    lab_die -c 2 "study.conf sets no RESOURCES rows"
fi
[[ "${CROWD_KEYWORD:-}" =~ ^[A-Za-z]*$ ]] ||
    lab_die -c 2 "not a keyword in study.conf: '${CROWD_KEYWORD}'"
for row in "${RESOURCES[@]}"; do
    read -r -a r <<<"${row}"
    [[ "${r[0]-}" =~ ^[0-9]+$ ]] || lab_die -c 2 "not a RESOURCES row: '${row}'"
    check_resources "the RESOURCES row '${row}'" "${r[@]:1}"
done
read -r -a nocrowd <<<"${NOCROWD_RESOURCES}"
check_resources NOCROWD_RESOURCES "${nocrowd[@]}"
read -r -a minimize <<<"${MINIMIZE_RESOURCES}"
check_resources MINIMIZE_RESOURCES "${minimize[@]}"

[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

sweep="$("${BASH}" "${here}/sweep.sh" "${study}" "${variant}")" || exit 2
mapfile -t lines <<<"${sweep}"
IFS=$'\t' read -r -a head <<<"${lines[0]}"
columns=("${head[@]:2}")
read -r -a pcols <<<"${PARTICLE_COLUMNS[*]}"
particle_at=()
for name in "${pcols[@]}"; do
    found=""
    for k in "${!columns[@]}"; do
        [[ "${columns[k]}" != "${name}" ]] || found="${k}"
    done
    [[ -n "${found}" ]] || lab_die -c 2 "PARTICLE_COLUMNS names ${name}, which is no column of SWEEP"
    particle_at+=("${found}")
done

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
    if ((${#dirs[@]} != 1)); then
        lab__error "${run}: ${#dirs[@]} run folders under ${ROOT}/simsAll; generate.sh makes the one"
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi
    dir="${dirs[0]}"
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
    count=0 bad=""
    for k in "${particle_at[@]}"; do
        value="${f[k + 2]}"
        [[ "${value}" =~ ^[0-9]+$ ]] || bad="${columns[k]}='${value}'"
        [[ -n "${bad}" ]] || count=$((count + 10#${value}))
    done
    class=()
    if [[ -n "${bad}" ]]; then
        lab__error "${run}: not a particle count: ${bad}"
    elif [[ -n "${CROWD_KEYWORD:-}" && "$(keyword_value "${run}" "${CROWD_KEYWORD}")" == 0 ]]; then
        class=("${nocrowd[@]}")
    else
        for row in "${RESOURCES[@]}"; do
            read -r -a r <<<"${row}"
            if ((count <= r[0])); then
                class=("${r[@]:1}")
                break
            fi
        done
        ((${#class[@]})) || lab__error "${run}: no RESOURCES row holds ${count} particles"
    fi
    if ((${#class[@]} == 0)); then
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi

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
