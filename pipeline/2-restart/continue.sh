#!/bin/bash
# Makes the continuation folder of each named run of a variant that
# finished: beside the finished run, renamed RUN-incomplete, a folder
# RUN-continue<N> with the variant's continue.lmp as its input.lmp, set to
# add production loops from the restart file written at the run's end.
# Runs on a login node, not as a job. pipeline/2-restart/README.md is the
# runbook.
#
#   continue.sh STUDY VARIANT --root DIR --run GLOB [--run GLOB]...
#       --loops N [--dry-run]
#
# Which runs finished is what 1-simulate's check.sh says. stdout,
# tab-separated, one line per run that --run names: status, space, run,
# the continuation folder (or -), the restart file it reads (or -), the
# production loops it adds (or -), reason. The statuses:
#   NEW              the continuation folder is made
#   DRY              in a dry run: it would be made
#   NOT_CONTINUABLE  the run finished, and its newest part holds no
#                    restart file written at its end, or its run folder
#                    is one that assemble.sh put together
#   SKIP             the run is not complete; the reason gives its status
#   ERROR            the folder could not be made
# Exit codes: 0 every run done, 1 a run had an error, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
simulate="${here}/../1-simulate"

usage() {
    lab_die -c 2 "usage: continue.sh STUDY VARIANT --root DIR --run GLOB [--run GLOB]..." \
        "--loops N [--dry-run]"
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
root_arg="" dry_run=0 run_args=() loops=""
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
        --loops)
            (($# >= 2)) || usage
            loops="$2"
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
# No run is continued unless it is named, and by a stated number of loops.
((${#run_args[@]})) || lab_die -c 2 "name the runs to continue with --run GLOB"
[[ "${loops}" =~ ^[1-9][0-9]*$ ]] ||
    lab_die -c 2 "--loops is the number of production loops to add, 1 or more: '${loops}'"
loops=$((10#${loops}))

lab_study_conf conf "${study}" "${variant}"
lab_load_study "${study}" "${variant}"
VARIANT_DIR="$(dirname -- "${conf}")"
[[ -f "${VARIANT_DIR}/continue.lmp" ]] ||
    lab_die -c 2 "the variant ${study}/${variant} has no continue.lmp: its runs cannot be continued"
[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

sweep="$("${BASH}" "${simulate}/sweep.sh" "${study}" "${variant}")" || exit 2
declare -A replicate=()
while IFS=$'\t' read -r run i _; do
    replicate["${run}"]="${i}"
done < <(tail -n +2 <<<"${sweep}")
report="$("${BASH}" "${simulate}/check.sh" "${study}" "${variant}" --root "${ROOT}" "${run_args[@]}")" ||
    exit 2

# The loop length that continue.lmp itself sets, when it sets one.
continue_loop_steps="$(input_number "${VARIANT_DIR}/continue.lmp" loop_steps)" || continue_loop_steps=""

if ((dry_run)); then
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/continue.XXXXXX")"
    trap 'rm -rf -- "${scratch:?}"' EXIT
fi

failed=0
while IFS=$'\t' read -r status space run _ reason; do
    if [[ "${status}" != COMPLETE ]]; then
        printf 'SKIP\t%s\t%s\t-\t-\t-\t%s: %s\n' "${space}" "${run}" "${status}" "${reason}"
        continue
    fi
    parent="${ROOT}/simsAll/${space}-simsAll"
    i="${replicate[${run}]}"

    # A run folder that assemble.sh put together from parts is not
    # continued.
    if [[ -f "${parent}/${run}/assembled.tsv" ]]; then
        printf 'NOT_CONTINUABLE\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" \
            "assembled from its parts by assemble.sh, which this script does not continue"
        continue
    fi

    # The run's first part, whose input gives its loop length, and its
    # newest part, the one that finished: the run folder itself, or, of a
    # run with part folders, the last continuation, else the last restart.
    first="${run}"
    [[ -d "${parent}/${run}" ]] || first="${run}-incomplete"
    newest="${first}"
    n=0
    while [[ -d "${parent}/${run}-restart$((n + 1))" ]]; do
        n=$((n + 1))
        newest="${run}-restart${n}"
    done
    n=0
    while [[ -d "${parent}/${run}-continue$((n + 1))" ]]; do
        n=$((n + 1))
        newest="${run}-continue${n}"
    done
    folder="${run}-continue$((n + 1))"

    # continue.lmp runs its own loop_steps in every loop.
    input="${parent}/${first}/input.lmp"
    bad=""
    if [[ ! -f "${input}" ]]; then
        bad="no input.lmp in ${first}"
    elif ! loop_steps="$(input_number "${input}" loop_steps)"; then
        bad="${first}/input.lmp gives no whole number for loop_steps"
    elif [[ -n "${continue_loop_steps}" ]] && ((loop_steps != continue_loop_steps)); then
        bad="loop_steps is ${loop_steps} in ${first}/input.lmp and ${continue_loop_steps} in continue.lmp"
    fi
    if [[ -n "${bad}" ]]; then
        lab__error "${run}: ${bad}"
        printf 'ERROR\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" "${bad}"
        failed=1
        continue
    fi

    # The restart file: the one the newest part wrote at its end.
    if [[ ! -f "${parent}/${newest}/restart_after.i${i}" || ! -s "${parent}/${newest}/restart_after.i${i}" ]]; then
        printf 'NOT_CONTINUABLE\t%s\t%s\t-\t-\t-\t%s\n' "${space}" "${run}" \
            "no restart file restart_after.i${i} in ${newest}"
        continue
    fi
    from="${newest}"
    [[ "${from}" != "${run}" ]] || from="${run}-incomplete"
    restart_file="../${from}/restart_after.i${i}"

    if ((dry_run)); then
        tmp="${scratch}/${folder}"
    else
        tmp="${parent}/.${folder}.part.$$"
    fi
    made=NEW
    ((dry_run == 0)) || made=DRY
    if ! { mkdir -p -- "${tmp}/restarts" && {
        printf '# The continuation of %s by %s loops, written by 2-restart.\n' "${run}" "${loops}"
        printf 'variable restart_file string %s\n' "${restart_file}"
        printf 'variable nloop equal %s\n' "${loops}"
        "${BASH}" "${simulate}/header.sh" "${study}" "${variant}" continue.lmp "${run}" <<<"${sweep}" &&
            cat -- "${VARIANT_DIR}/continue.lmp"
    } >"${tmp}/input.lmp"; }; then
        made=ERROR bad="cannot write the continuation folder"
    elif ((dry_run == 0)); then
        # The finished run is renamed first, so that the restart file's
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
    printf '%s\t%s\t%s\t%s\t%s\t%s\t-\n' "${made}" "${space}" "${run}" "${folder}" "${restart_file}" "${loops}"
done <<<"${report}"
((dry_run == 0)) || lab_log "dry run: nothing was written or renamed under ${ROOT}"
exit "${failed}"
