#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=1G
#SBATCH --time=1-00:00
#SBATCH --job-name=assemble
#SBATCH --output=%x-%j.out
# Puts the parts of each restarted run of a variant that ran to its end
# together into the run folder RUN, beside RUN-incomplete and
# RUN-restart<N>: hard links to the parts' segmented dumps, renumbered
# onto the whole's j, to the end-of-run data file, and to each part's
# log; and each dump that is not segmented, merged. A job;
# pipeline/2-restart/README.md is the runbook.
#
#   assemble.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]
#
# Which runs ran to their end is what 1-simulate's check.sh says. stdout,
# tab-separated, one line per run: status, space, run, the files of the
# run folder, the part folders, reason. The statuses:
#   NEW    the run folder is made
#   KEPT   the run folder exists, and is this assembly
#   DRY    in a dry run: it would be made
#   SKIP   the run is not complete, was never restarted, has no part
#          folder left, or was continued; the reason says which
#   ERROR  the run folder could not be made, or one exists that is not
#          this assembly
# Exit codes: 0 every run done, 1 a run had an error, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
simulate="${here}/../1-simulate"

# The record of an assembly, in the run folder: one line per file and
# part it comes from.
RECORD="assembled.tsv"
RECORD_HEADER=$'file\thow\tpart\tsource'

usage() {
    lab_die -c 2 "usage: assemble.sh STUDY VARIANT --root DIR [--run GLOB]... [--dry-run]"
}

