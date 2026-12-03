#!/bin/bash
# Submits 5-reduce: analysis.sh, then all_in_one.sh once it has succeeded
# (--dependency=afterok). pipeline/5-reduce/README.md is the runbook.
#
#   submit.sh STUDY VARIANT --root DIR [--group GROUP]... [--space SPACE]...
#             [--only analysis|allInOne]
#
# all_in_one.sh gets the same --space list as analysis.sh, and is
# cancelled by SLURM if analysis.sh fails (--kill-on-invalid-dep=yes).
# With LAB_DRY_RUN=1 the sbatch commands are printed and nothing is
# submitted. Exit codes: 0 submitted, 1 sbatch failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: submit.sh STUDY VARIANT --root DIR [--group GROUP]..." \
        "[--space SPACE]... [--only analysis|allInOne]"
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root="" only="" group_args=() space_args=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root="$2"
            shift 2
            ;;
        --group)
            (($# >= 2)) || usage
            group_args+=("$1" "$2")
            shift 2
            ;;
        --space)
            (($# >= 2)) || usage
            space_args+=("$1" "$2")
            shift 2
            ;;
        --only)
            (($# >= 2)) || usage
            [[ "$2" == analysis || "$2" == allInOne ]] || usage
            only="$2"
            shift 2
            ;;
        *) usage ;;
    esac
done

lab_load_study "${study}" "${variant}"
[[ -n "${root}" && -d "${root}" ]] || lab_die -c 2 "--root is a study's root folder"
root="$(cd "${root}" && pwd -P)"
[[ "${only}" != allInOne || ${#group_args[@]} -eq 0 ]] ||
    lab_die -c 2 "--group applies to analysis.sh only"

job=""
if [[ "${only}" != allInOne ]]; then
    out="$(lab_sbatch --parsable "${here}/analysis.sh" "${study}" "${variant}" \
        --root "${root}" "${group_args[@]}" "${space_args[@]}")" || exit 1
    printf '%s\n' "${out}"
    if [[ "${LAB_DRY_RUN:-}" == 1 ]]; then
        job="<analysis job id>"
    else
        job="${out%%;*}"
        [[ "${job}" =~ ^[0-9]+$ ]] || lab_die "sbatch gave no job id: '${out}'"
        lab_log "analysis.sh submitted as job ${job}"
    fi
fi
if [[ "${only}" != analysis ]]; then
    dep=()
    [[ -z "${job}" ]] || dep=("--dependency=afterok:${job}" --kill-on-invalid-dep=yes)
    out="$(lab_sbatch --parsable "${dep[@]}" "${here}/all_in_one.sh" "${study}" \
        "${variant}" --root "${root}" "${space_args[@]}")" || exit 1
    printf '%s\n' "${out}"
    [[ "${LAB_DRY_RUN:-}" == 1 ]] || lab_log "all_in_one.sh submitted as job ${out%%;*}"
fi
