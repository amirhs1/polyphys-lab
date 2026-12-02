#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem-per-cpu=1G
#SBATCH --time=1-00:00
#SBATCH --job-name=merge
#SBATCH --output=%x-%j.out
# Step 2 of 3-extract: merge a stopped run's dump with its restart's, for
# each row of a merge list. pipeline/3-extract/README.md is the runbook.
#
#   merge.sh STUDY VARIANT --root DIR --list FILE [--dry-run]
#
# A row of the list, tab-separated, names in trjs/<space>-trjs/<run>/:
#   <space> <run> <stopped dump> <restart dump> <output dump>
# Blank lines and lines starting with # are skipped.
#
# The rule: T_r is the timestep of the restart's first frame. The output
# holds the stopped dump's frames up to and including T_r, then the
# restart's frames after its first. Timesteps are read only on the line
# after "ITEM: TIMESTEP". The inputs are kept.
#
# Exit codes: 0 every row merged, 1 a row failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
    lab_die -c 2 "usage: merge.sh STUDY VARIANT --root DIR --list FILE [--dry-run]"
}

# is_compressed FILE: by its name or by its first bytes (gzip, bzip2).
is_compressed() {
    [[ "$1" == *.gz || "$1" == *.bz2 ]] && return 0
    local magic
    magic="$(head -c 3 -- "$1" | od -An -tx1 | tr -d ' \n')"
    [[ "${magic}" == 1f8b* || "${magic}" == 425a68 ]]
}

# merge_dumps STOPPED RESTART OUT: write OUT by the rule. Prints
# "<T_r> <kept from stopped> <dropped from stopped> <taken from restart>",
# or an error on stderr and returns 1, with no OUT.
merge_dumps() {
    local stopped="$1" restart="$2" out="$3" tr counts tmp
    tr="$(awk 'want { print $1; exit } /^ITEM: TIMESTEP/ { want = 1 }' "${restart}")"
    if [[ ! "${tr}" =~ ^[0-9]+$ ]]; then
        lab__error "no first timestep in ${restart}"
        return 1
    fi
    tmp="$(dirname -- "${out}")/.${out##*/}.part.$$"
    # Pass 1, the stopped dump: frames up to and including T_r. Pass 2, the
    # restart: every frame after its first. A frame starts at its
    # "ITEM: TIMESTEP" line; the timestep is the next line's value.
    if ! counts="$(awk -v tr="${tr}" -v out="${tmp}" '
        FNR == 1 { file++; frame = 0; head = 0
                   if ($0 !~ /^ITEM: TIMESTEP/) { bad = "no ITEM: TIMESTEP on line 1 of " FILENAME; exit 1 } }
        /^ITEM: TIMESTEP/ { frame++; head = 1; held = $0; next }
        head == 1 {
            head = 0
            if ($1 !~ /^[0-9]+$/) { bad = "no timestep after line " FNR - 1 " of " FILENAME; exit 1 }
            t = $1 + 0
            if (frame > 1 && t <= last) { bad = "timestep " t " does not increase in " FILENAME; exit 1 }
            last = t
            if (file == 1) {
                keep = (t <= tr)
                if (keep) { kept++; if (t == tr) found = 1 } else dropped++
            } else {
                keep = (frame > 1)
                if (keep) taken++
            }
            if (keep) {
                if (have && t <= prev) { bad = "the merged timesteps do not increase at " t; exit 1 }
                print held > out; print > out; have = 1; prev = t
            }
            next
        }
        keep { print > out }
        END {
            if (bad != "") { print bad > "/dev/stderr"; exit 1 }
            if (!found) { print "the restart starts at " tr ", which is no timestep of the stopped dump" > "/dev/stderr"; exit 1 }
            if (!taken) { print "the restart has no frame after its first" > "/dev/stderr"; exit 1 }
            print tr, kept, dropped, taken
        }' "${stopped}" "${restart}")"; then
        rm -f -- "${tmp}"
        return 1
    fi
    mv -f -- "${tmp}" "${out}" || {
        rm -f -- "${tmp}"
        return 1
    }
    printf '%s' "${counts}"
}

