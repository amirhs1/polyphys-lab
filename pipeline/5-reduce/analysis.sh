#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem-per-cpu=4G
#SBATCH --time=0-02:00
#SBATCH --job-name=analysis
#SBATCH --output=%x-%j.out
# 5-reduce, step 1: reduce every probe folder under probes/ to its
# analysis folders with the study's driver, one GNU parallel task per
# folder. pipeline/5-reduce/README.md is the runbook.
#
#   analysis.sh STUDY VARIANT --root DIR [--group GROUP]... [--space SPACE]...
#               [--dry-run]
#
# Exit codes: 0 every folder reduced, 1 a folder failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/${BASH_SOURCE[0]##*/}"

usage() {
    lab_die -c 2 "usage: analysis.sh STUDY VARIANT --root DIR [--group GROUP]..." \
        "[--space SPACE]... [--dry-run]"
}

# --- One probe folder, as GNU parallel calls it ----------------------------

# reduce_one ROOT SPACE GROUP: reduce probes/<SPACE>-<GROUP>-probe; print
# its index line; return 1 when the driver failed. The driver's stdout
# and stderr go to stderr.
reduce_one() {
    local root="$1" space="$2" group="$3" rc=0 status=OK
    local folder="${space}-${group}-probe"
    "${LAB_REDUCE_PYTHON:-python}" -m "polyphys_lab.${LAB_REDUCE_STUDY}.driver" \
        reduce-space --probe-dir "${root}/probes/${folder}" >&2 || rc=$?
    if ((rc != 0)); then
        status=ERROR
        lab__error "${folder}: the driver ended with exit code ${rc}"
    fi
    printf '%s\t%s\t%s\t%s\n' "${status}" "${space}" "${group}" "${folder}"
    [[ "${status}" == OK ]]
}

if [[ "${1-}" == --one ]]; then
    (($# == 4)) || lab_die -c 2 "--one takes ROOT SPACE GROUP"
    reduce_one "$2" "$3" "$4"
    exit
fi

# --- The job ---------------------------------------------------------------

lab_job_begin analysis

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" dry_run=0 groups=() spaces=()
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root_arg="$2"
            shift 2
            ;;
        --group)
            (($# >= 2)) || usage
            [[ "$2" =~ ^[A-Za-z0-9]+$ ]] || lab_die -c 2 "not a group name: '$2'"
            groups+=("$2")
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

# contains WORD [LIST...]: WORD is in LIST.
contains() {
    local word="$1" item
    shift
    for item in "$@"; do
        [[ "${item}" != "${word}" ]] || return 0
    done
    return 1
}

# in_filter WORD [LIST...]: WORD is in LIST, or LIST is empty.
in_filter() {
    (($# > 1)) || return 0
    contains "$@"
}

# The tasks, in a fixed order: one "<space>\t<group>" per probe folder
# named <space>-<group>-probe, within the filters. Any other folder is
# not reduced, and the job's log counts it.
tasks=() others=0
for dir in "${ROOT}"/probes/*/; do
    [[ -d "${dir}" ]] || continue
    dir="${dir%/}"
    name="${dir##*/}"
    if [[ ! "${name}" =~ ^([A-Za-z0-9.]+)-([A-Za-z0-9]+)-probe$ ]]; then
        others=$((others + 1))
        continue
    fi
    space="${BASH_REMATCH[1]}" group="${BASH_REMATCH[2]}"
    in_filter "${space}" "${spaces[@]}" || continue
    in_filter "${group}" "${groups[@]}" || continue
    tasks+=("${space}"$'\t'"${group}")
done
((others == 0)) ||
    lab_warn "${others} folders in ${ROOT}/probes are not <space>-<group>-probe and are not reduced"
found=()
for line in "${tasks[@]}"; do
    found+=("${line%%$'\t'*}")
done
for space in "${spaces[@]}"; do
    contains "${space}" "${found[@]}" ||
        lab_die -c 2 "no probe folder of the space ${space} in ${ROOT}/probes"
done
((${#tasks[@]})) || lab_die -c 2 "no probe folder to reduce in ${ROOT}/probes"
lab_log "${#tasks[@]} probe folders to reduce"

if ((dry_run)); then
    for line in "${tasks[@]}"; do
        printf 'DRY\t%s\t%s-%s-probe\n' "${line}" "${line%%$'\t'*}" "${line#*$'\t'}"
    done
    exit 0
fi

lab_load_cluster_conf
lab_python_env
python="${LAB_REDUCE_PYTHON:-python}"
command -v "${python}" >/dev/null || lab_die -c 2 "no Python found: ${python}"
command -v parallel >/dev/null || lab_die -c 2 "GNU parallel not found"

mkdir -p "${ROOT}/analysis"
index="${ROOT}/analysis/reduce-index.tsv"
[[ -s "${index}" ]] || printf 'status\tspace\tgroup\tprobe_folder\n' >"${index}"

# The joblog is named for the list of folders: the same command resumes
# its own tasks, skipping the folders done and redoing a failed one from
# its start; another list never reads it.
list_sum="$(printf '%s\n' "${tasks[@]}" | cksum | cut -d' ' -f1)"
joblog="${ROOT}/analysis/reduce-${list_sum}.joblog"
export LAB_REDUCE_STUDY="${study}" LAB_REDUCE_PYTHON="${python}"
rc=0
printf '%s\n' "${tasks[@]}" |
    parallel --will-cite --colsep '\t' --jobs "${SLURM_CPUS_PER_TASK:-1}" \
        --line-buffer --joblog "${joblog}" --resume-failed \
        -q "${BASH}" "${SELF}" --one "${ROOT}" '{1}' '{2}' |
    tee -a "${index}" || rc=$?
if ((rc != 0)); then
    lab__error "a probe folder failed; see the ERROR lines in ${index}"
    exit 1
fi
lab_log "every probe folder reduced; the index is ${index}"
