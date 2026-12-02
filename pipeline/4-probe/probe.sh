#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=32
#SBATCH --mem-per-cpu=3G
#SBATCH --time=3-00:00
#SBATCH --job-name=probe
#SBATCH --output=%x-%j.out
# 4-probe: probe every dump of one group under trjs/ with the study's
# driver, one GNU parallel task per dump. pipeline/4-probe/README.md is
# the runbook.
#
#   probe.sh STUDY VARIANT --root DIR --group GROUP [--space SPACE]...
#            [--dry-run]
#
# Exit codes: 0 every task done, 1 a task or a run failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/${BASH_SOURCE[0]##*/}"

# What the driver's stderr holds when a check of the data file failed.
TOPOLOGY_CHECK_ERE='TopologyCheckError|check [0-9]+ \([^)]*\) failed'

usage() {
    lab_die -c 2 "usage: probe.sh STUDY VARIANT --root DIR --group GROUP" \
        "[--space SPACE]... [--dry-run]"
}

# is_run_name NAME: a run's name holds no "_" and no "-".
is_run_name() {
    [[ -n "$1" && "$1" != *_* && "$1" != *-* && "$1" != .* ]]
}

# keyword_value NAME KEYWORD: the whole number that follows KEYWORD in
# NAME, where KEYWORD starts the name or follows a value's last digit;
# nothing when NAME has no such keyword or its value is no whole number.
keyword_value() {
    [[ "$1" =~ (^|[0-9])$2([0-9]+)([^0-9.]|\.[^0-9]|$) ]] || return 0
    printf '%s' "$((10#${BASH_REMATCH[2]}))"
}