# merge_row SPACE RUN STOPPED RESTART OUTPUT: one row; prints its line.
merge_row() {
    local space="$1" run="$2" s="$3" r="$4" o="$5" dir counts
    dir="${ROOT}/trjs/${space}-trjs/${run}"
    local why=""
    if [[ ! -d "${dir}" ]]; then
        why="no folder trjs/${space}-trjs/${run}"
    elif [[ ! -s "${dir}/${s}" ]]; then
        why="no stopped dump ${s}, or it is empty"
    elif [[ ! -s "${dir}/${r}" ]]; then
        why="no restart dump ${r}, or it is empty"
    elif is_compressed "${dir}/${s}" || is_compressed "${dir}/${r}"; then
        why="a compressed dump; step 1 decompresses them"
    elif [[ "${o}" == "${s}" || "${o}" == "${r}" ]]; then
        why="the output would replace an input"
    fi
    if [[ -n "${why}" ]]; then
        lab__error "${space} ${run}: ${why}"
        printf 'ERROR\t%s\t%s\t%s\t-\n' "${space}" "${run}" "${o}"
        return 1
    fi
    if [[ -e "${dir}/${o}" ]]; then
        # Merged before: kept when a fresh merge gives the same bytes.
        local check="${dir}/.${o}.check.$$"
        if counts="$(merge_dumps "${dir}/${s}" "${dir}/${r}" "${check}")" &&
            cmp -s -- "${check}" "${dir}/${o}"; then
            rm -f -- "${check}"
            # shellcheck disable=SC2086  # four numbers, split on purpose
            printf 'OK\t%s\t%s\t%s\tkept; T_r %s, from stopped %s, dropped %s, from restart %s\n' \
                "${space}" "${run}" "${o}" ${counts}
            return 0
        fi
        rm -f -- "${check}"
        lab__error "${space} ${run}: ${o} exists and is not this merge; it is left as it is"
        printf 'ERROR\t%s\t%s\t%s\t-\n' "${space}" "${run}" "${o}"
        return 1
    fi
    if ! counts="$(merge_dumps "${dir}/${s}" "${dir}/${r}" "${dir}/${o}")"; then
        lab__error "${space} ${run}: the merge of ${s} and ${r} failed"
        printf 'ERROR\t%s\t%s\t%s\t-\n' "${space}" "${run}" "${o}"
        return 1
    fi
    # shellcheck disable=SC2086  # four numbers, split on purpose
    printf 'OK\t%s\t%s\t%s\tT_r %s, from stopped %s, dropped %s, from restart %s\n' \
        "${space}" "${run}" "${o}" ${counts}
}

lab_job_begin merge

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" list="" dry_run=0
while (($#)); do
    case "$1" in
        --root)
            (($# >= 2)) || usage
            root_arg="$2"
            shift 2
            ;;
        --list)
            (($# >= 2)) || usage
            list="$2"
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
[[ -n "${root_arg}" && -n "${list}" ]] || usage
[[ -d "${root_arg}" ]] || lab_die -c 2 "no such folder: ${root_arg}"
ROOT="$(cd "${root_arg}" && pwd -P)"
[[ -d "${ROOT}/trjs" ]] || lab_die -c 2 "${ROOT} holds no trjs/; run extract.sh first"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    lab_die -c 2 "${ROOT} is inside a git working tree; refusing to write there"
fi
[[ -f "${list}" ]] || lab_die -c 2 "no merge list: ${list}"

# Read every row first, so a malformed list writes nothing.
rows=()
n=0
while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line//[[:space:]]/}" || "${line}" == \#* ]] && continue
    IFS=$'\t' read -r -a f <<<"${line}"
    ((${#f[@]} == 5)) || lab_die -c 2 "${list}:${n}: ${#f[@]} fields, not 5"
    for x in "${f[@]}"; do
        [[ -n "${x}" && "${x}" != */* && "${x}" != .* ]] ||
            lab_die -c 2 "${list}:${n}: '${x}' is not a file or folder name"
    done
    rows+=("${line}")
done <"${list}"
((${#rows[@]})) || lab_die -c 2 "no row in ${list}"
lab_log "${#rows[@]} rows in ${list}"

if ((dry_run)); then
    for line in "${rows[@]}"; do
        IFS=$'\t' read -r -a f <<<"${line}"
        printf 'DRY\t%s\t%s\t%s + %s -> %s\n' "${f[0]}" "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}"
    done
    exit 0
fi

index="${ROOT}/trjs/merge-index.tsv"
[[ -s "${index}" ]] || printf 'status\tspace\trun\toutput\tframes\n' >"${index}"
failed=0
for line in "${rows[@]}"; do
    IFS=$'\t' read -r -a f <<<"${line}"
    merge_row "${f[@]}" | tee -a "${index}" || failed=1
done
if ((failed)); then
    lab__error "a row failed; see the ERROR lines in ${index}"
    exit 1
fi
lab_log "every row merged; the index is ${index}"
