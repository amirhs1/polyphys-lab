#!/bin/bash
# Submits 3-extract: extract.sh, then merge.sh once it has succeeded
# (--dependency=afterok). pipeline/3-extract/README.md is the runbook.
#
#   submit.sh STUDY VARIANT --root DIR [--list FILE] [--only extract|merge]
#             [--space SPACE]... [--member GLOB]...
#
# merge.sh is submitted only with a merge list (--list). With
# LAB_DRY_RUN=1 the sbatch commands are printed and nothing is submitted.
# Exit codes: 0 submitted, 1 sbatch failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: submit.sh STUDY VARIANT --root DIR [--list FILE]" \
        "[--only extract|merge] [--space SPACE]... [--member GLOB]..."
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root="" list="" only="" extract_args=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root="$2"
            shift 2
            ;;
        --list)
            (($# >= 2)) || usage
            list="$2"
            shift 2
            ;;
        --only)
            (($# >= 2)) || usage
            [[ "$2" == extract || "$2" == merge ]] || usage
            only="$2"
            shift 2
            ;;
        --space | --member)
            (($# >= 2)) || usage
            extract_args+=("$1" "$2")
            shift 2
            ;;
        *) usage ;;
    esac
done

lab_load_study "${study}" "${variant}"
[[ -n "${root}" && -d "${root}" ]] || lab_die -c 2 "--root is a study's root folder"
root="$(cd "${root}" && pwd -P)"
if [[ -n "${list}" ]]; then
    [[ -f "${list}" ]] || lab_die -c 2 "no merge list: ${list}"
    list="$(cd "$(dirname "${list}")" && pwd -P)/${list##*/}"
fi
[[ "${only}" != merge || -n "${list}" ]] || lab_die -c 2 "--only merge needs --list"

job=""
if [[ "${only}" != merge ]]; then
    out="$(lab_sbatch --parsable "${here}/extract.sh" "${study}" "${variant}" \
        --root "${root}" "${extract_args[@]}")" || exit 1
    printf '%s\n' "${out}"
    if [[ "${LAB_DRY_RUN:-}" == 1 ]]; then
        job="<extract job id>"
    else
        job="${out%%;*}"
        [[ "${job}" =~ ^[0-9]+$ ]] || lab_die "sbatch gave no job id: '${out}'"
        lab_log "extract.sh submitted as job ${job}"
    fi
fi
if [[ -n "${list}" && "${only}" != extract ]]; then
    dep=()
    [[ -z "${job}" ]] || dep=("--dependency=afterok:${job}")
    out="$(lab_sbatch --parsable "${dep[@]}" "${here}/merge.sh" "${study}" "${variant}" \
        --root "${root}" --list "${list}")" || exit 1
    printf '%s\n' "${out}"
    [[ "${LAB_DRY_RUN:-}" == 1 ]] || lab_log "merge.sh submitted as job ${out%%;*}"
fi
