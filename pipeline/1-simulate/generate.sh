#!/bin/bash
# Makes a variant's run folders under a study's root, one per run of its
# sweep, from the variant's inputs. Runs on a login node, not as a job.
# pipeline/1-simulate/README.md is the runbook.
#
#   generate.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]
#
# stdout, tab-separated, one line per run: status (NEW, EXISTS, RESTARTED,
# ERROR, or DRY in a dry run), space, run. Exit codes: 0 every run done, 1 a run
# failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    lab_die -c 2 "usage: generate.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]"
}

# build DIR RUN RELAX: write the run's files into DIR, a new folder. RELAX
# is the run's relax_steps, or nothing.
build() {
    local dir="$1" run="$2" relax="$3"
    mkdir -p -- "${dir}/restarts" || return 1
    { "${BASH}" "${here}/header.sh" "${study}" "${variant}" production.lmp "${run}" <<<"${sweep}" &&
        cat -- "${VARIANT_DIR}/production.lmp"; } \
        >"${dir}/input.lmp" || return 1
    if [[ "${relax}" == shared ]]; then
        cp -- "${START_DIR}/${RELAXED_DATA}" "${dir}/" || return 1
    else
        cp -- "${START_DIR}/${START_DATA}" "${dir}/" || return 1
        if [[ -f "${VARIANT_DIR}/minimize.lmp" ]]; then
            { "${BASH}" "${here}/header.sh" "${study}" "${variant}" minimize.lmp "${run}" <<<"${sweep}" &&
                cat -- "${VARIANT_DIR}/minimize.lmp"; } \
                >"${dir}/minimize_initial_config.lmp" || return 1
        fi
    fi
}

# same NEW OLD: OLD holds every file and folder of NEW, with the same bytes;
# prints the first that differs.
same() {
    local path
    while IFS= read -r path; do
        if [[ -d "$1/${path}" ]]; then
            [[ -d "$2/${path}" ]] || { printf '%s' "${path}"; return 1; }
        elif ! cmp -s -- "$1/${path}" "$2/${path}"; then
            printf '%s' "${path}"
            return 1
        fi
    done < <(cd "$1" && find . -mindepth 1 | sed 's|^\./||' | sort)
}

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" dry_run=0 globs=()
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
        --dry-run)
            dry_run=1
            shift
            ;;
        *) usage ;;
    esac
done
[[ -n "${root_arg}" ]] || usage

unset START_DATA RELAXED_DATA
lab_study_conf conf "${study}" "${variant}"
lab_load_study "${study}" "${variant}"
lab_require START_DATA
VARIANT_DIR="$(dirname -- "${conf}")"
START_DIR="$(dirname -- "${VARIANT_DIR}")/start"
[[ -f "${VARIANT_DIR}/production.lmp" ]] || lab_die -c 2 "no production.lmp in ${VARIANT_DIR}"
[[ -f "${START_DIR}/${START_DATA}" ]] || lab_die -c 2 "no start file ${START_DIR}/${START_DATA}"

[[ -d "${root_arg}" ]] || lab_die -c 2 "no such folder: ${root_arg}"
ROOT="$(cd "${root_arg}" && pwd -P)"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    lab_die -c 2 "${ROOT} is inside a git working tree; refusing to write there"
fi

# The runs, from the sweep and the manifest.
sweep="$("${BASH}" "${here}/sweep.sh" "${study}" "${variant}")" || exit 2
mapfile -t lines <<<"${sweep}"
IFS=$'\t' read -r -a head <<<"${lines[0]}"
COLUMNS=("${head[@]:2}")
runs=()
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
    runs+=("${line}")
done
((${#runs[@]})) || lab_die -c 2 "no run of ${study}/${variant} matches --run"
for line in "${runs[@]}"; do
    IFS=$'\t' read -r -a f <<<"${line}"
    for k in "${!COLUMNS[@]}"; do
        if [[ "${COLUMNS[k]}" == relax_steps && "${f[k + 2]}" == shared ]]; then
            lab_require RELAXED_DATA
            [[ -f "${START_DIR}/${RELAXED_DATA}" ]] ||
                lab_die -c 2 "no relaxed chain ${START_DIR}/${RELAXED_DATA}"
        fi
    done
done

# Each run's space, from the study's parser.
lab_load_cluster_conf
lab_python_env
python="${LAB_SIMULATE_PYTHON:-python}"
command -v "${python}" >/dev/null || lab_die -c 2 "no Python found: ${python}"
spaces="$(printf '%s\n' "${runs[@]%%$'\t'*}" | "${python}" -c 'import importlib, sys
spec = importlib.import_module(f"polyphys_lab.{sys.argv[1]}.spec").SPEC
for line in sys.stdin:
    run = line.strip()
    print(run, spec.parser(run, "whole", spec.group).space, sep="\t")' "${study}")" ||
    lab_die -c 2 "cannot read the runs' spaces from the parser of ${study}"
declare -A space_of=()
while IFS=$'\t' read -r run space; do
    [[ "${space}" =~ ^[A-Za-z0-9.]+$ ]] || lab_die -c 2 "not a space name for ${run}: '${space}'"
    space_of["${run}"]="${space}"
done <<<"${spaces}"

if ((dry_run)); then
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/generate.XXXXXX")"
    trap 'rm -rf -- "${scratch:?}"' EXIT
fi

failed=0
for line in "${runs[@]}"; do
    IFS=$'\t' read -r -a f <<<"${line}"
    run="${f[0]}" relax=""
    for k in "${!COLUMNS[@]}"; do
        [[ "${COLUMNS[k]}" != relax_steps ]] || relax="${f[k + 2]}"
    done
    space="${space_of[${run}]:-}"
    if [[ -z "${space}" ]]; then
        lab__error "${run}: the parser gave no space"
        printf 'ERROR\t-\t%s\n' "${run}"
        failed=1
        continue
    fi
    parent="${ROOT}/simsAll/${space}-simsAll"
    final="${parent}/${run}"
    # A run that 2-restart took over has part folders, and no run folder
    # until its parts are put together into one with an assembly record.
    parts=()
    for path in "${parent}/${run}"-*; do
        [[ -d "${path}" ]] && parts+=("${path##*/}")
    done
    [[ ! -f "${final}/assembled.tsv" ]] || parts+=("${run}/assembled.tsv")
    if ((${#parts[@]})) && [[ ! -e "${final}" || -f "${final}/assembled.tsv" ]]; then
        lab_log "${run}: restarted (${parts[*]}); nothing is made"
        printf 'RESTARTED\t%s\t%s\n' "${space}" "${run}"
        continue
    fi
    if ((dry_run)); then
        tmp="${scratch}/${run}"
    else
        mkdir -p -- "${parent}"
        tmp="${parent}/.${run}.part.$$"
    fi
    status=NEW
    if ! build "${tmp}" "${run}" "${relax}"; then
        status=ERROR
    elif [[ -e "${final}" ]]; then
        if differ="$(same "${tmp}" "${final}")"; then
            status=EXISTS
        else
            lab__error "${final} exists and its ${differ} differs; it is left as it is"
            status=ERROR
        fi
    elif ((dry_run)); then
        status=DRY
    elif ! mv -- "${tmp}" "${final}"; then
        status=ERROR
    fi
    [[ "${status}" != ERROR ]] || failed=1
    if ((!dry_run)) && [[ -e "${tmp}" ]]; then
        rm -rf -- "${tmp:?}"
    fi
    printf '%s\t%s\t%s\n' "${status}" "${space}" "${run}"
done
((dry_run == 0)) || lab_log "dry run: nothing was written under ${ROOT}"
exit "${failed}"
