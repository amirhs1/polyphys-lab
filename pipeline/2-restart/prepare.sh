#!/bin/bash
# Makes the restart folder of each run of a variant that stopped: beside
# the stopped run, renamed RUN-incomplete, a folder RUN-restart<N> with
# the variant's restart.lmp as its input.lmp, set to go on from the
# latest restart file written at the start of a production loop. Runs on
# a login node, not as a job. pipeline/2-restart/README.md is the runbook.
#
#   prepare.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]
#
# Which runs stopped is what 1-simulate's check.sh --sacct says. stdout,
# tab-separated, one line per run: status, space, run, the restart folder
# (or -), the restart file it reads (or -), the production loops left (or
# -), reason. The statuses:
#   NEW              the restart folder is made
#   DRY              in a dry run: it would be made
#   NOT_RESTARTABLE  the run failed, and no restart file can be used, or
#                    the part that failed is a continuation
#   SKIP             the run did not fail; the reason gives its status
#   ERROR            the folder could not be made
# Exit codes: 0 every run done, 1 a run had an error, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
simulate="${here}/../1-simulate"

usage() {
    lab_die -c 2 "usage: prepare.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]"
}

# input_number FILE NAME: the whole number that FILE's first index or
# equal definition of the variable NAME gives it; fails when there is none.
input_number() {
    local value
    value="$(sed 's/#.*//' "$1" | awk -v name="$2" \
        '$1 == "variable" && $2 == name && ($3 == "index" || $3 == "equal") { print $4; exit }')"
    [[ "${value}" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$((10#${value}))"
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" dry_run=0 run_args=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root_arg="$2"
            shift 2
            ;;
        --run)
            (($# >= 2)) || usage
            run_args+=(--run "$2")
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        *) usage ;;
    esac
done
[[ -n "${root_arg}" ]] || usage

unset EQUILIBRATION_STEPS
lab_study_conf conf "${study}" "${variant}"
lab_load_study "${study}" "${variant}"
VARIANT_DIR="$(dirname -- "${conf}")"
[[ -f "${VARIANT_DIR}/restart.lmp" ]] ||
    lab_die -c 2 "the variant ${study}/${variant} has no restart.lmp: its runs cannot be restarted"
lab_require EQUILIBRATION_STEPS
read -r -a eq_names <<<"${EQUILIBRATION_STEPS}"
for name in "${eq_names[@]}"; do
    [[ "${name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ||
        lab_die -c 2 "not a variable name in EQUILIBRATION_STEPS: '${name}'"
done
[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

sweep="$("${BASH}" "${simulate}/sweep.sh" "${study}" "${variant}")" || exit 2
declare -A replicate=()
while IFS=$'\t' read -r run i _; do
    replicate["${run}"]="${i}"
done < <(tail -n +2 <<<"${sweep}")
report="$("${BASH}" "${simulate}/check.sh" "${study}" "${variant}" --root "${ROOT}" --sacct "${run_args[@]}")" ||
    exit 2

# The loop length that restart.lmp itself sets, when it sets one.
restart_loop_steps="$(input_number "${VARIANT_DIR}/restart.lmp" loop_steps)" || restart_loop_steps=""

if ((dry_run)); then
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/prepare.XXXXXX")"
    trap 'rm -rf -- "${scratch:?}"' EXIT
fi

failed=0
while IFS=$'\t' read -r status space run _ reason; do
    if [[ "${status}" != FAILED ]]; then
        printf 'SKIP\t%s\t%s\t-\t-\t-\t%s: %s\n' "${space}" "${run}" "${status}" "${reason}"
        continue
    fi
    parent="${ROOT}/simsAll/${space}-simsAll"
    i="${replicate[${run}]}"

    # A continuation that stopped is not restarted here: its loops are
    # not those of the stopped run's timeline.
    if [[ -d "${parent}/${run}-continue1" ]]; then
        printf 'NOT_RESTARTABLE\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" \
            "its newest part is a continuation, which this stage does not restart"
        continue
    fi

    # The run's parts, oldest first: the stopped run, then its restarts.
    first="${run}"
    [[ -d "${parent}/${run}-incomplete" ]] && first="${run}-incomplete"
    parts=("${first}")
    n=0
    while [[ -d "${parent}/${run}-restart$((n + 1))" ]]; do
        n=$((n + 1))
        parts+=("${run}-restart${n}")
    done
    folder="${run}-restart$((n + 1))"

    # The production timeline, from the stopped run's own input: it starts
    # at step S, after the equilibration, and has n_loops loops of
    # loop_steps steps.
    input="${parent}/${first}/input.lmp"
    start=0 bad=""
    if [[ ! -f "${input}" ]]; then
        bad="no input.lmp in ${first}"
    else
        for name in "${eq_names[@]}"; do
            steps="$(input_number "${input}" "${name}")" || bad="${first}/input.lmp gives no whole number for ${name}"
            [[ -n "${bad}" ]] || start=$((start + steps))
        done
        n_loops="$(input_number "${input}" n_loops)" || bad="${first}/input.lmp gives no whole number for n_loops"
        loop_steps="$(input_number "${input}" loop_steps)" || bad="${first}/input.lmp gives no whole number for loop_steps"
        [[ -n "${bad}" ]] || ((n_loops > 0 && loop_steps > 0)) || bad="${first}/input.lmp gives no loop to run"
        # restart.lmp runs its own loop_steps in every loop but the last.
        [[ -n "${bad}" || -z "${restart_loop_steps}" ]] || ((loop_steps == restart_loop_steps)) ||
            bad="loop_steps is ${loop_steps} in ${first}/input.lmp and ${restart_loop_steps} in restart.lmp"
    fi
    if [[ -n "${bad}" ]]; then
        lab__error "${run}: ${bad}"
        printf 'ERROR\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" "${bad}"
        failed=1
        continue
    fi

    # The restart file: in the newest part that has one, the latest file
    # written at the start of a production loop that is still to run.
    from="" step=-1
    for ((k = ${#parts[@]} - 1; k >= 0 && step < 0; k--)); do
        for path in "${parent}/${parts[k]}/restarts/restart.${i}".*; do
            [[ -f "${path}" && -s "${path}" ]] || continue
            at="${path##*.}"
            [[ "${at}" =~ ^[0-9]+$ ]] || continue
            at=$((10#${at}))
            ((at >= start && (at - start) % loop_steps == 0)) || continue
            ((at < start + n_loops * loop_steps && at > step)) || continue
            step="${at}" from="${parts[k]}"
        done
    done
    if ((step < 0)); then
        printf 'NOT_RESTARTABLE\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" \
            "no restart file at the start of a production loop that is still to run"
        continue
    fi
    [[ "${from}" != "${run}" ]] || from="${run}-incomplete"
    restart_file="../${from}/restarts/restart.${i}.${step}"
    nloop=$((n_loops - (step - start) / loop_steps))

    if ((dry_run)); then
        tmp="${scratch}/${folder}"
    else
        tmp="${parent}/.${folder}.part.$$"
    fi
    made=NEW
    ((dry_run == 0)) || made=DRY
    if ! { mkdir -p -- "${tmp}/restarts" && {
        printf '# The restart of %s from step %s, written by 2-restart.\n' "${run}" "${step}"
        printf 'variable restart_file string %s\n' "${restart_file}"
        printf 'variable nloop equal %s\n' "${nloop}"
        printf 'variable last_loop_steps equal %s\n' "${loop_steps}"
        "${BASH}" "${simulate}/header.sh" "${study}" "${variant}" restart.lmp "${run}" <<<"${sweep}" &&
            cat -- "${VARIANT_DIR}/restart.lmp"
    } >"${tmp}/input.lmp"; }; then
        made=ERROR bad="cannot write the restart folder"
    elif ((dry_run == 0)); then
        # The stopped run is renamed first, so that the restart file's
        # path holds; nothing is overwritten.
        if [[ "${first}" == "${run}" ]]; then
            if [[ -e "${parent}/${run}-incomplete" ]] ||
                ! mv -- "${parent}/${run}" "${parent}/${run}-incomplete"; then
                made=ERROR bad="cannot rename ${run} to ${run}-incomplete"
            fi
        fi
        if [[ "${made}" != ERROR ]]; then
            if [[ -e "${parent}/${folder}" ]] || ! mv -- "${tmp}" "${parent}/${folder}"; then
                made=ERROR bad="cannot make ${folder}"
            fi
        fi
    fi
    if ((dry_run == 0)) && [[ -e "${tmp}" ]]; then
        rm -rf -- "${tmp:?}"
    fi
    if [[ "${made}" == ERROR ]]; then
        lab__error "${run}: ${bad}"
        printf 'ERROR\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" "${bad}"
        failed=1
        continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t-\n' "${made}" "${space}" "${run}" "${folder}" "${restart_file}" "${nloop}"
done <<<"${report}"
((dry_run == 0)) || lab_log "dry run: nothing was written or renamed under ${ROOT}"
exit "${failed}"
