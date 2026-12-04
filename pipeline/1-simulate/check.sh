#!/bin/bash
# Says, for each run of a variant, whether it completed. Reads the run
# folders and changes nothing; 2-restart calls it too. A run that
# 2-restart took over has the status of its newest part folder, which
# the reason then names. A run folder that 2-restart's assemble.sh put
# together from the parts holds the record assembled.tsv, and is COMPLETE.
# pipeline/1-simulate/README.md is the runbook.
#
#   check.sh STUDY VARIANT --root DIR [--run GLOB]... [--sacct]
#
# stdout, tab-separated, one line per run: status, space, run, the
# production job (or -), reason. The statuses:
#   COMPLETE       the production job's line gives exit code 0, and
#                  log.lammps ends with LAMMPS's "Total wall time:" line;
#                  or the run folder holds an assembly record
#   FAILED         a job line with another code; code 0 without that end
#                  of the log; a failed minimize job; or, with --sacct, a
#                  job that SLURM ended
#   UNFINISHED     submitted, with no job line yet: pending, running, or
#                  ended without one
#   NOT_SUBMITTED  no run folder, or no record of a submission in it
#   AMBIGUOUS      more than one run folder, or more than one slurm-*.out,
#                  or part folders that are not one first part, its
#                  restarts, and its continuations, or a run folder beside
#                  them without a record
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

# assembled DIR: the run folder DIR holds an assembly record; sets PARTS
# to the number of part folders it names. Returns 1 without a record, and
# 2 when the file is not one.
assembled() {
    PARTS=0
    [[ -f "$1/assembled.tsv" ]] || return 1
    PARTS="$(awk -F'\t' 'NR == 1 { if ($0 != "file\thow\tpart\tsource") exit; next }
                         NF == 4 && !seen[$3]++ { n++ }
                         END { print n + 0 }' "$1/assembled.tsv")"
    ((PARTS > 0)) || return 2
}

# locate RUN: sets FOLDER to the folder that says the run's status: its
# run folder, or the newest part of a run that 2-restart took over
# (RUN-incomplete, then RUN-restart1, RUN-restart2, ..., then
# RUN-continue1, RUN-continue2, ...). A run folder with an assembly
# record says it with or without the parts beside it. Where the folders
# of the run cannot be read as one of these, FOLDER is empty, and STATUS
# and REASON are set.
locate() {
    local run="$1" dir part n max=0 cmax=0 whole=() stopped=() other=() parents=()
    local -A restart=() continuation=()
    FOLDER=""
    for dir in "${ROOT}"/simsAll/*-simsAll/"${run}" "${ROOT}"/simsAll/*-simsAll/"${run}"-*; do
        [[ -d "${dir}" ]] || continue
        part="${dir##*/}"
        part="${part#"${run}"}"
        if [[ -z "${part}" ]]; then
            whole+=("${dir}")
        elif [[ "${part}" == -incomplete ]]; then
            stopped+=("${dir}")
        elif [[ "${part}" =~ ^-restart([1-9][0-9]*)$ && -z "${restart[${BASH_REMATCH[1]}]+x}" ]]; then
            n="${BASH_REMATCH[1]}"
            restart["${n}"]="${dir}"
            ((n <= max)) || max="${n}"
        elif [[ "${part}" =~ ^-continue([1-9][0-9]*)$ && -z "${continuation[${BASH_REMATCH[1]}]+x}" ]]; then
            n="${BASH_REMATCH[1]}"
            continuation["${n}"]="${dir}"
            ((n <= cmax)) || cmax="${n}"
        else
            other+=("${dir##*/}")
        fi
        parents+=("${dir%/*}")
    done
    STATUS=AMBIGUOUS
    if ((${#parents[@]} == 0)); then
        STATUS=NOT_SUBMITTED REASON="no run folder"
    elif ((${#other[@]})); then
        REASON="not the name of a part, or a part found twice: ${other[*]}"
    elif ((${#whole[@]} > 1)); then
        REASON="${#whole[@]} run folders"
    elif ((${#stopped[@]} + ${#restart[@]} + ${#continuation[@]} == 0)) || [[ -f "${whole[0]:-}/assembled.tsv" ]]; then
        FOLDER="${whole[0]}"
    elif ((${#whole[@]})); then
        REASON="a run folder beside its part folders"
    elif ((${#stopped[@]} != 1)); then
        REASON="${#stopped[@]} folders ${run}-incomplete"
    elif ((${#restart[@]} != max)); then
        REASON="the restart folders are not numbered 1 to ${max}"
    elif ((${#continuation[@]} != cmax)); then
        REASON="the continuation folders are not numbered 1 to ${cmax}"
    elif [[ -n "$(printf '%s\n' "${parents[@]}" | sort -u | tail -n +2)" ]]; then
        REASON="the part folders are in more than one space"
    elif ((cmax)); then
        FOLDER="${continuation[${cmax}]}"
    elif ((max)); then
        FOLDER="${restart[${max}]}"
    else
        FOLDER="${stopped[0]}"
    fi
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
    space="-" JOB="-"
    locate "${run}"
    if [[ -n "${FOLDER}" ]]; then
        space="${FOLDER%/*}"
        space="${space##*/}"
        space="${space%-simsAll}"
        rc=0
        assembled "${FOLDER}" || rc=$?
        if ((rc == 0)); then
            STATUS=COMPLETE REASON="assembled from ${PARTS} parts"
        elif ((rc == 2)); then
            STATUS=AMBIGUOUS REASON="assembled.tsv is not an assembly record"
        else
            classify "${FOLDER}"
        fi
        if [[ "${FOLDER##*/}" != "${run}" ]]; then
            [[ "${REASON}" != - ]] || REASON=""
            REASON+="${REASON:+ }(in ${FOLDER##*/})"
        fi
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
