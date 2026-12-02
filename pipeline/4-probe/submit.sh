#!/bin/bash
# Submits 4-probe: probe.sh, one job for one group of a study.
# pipeline/4-probe/README.md is the runbook.
#
#   submit.sh STUDY VARIANT --root DIR --group GROUP [--space SPACE]...
#
# With LAB_DRY_RUN=1 the sbatch command is printed and nothing is
# submitted. Exit codes: 0 submitted, 1 sbatch failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: submit.sh STUDY VARIANT --root DIR --group GROUP" \
        "[--space SPACE]..."
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root="" group="" probe_args=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root="$2"
            shift 2
            ;;
        --group)
            (($# >= 2)) || usage
            [[ "$2" =~ ^[A-Za-z0-9]+$ ]] || lab_die -c 2 "not a group name: '$2'"
            group="$2"
            shift 2
            ;;
        --space)
            (($# >= 2)) || usage
            probe_args+=("$1" "$2")
            shift 2
            ;;
        *) usage ;;
    esac
done

lab_load_study "${study}" "${variant}"
[[ -n "${group}" ]] || usage
[[ -n "${root}" && -d "${root}" ]] || lab_die -c 2 "--root is a study's root folder"
root="$(cd "${root}" && pwd -P)"

out="$(lab_sbatch --parsable "--job-name=probe-${group}" "${here}/probe.sh" \
    "${study}" "${variant}" --root "${root}" --group "${group}" "${probe_args[@]}")" || exit 1
printf '%s\n' "${out}"
[[ "${LAB_DRY_RUN:-}" == 1 ]] || lab_log "probe.sh submitted as job ${out%%;*}"
