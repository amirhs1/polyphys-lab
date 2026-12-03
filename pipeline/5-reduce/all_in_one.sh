#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --time=0-02:00
#SBATCH --job-name=allInOne
#SBATCH --output=%x-%j.out
# 5-reduce, step 2: build the study's allInOne tables from the analysis
# folders of its spaces, with one call of the study's driver.
# pipeline/5-reduce/README.md is the runbook.
#
#   all_in_one.sh STUDY VARIANT --root DIR [--space SPACE]... [--dry-run]
#
# Exit codes: 0 the tables built, 1 the driver failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
    lab_die -c 2 "usage: all_in_one.sh STUDY VARIANT --root DIR [--space SPACE]..." \
        "[--dry-run]"
}

lab_job_begin allInOne

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" dry_run=0 spaces=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root_arg="$2"
            shift 2
            ;;
        --space)
            (($# >= 2)) || usage
            [[ "$2" =~ ^[A-Za-z0-9.]+$ ]] || lab_die -c 2 "not a space name: '$2'"
            spaces+=("$2")
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        *) usage ;;
    esac
done

lab_load_study "${study}" "${variant}"
[[ -n "${root_arg}" ]] || usage
[[ -d "${root_arg}" ]] || lab_die -c 2 "no such folder: ${root_arg}"
ROOT="$(cd "${root_arg}" && pwd -P)"
[[ -d "${ROOT}/probes" ]] ||
    lab_die -c 2 "${ROOT} holds no probes/; --root is a study's root"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    lab_die -c 2 "${ROOT} is inside a git working tree; refusing to write there"
fi

# The Python environment of the driver, and the spec's polymer group, the
# group whose tables the driver gathers.
lab_load_cluster_conf
lab_python_env
python="${LAB_REDUCE_PYTHON:-python}"
command -v "${python}" >/dev/null || lab_die -c 2 "no Python found: ${python}"
group="$("${python}" -c 'import importlib, sys
print(importlib.import_module(f"polyphys_lab.{sys.argv[1]}.spec").SPEC.group)' \
    "${study}")" || lab_die -c 2 "cannot read the group of the spec of ${study}"
[[ "${group}" =~ ^[A-Za-z0-9]+$ ]] || lab_die -c 2 "not a group: '${group}'"
lab_log "the spec's polymer group is ${group}"

# The spaces, by name: those given, else every space with a probe folder
# of the polymer group, the same folders that step 1 reduces.
if ((${#spaces[@]} == 0)); then
    for dir in "${ROOT}/probes/"*"-${group}-probe/"; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/}"
        dir="${dir##*/}"
        space="${dir%"-${group}-probe"}"
        [[ "${space}" =~ ^[A-Za-z0-9.]+$ ]] || continue
        spaces+=("${space}")
    done
fi
((${#spaces[@]})) ||
    lab_die -c 2 "no probe folder of the group ${group} in ${ROOT}/probes"
lab_log "${#spaces[@]} spaces to gather"

if ((dry_run)); then
    for space in "${spaces[@]}"; do
        ens=no
        [[ ! -d "${ROOT}/analysis/${space}-${group}-ens" ]] || ens=yes
        printf 'DRY\t%s\t%s-%s-ens\t%s\n' "${space}" "${space}" "${group}" "${ens}"
    done
    exit 0
fi

args=()
for space in "${spaces[@]}"; do
    args+=(--space "${space}")
done
rc=0
"${python}" -m "polyphys_lab.${study}.driver" all-in-one --out-root "${ROOT}" \
    "${args[@]}" >&2 || rc=$?
if ((rc != 0)); then
    lab__error "the driver ended with exit code ${rc}"
    exit 1
fi
lab_log "the allInOne tables of ${#spaces[@]} spaces are in ${ROOT}/allInOne"