# crowder_free_run DIR RUN: the one other run in DIR with no crowders and
# RUN's replicate that has its data file; nothing when the study names no
# keywords, or when no run or more than one fits.
crowder_free_run() {
    local dir="$1" run="$2" crowd="${LAB_PROBE_CROWD_KEYWORD:-}"
    local replicate="${LAB_PROBE_REPLICATE_KEYWORD:-}" want path name found=()
    [[ -n "${crowd}" && -n "${replicate}" ]] || return 0
    want="$(keyword_value "${run}" "${replicate}")"
    [[ -n "${want}" ]] || return 0
    for path in "${dir}"/*/; do
        name="${path%/}"
        name="${name##*/}"
        [[ "${name}" != "${run}" ]] || continue
        is_run_name "${name}" || continue
        [[ "$(keyword_value "${name}" "${crowd}")" == 0 ]] || continue
        [[ "$(keyword_value "${name}" "${replicate}")" == "${want}" ]] || continue
        [[ -f "${path}${name}.all.data" ]] || continue
        found+=("${name}")
    done
    ((${#found[@]} == 1)) || return 0
    printf '%s' "${found[0]}"
}

# --- One dump, as GNU parallel calls it ------------------------------------

# drive DATA: call the driver on the task's dump with the data file DATA.
# The driver's stdout goes to stderr; its stderr goes there too and is
# kept in ERR. Returns the driver's code.
drive() {
    local rc=0
    local cmd=("${LAB_PROBE_PYTHON:-python}" -m "polyphys_lab.${LAB_PROBE_STUDY}.driver"
        probe --dump "${dump_path}" --topology "$1" --whole "${whole}"
        --group "${LAB_PROBE_GROUP}" --out-root "${root}")
    [[ "${drop}" != 1 ]] || cmd+=(--drop-last-frame)
    { ERR="$("${cmd[@]}" 2>&1 >&3)" || rc=$?; } 3>&2
    [[ -z "${ERR}" ]] || printf '%s\n' "${ERR}" >&2
    return "${rc}"
}

# probe_one ROOT SPACE RUN DUMP WHOLE DROP: probe one dump; print its
# index line; return 1 when the driver failed.
probe_one() {
    local root="$1" space="$2" run="$3" dump="$4" whole="$5" drop="$6"
    local dir="${root}/trjs/${space}-trjs/${run}"
    local dump_path="${dir}/${dump}" status=OK fallback=- other rc=0 ERR=""
    drive "${dir}/${run}.all.data" || rc=$?
    if ((rc != 0)) && grep -qE -- "${TOPOLOGY_CHECK_ERE}" <<<"${ERR}"; then
        other="$(crowder_free_run "${dir%/*}" "${run}")"
        if [[ -n "${other}" ]]; then
            lab_warn "${dump}: a check of ${run}.all.data failed; trying" \
                "the data file of ${other}"
            fallback="${other}"
            rc=0
            drive "${dir%/*}/${other}/${other}.all.data" || rc=$?
        else
            lab__error "${dump}: a check of ${run}.all.data failed, and" \
                "${space} has no one crowder-free run of its replicate to try"
        fi
    fi
    if ((rc != 0)); then
        status=ERROR
        lab__error "${dump}: the driver ended with exit code ${rc}"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "${status}" "${fallback}" "${space}" "${run}" "${dump}"
    [[ "${status}" == OK ]]
}

if [[ "${1-}" == --one ]]; then
    (($# == 7)) || lab_die -c 2 "--one takes ROOT SPACE RUN DUMP WHOLE DROP"
    probe_one "$2" "$3" "$4" "$5" "$6" "$7"
    exit
fi

# --- The job ---------------------------------------------------------------

lab_job_begin probe

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" group="" dry_run=0 spaces=()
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
            group="$2"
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

unset CROWD_KEYWORD REPLICATE_KEYWORD
lab_load_study "${study}" "${variant}"
[[ -n "${root_arg}" && -n "${group}" ]] || usage
[[ -d "${root_arg}" ]] || lab_die -c 2 "no such folder: ${root_arg}"
ROOT="$(cd "${root_arg}" && pwd -P)"
[[ -d "${ROOT}/trjs" ]] ||
    lab_die -c 2 "${ROOT} holds no trjs/; --root is a study's root"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    lab_die -c 2 "${ROOT} is inside a git working tree; refusing to write there"
fi
for key in "${CROWD_KEYWORD:-}" "${REPLICATE_KEYWORD:-}"; do
    [[ "${key}" =~ ^[A-Za-z]*$ ]] ||
        lab_die -c 2 "not a keyword in study.conf: '${key}'"
done

# The Python environment of the driver, and the study's topology.
lab_load_cluster_conf
if [[ -n "${LAB_PYTHON_ENV:-}" ]]; then
    [[ -f "${LAB_PYTHON_ENV}/bin/activate" ]] ||
        lab_die -c 2 "LAB_PYTHON_ENV holds no bin/activate: ${LAB_PYTHON_ENV}"
    set +u
    # shellcheck source=/dev/null
    source "${LAB_PYTHON_ENV}/bin/activate"
    set -u
fi
python="${LAB_PROBE_PYTHON:-python}"
command -v "${python}" >/dev/null || lab_die -c 2 "no Python found: ${python}"
topology="$("${python}" -c 'import importlib, sys
print(importlib.import_module(f"polyphys_lab.{sys.argv[1]}.spec").SPEC.topology)' \
    "${study}")" || lab_die -c 2 "cannot read the topology of the spec of ${study}"
[[ "${topology}" =~ ^[A-Za-z]+$ ]] || lab_die -c 2 "not a topology: '${topology}'"
lab_log "the spec's topology is ${topology}"

if ((${#spaces[@]} == 0)); then
    for dir in "${ROOT}"/trjs/*-trjs/; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/}"
        dir="${dir##*/}"
        spaces+=("${dir%-trjs}")
    done
fi
((${#spaces[@]})) || lab_die -c 2 "no <space>-trjs/ folder in ${ROOT}/trjs"

# The tasks, in a fixed order: space, run, dump, the name the driver
# takes, and 1 when the dump's last frame is dropped. A run that gives no
# task gets its line in `notes`.
tasks=() notes=() end=".${group}.lammpstrj"
for space in "${spaces[@]}"; do
    folder="${ROOT}/trjs/${space}-trjs"
    [[ -d "${folder}" ]] || lab_die -c 2 "no such folder: ${folder}"
    for dir in "${folder}"/*/; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/}"
        run="${dir##*/}"
        is_run_name "${run}" || continue
        # A whole's name never holds the topology, whether or not its
        # files do.
        whole="${run%".${topology}"}"
        suffix="${run#"${whole}"}"
        single="" packed="" others=0 segments=()
        for path in "${dir}"/*"${end}" "${dir}"/*"${end}".*; do
            [[ -f "${path}" ]] || continue
            name="${path##*/}"
            if [[ "${name}" =~ \.(gz|bz2|xz|zst)$ ]]; then
                packed="${name}"
            elif [[ "${name}" != *"${end}" ]]; then
                others=$((others + 1))
            elif [[ "${name}" == "${run}${end}" ]]; then
                single="${name}"
            elif [[ "${name}" == "${whole}".j*"${suffix}${end}" ]]; then
                j="${name#"${whole}.j"}"
                j="${j%"${suffix}${end}"}"
                if [[ "${j}" =~ ^[0-9]+$ ]]; then
                    segments+=("$(printf '%09d' "$((10#${j}))")"$'\t'"${j}"$'\t'"${name}")
                else
                    others=$((others + 1))
                fi
            else
                others=$((others + 1))
            fi
        done
        note=""
        if [[ -n "${packed}" ]]; then
            note="ERROR"$'\t'"${packed} is compressed"
        elif [[ -n "${single}" ]] && ((${#segments[@]})); then
            note="ERROR"$'\t'"both ${single} and ${#segments[@]} segments"
        elif [[ -z "${single}" ]] && ((${#segments[@]} == 0)); then
            note="NONE"$'\t'"no ${group} dump"
        elif [[ ! -f "${dir}/${run}.all.data" ]]; then
            note="ERROR"$'\t'"no ${run}.all.data"
        fi
        ((others == 0)) ||
            lab_warn "${space}/${run}: ${others} other ${group} dumps are not probed"
        if [[ -n "${note}" ]]; then
            notes+=("${note%%$'\t'*}"$'\t'"-"$'\t'"${space}"$'\t'"${run}"$'\t'"${note#*$'\t'}")
        elif [[ -n "${single}" ]]; then
            tasks+=("${space}"$'\t'"${run}"$'\t'"${single}"$'\t'"${whole}"$'\t'0)
        else
            mapfile -t segments < <(printf '%s\n' "${segments[@]}" | sort)
            for i in "${!segments[@]}"; do
                IFS=$'\t' read -r _ j name <<<"${segments[${i}]}"
                # Every segment but the last ends on the frame that the
                # next one starts with.
                drop=1
                ((i < ${#segments[@]} - 1)) || drop=0
                tasks+=("${space}"$'\t'"${run}"$'\t'"${name}"$'\t'"${whole}.j${j}"$'\t'"${drop}")
            done
        fi
    done
done
n_errors=0
for line in "${notes[@]}"; do
    [[ "${line}" != ERROR* ]] || n_errors=$((n_errors + 1))
done
lab_log "${#tasks[@]} dumps to probe; ${#notes[@]} runs with none, ${n_errors} of them in error"

if ((dry_run)); then
    for line in "${tasks[@]}"; do
        printf 'DRY\t%s\n' "${line}"
    done
    for line in "${notes[@]}"; do
        printf '%s\n' "${line}"
    done
    exit 0
fi

command -v parallel >/dev/null || lab_die -c 2 "GNU parallel not found"
mkdir -p "${ROOT}/probes"
index="${ROOT}/probes/probe-index.tsv"
[[ -s "${index}" ]] || printf 'status\tfallback\tspace\trun\tdump\n' >"${index}"
for line in "${notes[@]}"; do
    printf '%s\n' "${line}"
done | tee -a "${index}"

rc=0
if ((${#tasks[@]})); then
    # The joblog is named for the group and the list of dumps: the same
    # command resumes its own tasks, and another list never reads it.
    list_sum="$(printf '%s\n' "${tasks[@]}" | cksum | cut -d' ' -f1)"
    joblog="${ROOT}/probes/probe-${group}-${list_sum}.joblog"
    export LAB_PROBE_STUDY="${study}" LAB_PROBE_GROUP="${group}"
    export LAB_PROBE_PYTHON="${python}"
    export LAB_PROBE_CROWD_KEYWORD="${CROWD_KEYWORD:-}"
    export LAB_PROBE_REPLICATE_KEYWORD="${REPLICATE_KEYWORD:-}"
    printf '%s\n' "${tasks[@]}" |
        parallel --will-cite --colsep '\t' --jobs "${SLURM_CPUS_PER_TASK:-1}" \
            --line-buffer --joblog "${joblog}" --resume-failed \
            -q "${BASH}" "${SELF}" --one "${ROOT}" '{1}' '{2}' '{3}' '{4}' '{5}' |
        tee -a "${index}" || rc=$?
fi
if ((rc != 0 || n_errors != 0)); then
    lab__error "a dump or a run failed; see the ERROR lines in ${index}"
    exit 1
fi
lab_log "every dump probed; the index is ${index}"
