#!/bin/bash
# Says, for each run of a variant, whether it completed. Reads the run
# folders and changes nothing; 2-restart calls it too.
# pipeline/1-simulate/README.md is the runbook.
#
#   check.sh STUDY VARIANT --root DIR [--run GLOB]... [--sacct]
#
# stdout, tab-separated, one line per run: status, space, run, the
# production job (or -), reason. The statuses:
#   COMPLETE       the production job's line gives exit code 0, and
#                  log.lammps ends with LAMMPS's "Total wall time:" line
#   FAILED         a job line with another code; code 0 without that end
#                  of the log; a failed minimize job; or, with --sacct, a
#                  job that SLURM ended
#   UNFINISHED     submitted, with no job line yet: pending, running, or
#                  ended without one
#   NOT_SUBMITTED  no run folder, or no record of a submission in it
#   AMBIGUOUS      more than one run folder, or more than one slurm-*.out
#   LEGACY         a job line without the lab's begin block, whose code
#                  says nothing
# With --sacct, a job with no job line or a failed one is looked up in
# SLURM's accounting. Exit codes: 0 the report is written, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: check.sh STUDY VARIANT --root DIR [--run GLOB]... [--sacct]"
}

# job_state JOBID: the state of the job in SLURM's accounting, its first
# word; nothing when the accounting cannot be read.
job_state() {
    local line
    line="$(lab_job_state "$1" 2>/dev/null | head -n 1)" || true
    line="${line#*|}"
    line="${line%%|*}"
    printf '%s' "${line%% *}"
}

# classify DIR: sets STATUS, JOB, and REASON for the run folder DIR.
classify() {
    local dir="$1" path outs=() mins=() code state
    JOB="-"
    for path in "${dir}"/slurm-*.out; do
        [[ -f "${path}" ]] && outs+=("${path}")
    done
    for path in "${dir}"/minimize-*.out; do
        [[ -f "${path}" ]] && mins+=("${path}")
    done
    if ((${#outs[@]} > 1)); then
        STATUS=AMBIGUOUS REASON="${#outs[@]} SLURM outputs: ${outs[*]##*/}"
        return 0
    fi
    for path in "${mins[@]}"; do
        code="$(lab_last_status "${path}")"
        if [[ "${code}" =~ ^[0-9]+$ ]] && ((code != 0)); then
            STATUS=FAILED REASON="${path##*/}: exit code ${code}"
            return 0
        fi
    done
    if ((${#outs[@]} == 0)); then
        if [[ -s "${dir}/jobs.tsv" ]]; then
            JOB="$(awk -F'\t' '$1 == "production" { id = $2 } END { print (id == "" ? "-" : id) }' \
                "${dir}/jobs.tsv")"
            STATUS=UNFINISHED REASON="submitted; no slurm-*.out yet"
        elif ((${#mins[@]})); then
            STATUS=UNFINISHED REASON="a minimize output and no slurm-*.out"
        else
            STATUS=NOT_SUBMITTED REASON="no record of a submission"
        fi
        return 0
    fi
    path="${outs[0]}"
    [[ "${path##*/}" =~ ^slurm-([0-9]+(_[0-9]+)?)\.out$ ]] && JOB="${BASH_REMATCH[1]}"
    code="$(lab_last_status "${path}")"
    case "${code}" in
        legacy)
            STATUS=LEGACY REASON="a job line without a begin block in ${path##*/}"
            ;;
        none)
            STATUS=UNFINISHED REASON="no job line in ${path##*/}"
            if ((use_sacct)) && [[ "${JOB}" != - ]]; then
                state="$(job_state "${JOB}")"
                case "${state}" in
                    "") REASON+="; no state in SLURM's accounting" ;;
                    PENDING | RUNNING | REQUEUED | RESIZING | SUSPENDED | COMPLETING)
                        REASON+="; SLURM state ${state}"
                        ;;
                    *) STATUS=FAILED REASON+="; SLURM state ${state}" ;;
                esac
            fi
            ;;
        0)
            if [[ -f "${dir}/log.lammps" ]] &&
                [[ "$(tail -n 1 -- "${dir}/log.lammps")" == "Total wall time:"* ]]; then
                STATUS=COMPLETE REASON="-"
            else
                STATUS=FAILED REASON="exit code 0, but log.lammps does not end with Total wall time"
            fi
            ;;
        *)
            STATUS=FAILED REASON="exit code ${code}"
            if ((use_sacct)) && [[ "${JOB}" != - ]]; then
                state="$(job_state "${JOB}")"
                [[ -z "${state}" ]] || REASON+="; SLURM state ${state}"
            fi
            ;;
    esac
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" globs=() use_sacct=0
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
        --sacct)
            use_sacct=1
            shift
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

declare -A tally=()
matched=0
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
    dirs=()
    for dir in "${ROOT}"/simsAll/*-simsAll/"${run}"; do
        [[ -d "${dir}" ]] && dirs+=("${dir}")
    done
    space="-" JOB="-"
    if ((${#dirs[@]} == 0)); then
        STATUS=NOT_SUBMITTED REASON="no run folder"
    elif ((${#dirs[@]} > 1)); then
        STATUS=AMBIGUOUS REASON="${#dirs[@]} run folders"
    else
        space="${dirs[0]%/*}"
        space="${space##*/}"
        space="${space%-simsAll}"
        classify "${dirs[0]}"
    fi
    tally["${STATUS}"]=$((${tally[${STATUS}]:-0} + 1))
    printf '%s\t%s\t%s\t%s\t%s\n' "${STATUS}" "${space}" "${run}" "${JOB}" "${REASON}"
done
((matched)) || lab_die -c 2 "no run of ${study}/${variant} matches --run"
summary=""
for status in COMPLETE FAILED UNFINISHED NOT_SUBMITTED AMBIGUOUS LEGACY; do
    summary+=" ${status} ${tally[${status}]:-0}"
done
lab_log "runs:${summary}"
