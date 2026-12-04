#!/bin/bash
# Submits the restart folders that prepare.sh made, and the continuation
# folders that continue.sh made, that have no job yet: 1-simulate's
# production.sh, from the folder, with the cores and memory of the run's
# size class and a time estimated from the speed of the job whose restart
# file the folder reads. pipeline/2-restart/README.md is the runbook.
#
#   submit.sh STUDY VARIANT --root DIR [--run GLOB]... [--margin FACTOR]
#   submit.sh STUDY VARIANT --root DIR [--run GLOB]... --assemble
#
# With --assemble it submits one job instead, assemble.sh, which puts the
# parts of the restarted runs that ran to their end together, and prints
# the job's id.
#
# The time is the steps to run, over the mean speed in that job's
# log.lammps, times FACTOR (1.30 unless given), and never above the size
# class's time; without a speed it is the size class's time. With
# LAB_DRY_RUN=1 the sbatch commands are printed, and nothing is submitted
# or written. stdout, tab-separated, one line per run with part folders:
# status (SUBMITTED, SKIP, ERROR, or DRY), run, the part folder, the job,
# cores, memory per core, time, and where the time is from (estimate or
# size class). Exit codes: 0 every run submitted or skipped, 1 a run
# failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
simulate="$(cd "${here}/../1-simulate" && pwd -P)"

usage() {
    lab_die -c 2 "usage: submit.sh STUDY VARIANT --root DIR [--run GLOB]..." \
        "[--margin FACTOR | --assemble]"
}

# input_value FILE NAME: what FILE's first definition of the variable
# NAME gives it; nothing when there is none.
input_value() {
    sed 's/#.*//' "$1" | awk -v name="$2" '$1 == "variable" && $2 == name { print $4; exit }'
}