# input_number FILE NAME: the whole number that FILE's first index or
# equal definition of the variable NAME gives it; fails when there is none.
input_number() {
    local value
    [[ -f "$1" ]] || return 1
    value="$(sed 's/#.*//' "$1" | awk -v name="$2" \
        '$1 == "variable" && $2 == name && ($3 == "index" || $3 == "equal") { print $4; exit }')"
    [[ "${value}" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$((10#${value}))"
}

# plan_run PARENT RUN: what the run folder of RUN holds, from its part
# folders in PARENT. Sets PLAN, one "file<TAB>how<TAB>part<TAB>source"
# line per file and part it comes from, in a fixed order, and N_PARTS.
# On a fault it sets BAD and returns 1.
plan_run() {
    local parent="$1" run="$2"
    PLAN=() BAD="" N_PARTS=0
    local parts=("${run}-incomplete") n=0 p j k f g key base name
    while [[ -d "${parent}/${run}-restart$((n + 1))" ]]; do
        n=$((n + 1))
        parts+=("${run}-restart${n}")
    done
    N_PARTS="${#parts[@]}"
    if ((n == 0)); then
        BAD="no restart folder beside ${run}-incomplete"
        return 1
    fi

    # Part p starts at the whole's loop m[p] + 1: the stopped run at loop
    # 1, and a restart at the loop its input.lmp leaves nloop loops from.
    local n_loops nloop m=(0)
    if ! n_loops="$(input_number "${parent}/${parts[0]}/input.lmp" n_loops)" || ((n_loops < 1)); then
        BAD="${parts[0]}/input.lmp gives no whole number of loops, n_loops"
        return 1
    fi
    for ((p = 1; p <= n; p++)); do
        if ! nloop="$(input_number "${parent}/${parts[p]}/input.lmp" nloop)" ||
            ((nloop < 1 || nloop > n_loops)); then
            BAD="${parts[p]}/input.lmp gives no nloop from 1 to ${n_loops}"
            return 1
        fi
        m+=("$((n_loops - nloop))")
    done

    # Loop j is taken from the newest part that starts at or before it:
    # a later part ran every loop from its own first one again.
    local owner=() gives=()
    for ((j = 1; j <= n_loops; j++)); do
        for ((p = n; p >= 0; p--)); do
            if ((m[p] < j)); then
                owner[j]="${p}" gives[p]=1
                break
            fi
        done
    done

    # The dumps of each part, by name: a segment, with a .j<k>. part, or a
    # dump of the whole job. A restart's dumps hold .restart before
    # .lammpstrj; any other dump of a restart folder is not read.
    local -A seg=() keys=() whole=() bases=()
    for ((p = 0; p <= n; p++)); do
        for f in "${parent}/${parts[p]}"/*; do
            [[ -f "${f}" ]] || continue
            f="${f##*/}"
            g="${f}"
            if ((p > 0)); then
                [[ "${f}" =~ ^(.+)\.restart\.(lammpstrj(\.gz)?)$ ]] || continue
                g="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
            fi
            [[ "${g}" =~ \.lammpstrj(\.gz)?$ ]] || continue
            if [[ "${g}" =~ ^(.+)\.j([0-9]+)\.(.+)$ ]]; then
                key="${BASH_REMATCH[1]}"$'\t'"${BASH_REMATCH[3]}"
                k="$((10#${BASH_REMATCH[2]}))"
                if [[ -n "${seg["${p}|${key}|${k}"]+x}" ]]; then
                    BAD="${parts[p]} holds segment ${k} twice: ${seg["${p}|${key}|${k}"]} and ${f}"
                    return 1
                fi
                seg["${p}|${key}|${k}"]="${f}"
                keys["${key}"]=1
            else
                base="${g%.gz}"
                if [[ -n "${whole["${p}|${base}"]+x}" ]]; then
                    BAD="${parts[p]} holds ${base} twice: ${whole["${p}|${base}"]} and ${f}"
                    return 1
                fi
                whole["${p}|${base}"]="${f}"
                bases["${base}"]=1
            fi
        done
    done

    # The segments: one per loop, under the whole's number, padded as
    # LAMMPS pads a loop variable of n_loops values.
    local sorted=() inputs=()
    if ((${#keys[@]})); then
        mapfile -t sorted < <(printf '%s\n' "${!keys[@]}" | LC_ALL=C sort)
    fi
    for key in "${sorted[@]}"; do
        for ((j = 1; j <= n_loops; j++)); do
            p="${owner[j]}"
            k="$((j - m[p]))"
            if [[ -z "${seg["${p}|${key}|${k}"]+x}" ]]; then
                BAD="segment ${j} of ${key%%$'\t'*}.j*.${key#*$'\t'} is not in ${parts[p]}, as its segment ${k}"
                return 1
            fi
            printf -v name '%s.j%0*d.%s' "${key%%$'\t'*}" "${#n_loops}" "${j}" "${key#*$'\t'}"
            PLAN+=("${name}"$'\t'"link"$'\t'"${parts[p]}"$'\t'"${seg["${p}|${key}|${k}"]}")
        done
    done

    # A dump of the whole job: merged over the parts that give a loop,
    # oldest first; a link when one part gives every loop.
    sorted=()
    if ((${#bases[@]})); then
        mapfile -t sorted < <(printf '%s\n' "${!bases[@]}" | LC_ALL=C sort)
    fi
    for base in "${sorted[@]}"; do
        inputs=()
        for ((p = 0; p <= n; p++)); do
            [[ -n "${gives[p]+x}" ]] || continue
            if [[ -z "${whole["${p}|${base}"]+x}" ]]; then
                BAD="${parts[p]} holds no dump for ${base}"
                return 1
            fi
            inputs+=("${parts[p]}"$'\t'"${whole["${p}|${base}"]}")
        done
        if ((${#inputs[@]} == 1)); then
            f="${inputs[0]#*$'\t'}"
            name="${base}"
            [[ "${f}" != *.gz ]] || name="${base}.gz"
            PLAN+=("${name}"$'\t'"link"$'\t'"${inputs[0]}")
            continue
        fi
        for f in "${inputs[@]}"; do
            if [[ "${f}" == *.gz ]]; then
                BAD="${f%%$'\t'*}/${f#*$'\t'} is compressed: a dump of the whole job is merged as plain text"
                return 1
            fi
            PLAN+=("${base}"$'\t'"merge"$'\t'"${f}")
        done
    done

    # The end-of-run data file of the newest part, and each part's log.
    for f in "${run}.all.data" "${run}.all.data.gz"; do
        [[ ! -f "${parent}/${parts[n]}/${f}" ]] ||
            PLAN+=("${f}"$'\t'"link"$'\t'"${parts[n]}"$'\t'"${f}")
    done
    for ((p = 0; p <= n; p++)); do
        name="${run}.${parts[p]#"${run}-"}.log"
        if [[ -f "${parent}/${parts[p]}/log.lammps" ]]; then
            PLAN+=("${name}"$'\t'"link"$'\t'"${parts[p]}"$'\t'"log.lammps")
        elif [[ -f "${parent}/${parts[p]}/log.lammps.gz" ]]; then
            PLAN+=("${name}.gz"$'\t'"link"$'\t'"${parts[p]}"$'\t'"log.lammps.gz")
        fi
    done
}

# plan_files: the distinct files of PLAN, one per line, in its order.
plan_files() {
    printf '%s\n' "${PLAN[@]}" | awk -F'\t' '!seen[$1]++ { print $1 }'
}

# build_run PARENT DIR: make the folder DIR from PLAN. Returns 1, with
# BAD set, when a link or a merge fails.
build_run() {
    local parent="$1" dir="$2" line file how part src acc="" target="" step=0 next
    BAD=""
    mkdir -- "${dir}" || {
        BAD="cannot make the folder"
        return 1
    }
    for line in "${PLAN[@]}" ""; do
        IFS=$'\t' read -r file how part src <<<"${line}"
        # A merged dump is whole once its last part is read.
        if [[ -n "${target}" && ("${how}" != merge || "${file}" != "${target}") ]]; then
            mv -- "${acc}" "${dir}/${target}" || {
                BAD="cannot write ${target}"
                return 1
            }
            target="" acc=""
        fi
        [[ -n "${line}" ]] || break
        if [[ "${how}" == link ]]; then
            ln -- "${parent}/${part}/${src}" "${dir}/${file}" || {
                BAD="cannot link ${part}/${src}"
                return 1
            }
        elif [[ -z "${target}" ]]; then
            # The oldest part's dump is read where it is.
            target="${file}" acc="${parent}/${part}/${src}"
        else
            step=$((step + 1))
            next="${dir}/.merge.${step}"
            if ! lab_merge_dumps "${acc}" "${parent}/${part}/${src}" "${next}" >/dev/null; then
                BAD="the merge of ${file} with ${part}/${src} failed"
                return 1
            fi
            [[ "${acc}" != "${dir}"/* ]] || rm -f -- "${acc}"
            acc="${next}"
        fi
    done
    {
        printf '%s\n' "${RECORD_HEADER}"
        printf '%s\n' "${PLAN[@]}"
    } >"${dir}/${RECORD}" || {
        BAD="cannot write ${RECORD}"
        return 1
    }
}

# same_assembly DIR: the folder DIR holds PLAN's record and each of its
# files.
same_assembly() {
    local dir="$1" file
    [[ -f "${dir}/${RECORD}" ]] || return 1
    {
        printf '%s\n' "${RECORD_HEADER}"
        printf '%s\n' "${PLAN[@]}"
    } | cmp -s - "${dir}/${RECORD}" || return 1
    while IFS= read -r file; do
        [[ -f "${dir}/${file}" ]] || return 1
    done < <(plan_files)
}

lab_job_begin assemble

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

lab_load_study "${study}" "${variant}"
[[ -d "${root_arg}/simsAll" ]] ||
    lab_die -c 2 "${root_arg} holds no simsAll/; --root is a study's root"
ROOT="$(cd "${root_arg}" && pwd -P)"

report="$("${BASH}" "${simulate}/check.sh" "${study}" "${variant}" --root "${ROOT}" "${run_args[@]}")" ||
    exit 2

failed=0
while IFS=$'\t' read -r status space run _ reason; do
    if [[ "${status}" != COMPLETE ]]; then
        printf 'SKIP\t%s\t%s\t-\t-\t%s: %s\n' "${space}" "${run}" "${status}" "${reason}"
        continue
    fi
    parent="${ROOT}/simsAll/${space}-simsAll"
    final="${parent}/${run}"
    if [[ ! -d "${parent}/${run}-incomplete" ]]; then
        if [[ -f "${final}/${RECORD}" ]]; then
            printf 'SKIP\t%s\t%s\t-\t-\tassembled, with no part folder left\n' "${space}" "${run}"
        else
            printf 'SKIP\t%s\t%s\t-\t-\tnot restarted\n' "${space}" "${run}"
        fi
        continue
    fi
    # The parts of a continued run are not put together here.
    if [[ -d "${parent}/${run}-continue1" ]]; then
        printf 'SKIP\t%s\t%s\t-\t-\tcontinued: a continuation is not put together\n' "${space}" "${run}"
        continue
    fi

    made=NEW
    if ! plan_run "${parent}" "${run}"; then
        made=ERROR
    elif [[ -e "${final}" ]]; then
        if same_assembly "${final}"; then
            made=KEPT
        else
            made=ERROR BAD="${run} exists and is not this assembly; it is left as it is"
        fi
    elif ((dry_run)); then
        made=DRY
    else
        tmp="${parent}/.${run}.part.$$"
        if ! build_run "${parent}" "${tmp}"; then
            made=ERROR
        elif ! mv -- "${tmp}" "${final}"; then
            made=ERROR BAD="cannot make ${run}"
        fi
        if [[ -e "${tmp}" ]]; then
            rm -rf -- "${tmp:?}"
        fi
    fi
    if [[ "${made}" == ERROR ]]; then
        lab__error "${run}: ${BAD}"
        printf 'ERROR\t%s\t%s\t-\t%s\t%s\n' "${space}" "${run}" "${N_PARTS}" "${BAD}"
        failed=1
        continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t-\n' "${made}" "${space}" "${run}" \
        "$(plan_files | wc -l | tr -d ' ')" "${N_PARTS}"
done <<<"${report}"
((dry_run == 0)) || lab_log "dry run: nothing was written under ${ROOT}"
exit "${failed}"