# minutes TIME: a SLURM time limit in minutes, a part of a minute counted
# as one.
minutes() {
    local t="$1" days=0 a b c
    if [[ "${t}" == *-* ]]; then
        days="${t%%-*}" t="${t#*-}"
        IFS=: read -r a b c <<<"${t}"
    else
        IFS=: read -r a b c <<<"${t}"
        if [[ -z "${b}" ]]; then
            b="${a}" a=0
        elif [[ -z "${c}" ]]; then
            c="${b}" b="${a}" a=0
        fi
    fi
    echo $((10#${days} * 1440 + 10#${a} * 60 + 10#${b:-0} + (10#${c:-0} > 0)))
}

# speed LOG: the mean of the timesteps per second on the Performance
# lines of a LAMMPS log, without the first; nothing when the log has
# fewer than two.
speed() {
    [[ -f "$1" ]] || return 0
    awk '$1 == "Performance:" {
            for (k = 3; k <= NF; k++)
                if ($k ~ /^timesteps\/s,?$/) {
                    if (seen++) { sum += $(k - 1); count++ }
                    break
                }
        }
        END { if (count && sum > 0) printf "%.6f", sum / count }' "$1"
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
root_arg="" globs=() margin=1.30 assemble=0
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
        --margin)
            (($# >= 2)) || usage
            margin="$2"
            shift 2
            ;;
        --assemble)
            assemble=1
            shift
            ;;
        *) usage ;;
    esac
done
[[ -n "${root_arg}" ]] || usage
[[ "${margin}" =~ ^[1-9][0-9]*([.][0-9]+)?$ ]] ||
    lab_die -c 2 "--margin is a factor of 1 or more: '${margin}'"
lab_load_study "${study}" "${variant}"
[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

if ((assemble)); then
    run_args=()
    for glob in "${globs[@]}"; do
        run_args+=(--run "${glob}")
    done
    submit_job "${here}/assemble.sh" "${study}" "${variant}" --root "${ROOT}" "${run_args[@]}" ||
        exit 1
    printf '%s\n' "${JOB}"
    [[ "${LAB_DRY_RUN:-}" == 1 ]] || lab_log "assemble.sh submitted as job ${JOB}"
    exit 0
fi

sweep="$("${BASH}" "${simulate}/sweep.sh" "${study}" "${variant}")" || exit 2
mapfile -t lines <<<"${sweep}"
# The tables of resources are checked before any job is submitted.
"${BASH}" "${simulate}/resources.sh" "${study}" "${variant}" --minimize >/dev/null || exit 2

failed=0 matched=0 found=0
for line in "${lines[@]:1}"; do
    run="${line%%$'\t'*}"
    if ((${#globs[@]})); then
        keep=0
        for glob in "${globs[@]}"; do
            # shellcheck disable=SC2053  # a glob, on purpose
            [[ "${run}" == ${glob} ]] && keep=1
        done
        ((keep)) || continue
    fi
    matched=1

    # Only a run that prepare.sh or continue.sh took over has a folder
    # RUN-incomplete.
    parents=()
    for dir in "${ROOT}"/simsAll/*-simsAll/"${run}-incomplete"; do
        [[ -d "${dir}" ]] && parents+=("${dir%/*}")
    done
    ((${#parents[@]})) || continue
    found=1
    if ((${#parents[@]} > 1)); then
        lab__error "${run}: ${#parents[@]} folders ${run}-incomplete under ${ROOT}/simsAll"
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi
    parent="${parents[0]}"
    # The newest part: the last continuation, else the last restart.
    n=0 kind=restart
    while [[ -d "${parent}/${run}-restart$((n + 1))" ]]; do
        n=$((n + 1))
    done
    if [[ -d "${parent}/${run}-continue1" ]]; then
        n=1 kind=continue
        while [[ -d "${parent}/${run}-continue$((n + 1))" ]]; do
            n=$((n + 1))
        done
    fi
    folder="${run}-${kind}${n}"
    dir="${parent}/${folder}"
    if ((n == 0)) || [[ ! -f "${dir}/input.lmp" ]]; then
        lab__error "${run}: no restart folder with an input.lmp beside ${run}-incomplete; prepare.sh makes it"
        printf 'ERROR\t%s\t-\t-\t-\t-\t-\t-\n' "${run}"
        failed=1
        continue
    fi

    # A part that was submitted is never submitted again here.
    outputs=()
    for path in "${dir}"/jobs.tsv "${dir}"/slurm-*.out; do
        [[ -e "${path}" ]] && outputs+=("${path##*/}")
    done
    if ((${#outputs[@]})); then
        lab_log "${folder}: already submitted (${outputs[*]}); skipped"
        printf 'SKIP\t%s\t%s\t-\t-\t-\t-\t-\n' "${run}" "${folder}"
        continue
    fi

    # Cores and memory: the run's size class.
    rc=0
    class_line="$("${BASH}" "${simulate}/resources.sh" "${study}" "${variant}" "${run}" <<<"${sweep}")" || rc=$?
    ((rc != 2)) || exit 2
    if ((rc)); then
        printf 'ERROR\t%s\t%s\t-\t-\t-\t-\t-\n' "${run}" "${folder}"
        failed=1
        continue
    fi
    IFS=$'\t' read -r -a class <<<"${class_line}"

    # The time: the steps to run over the speed of the job whose restart
    # file this folder reads. A restart's last loop has its own length; a
    # continuation's loops all have loop_steps steps.
    restart_file="$(input_value "${dir}/input.lmp" restart_file)"
    nloop="$(input_value "${dir}/input.lmp" nloop)"
    loop_steps="$(input_value "${dir}/input.lmp" loop_steps)"
    if [[ "${kind}" == restart ]]; then
        last="$(input_value "${dir}/input.lmp" last_loop_steps)"
        file_pattern='^\.\./[A-Za-z0-9.-]+/restarts/[A-Za-z0-9.]+$'
        needs="restart_file, nloop, last_loop_steps, and loop_steps"
    else
        last="${loop_steps}"
        file_pattern='^\.\./[A-Za-z0-9.-]+/restart_after\.i[0-9]+$'
        needs="restart_file, nloop, and loop_steps"
    fi
    if [[ ! "${restart_file}" =~ ${file_pattern} ||
        ! "${nloop}" =~ ^[1-9][0-9]*$ || ! "${last}" =~ ^[1-9][0-9]*$ ||
        ! "${loop_steps}" =~ ^[1-9][0-9]*$ ]]; then
        lab__error "${folder}: input.lmp does not give ${needs}"
        printf 'ERROR\t%s\t%s\t-\t-\t-\t-\t-\n' "${run}" "${folder}"
        failed=1
        continue
    fi
    stopped="${restart_file#../}"
    stopped="${parent}/${stopped%%/*}"
    if [[ ! -s "${dir}/${restart_file}" ]]; then
        lab__error "${folder}: no restart file ${restart_file}"
        printf 'ERROR\t%s\t%s\t-\t-\t-\t-\t-\n' "${run}" "${folder}"
        failed=1
        continue
    fi
    left=$(((10#${nloop} - 1) * 10#${loop_steps} + 10#${last}))
    limit="$(minutes "${class[2]}")"
    rate="$(speed "${stopped}/log.lammps")"
    time="${class[2]}" basis="size class"
    if [[ -n "${rate}" ]]; then
        need="$(awk -v left="${left}" -v rate="${rate}" -v margin="${margin}" \
            'BEGIN { m = left / rate * margin / 60; n = int(m); if (n < m) n++; if (n < 1) n = 1; printf "%d", n }')"
        if ((need < limit)); then
            time="$(printf '%d-%02d:%02d' $((need / 1440)) $((need % 1440 / 60)) $((need % 60)))"
            basis="estimate"
        fi
    fi

    status=SUBMITTED job="-"
    [[ "${LAB_DRY_RUN:-}" != 1 ]] || status=DRY
    if submit_job --chdir="${dir}" --job-name="${folder}" \
        --output="${dir}/slurm-%j.out" --nodes=1 --ntasks="${class[0]}" \
        --mem-per-cpu="${class[1]}" --time="${time}" \
        "${simulate}/production.sh" "${study}" "${variant}"; then
        job="${JOB}"
        # The record of the submission, beside the part's files.
        [[ "${LAB_DRY_RUN:-}" == 1 ]] ||
            printf 'production\t%s\t%s\n' "${job}" "$(lab__now)" >>"${dir}/jobs.tsv"
    else
        status=ERROR failed=1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${status}" "${run}" "${folder}" "${job}" \
        "${class[0]}" "${class[1]}" "${time}" "${basis}"
done
((matched)) || lab_die -c 2 "no run of ${study}/${variant} matches --run"
((found)) || lab_log "no run of ${study}/${variant} has a restart folder or a continuation folder"
exit "${failed}"
