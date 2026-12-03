#!/bin/bash
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem-per-cpu=1G
#SBATCH --time=1-00:00
#SBATCH --job-name=extract
#SBATCH --output=%x-%j.out
# Step 1 of 3-extract: copy each finished run's logs into logs/, and its
# dumps and end-of-run data file into trjs/, with the dumps decompressed.
# pipeline/3-extract/README.md is the runbook.
#
#   extract.sh STUDY VARIANT --root DIR [--space SPACE]... [--member GLOB]...
#              [--dry-run]
#
# Exit codes: 0 every run done, 1 a run failed, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/${BASH_SOURCE[0]##*/}"

# A dump whose name holds one of these words, starting a dot-separated
# part, belongs to a part of a restarted or continued run: it is left.
PART_WORDS='incomplete|res|restart|cont|continue|missing'

usage() {
    lab_die -c 2 "usage: extract.sh STUDY VARIANT --root DIR [--space SPACE]..." \
        "[--member GLOB]... [--dry-run]"
}

# is_run_name NAME: a run's name holds no "_" and no "-"; a part of a run
# (<run>_incomplete, <run>_res, ...) and any other folder or tar does.
is_run_name() {
    [[ -n "$1" && "$1" != *_* && "$1" != *-* && "$1" != .* ]]
}

# run_name SOURCE: the run's name, from its folder or its tar.
run_name() {
    local base="${1##*/}"
    base="${base%.gz}"
    printf '%s' "${base%.tar}"
}

# --- One run, as GNU parallel calls it -------------------------------------

# is_dump NAME: a .lammpstrj file, or, with --member, a file it names.
is_dump() {
    local base="${1%.gz}" glob
    if [[ -n "${LAB_EXTRACT_MEMBERS:-}" ]]; then
        while IFS= read -r glob; do
            # shellcheck disable=SC2053  # a glob, on purpose
            [[ -n "${glob}" && "${base}" == ${glob} ]] && return 0
        done <<<"${LAB_EXTRACT_MEMBERS}"
        return 1
    fi
    [[ "${base}" == *.lammpstrj ]]
}

is_part_dump() {
    [[ "${1%.gz}" =~ \.(${PART_WORDS})[A-Za-z0-9_]*\. ]]
}

# write_file SRC DEST: write DEST from SRC, decompressed when SRC ends in
# .gz, through a temporary name, so a killed job leaves no partial DEST.
# An existing DEST is kept when its bytes match, an error otherwise.
write_file() {
    local src="$1" dest="$2" tmp
    if [[ -e "${dest}" ]]; then
        if [[ "${src}" == *.gz ]]; then
            gzip -dc -- "${src}" | cmp -s - "${dest}" && return 0
        else
            cmp -s -- "${src}" "${dest}" && return 0
        fi
        lab__error "${dest} exists and differs from ${src}; it is left as it is"
        return 1
    fi
    tmp="$(dirname -- "${dest}")/.${dest##*/}.part.$$"
    if [[ "${src}" == *.gz ]]; then
        if ! gzip -dc -- "${src}" >"${tmp}"; then
            rm -f -- "${tmp}"
            lab__error "cannot decompress ${src}"
            return 1
        fi
    elif ! cp -- "${src}" "${tmp}"; then
        rm -f -- "${tmp}"
        return 1
    fi
    mv -f -- "${tmp}" "${dest}" || {
        rm -f -- "${tmp}"
        return 1
    }
}

# span FILE: "<first> <last> <first non-increasing timestep or ->" of the
# values on the line after each "ITEM: TIMESTEP"; "- - -" with no frame.
span() {
    awk 'want { t = $1 + 0; want = 0
                if (n == 0) first = t
                else if (t <= last && bad == "") bad = t
                last = t; n++; next }
         /^ITEM: TIMESTEP/ { want = 1 }
         END { if (n == 0) print "- - -"
               else print first, last, (bad == "" ? "-" : bad) }' "$1"
}

# check_dumps DIR NAME...: the checks of a run's dumps, never a fix:
# timesteps increase in each dump; a whole's segments run from j01 with
# no gap, and each starts at or after the end of the one before. Sets
# CHECKS to the problems, joined by "; ".
check_dumps() {
    local dir="$1" name first last bad key j n
    shift
    local -a problems=()
    local -A seg_first=() seg_last=() seg_count=()
    for name in "$@"; do
        read -r first last bad < <(span "${dir}/${name}")
        if [[ "${first}" == - ]]; then
            problems+=("no frame in ${name}")
            continue
        fi
        [[ "${bad}" == - ]] || problems+=("timesteps not increasing in ${name} at ${bad}")
        if [[ "${name}" =~ ^(.+)\.j([0-9]+)\.(.+)$ ]]; then
            key="${BASH_REMATCH[1]}.j*.${BASH_REMATCH[3]}"
            j=$((10#${BASH_REMATCH[2]}))
            seg_first["${key}|${j}"]="${first}"
            seg_last["${key}|${j}"]="${last}"
            seg_count["${key}"]=$((${seg_count[${key}]:-0} + 1))
        fi
    done
    for key in "${!seg_count[@]}"; do
        n="${seg_count[${key}]}"
        for ((j = 1; j <= n; j++)); do
            if [[ -z "${seg_first["${key}|${j}"]+x}" ]]; then
                problems+=("segment ${j} of ${key} missing")
            elif ((j > 1)) && [[ -n "${seg_last["${key}|$((j - 1))"]+x}" ]] &&
                ((seg_first["${key}|${j}"] < seg_last["${key}|$((j - 1))"])); then
                problems+=("segment ${j} of ${key} starts before segment $((j - 1)) ends")
            fi
        done
    done
    CHECKS=""
    if ((${#problems[@]})); then
        CHECKS="$(printf '%s; ' "${problems[@]}")"
        CHECKS="${CHECKS%; }"
    fi
}

# extract_one ROOT SPACE SOURCE: one run. Prints one tab-separated line:
# status, files written or kept, part dumps left, checks, space, source.
# Returns 1 when the status is ERROR.
extract_one() {
    local root="$1" space="$2" src="$3" run status=OK from stage
    run="$(run_name "${src}")"
    local trjs="${root}/trjs/${space}-trjs/${run}" logs="${root}/logs/${space}-logs"

    if [[ -d "${src}" ]]; then
        from="${src}"
    else
        lab_tmp_path stage "extract/${space}/${run}"
        lab_rm_tmp "extract/${space}/${run}"
        mkdir -p "${stage}"
        # The path is fixed now: the trap runs after these locals are gone.
        # shellcheck disable=SC2064
        trap "lab_rm_tmp $(printf '%q' "extract/${space}/${run}") || true" EXIT
        local opts=() patterns=() p err
        [[ "$(tar --version 2>/dev/null)" == *"GNU tar"* ]] && opts=(--wildcards)
        for p in '*.lammpstrj' "${run}.all.data" "${run}.all.original.data" \
            log.lammps "${run}.*.log"; do
            patterns+=("${p}" "${p}.gz" "*/${p}" "*/${p}.gz")
        done
        if [[ -n "${LAB_EXTRACT_MEMBERS:-}" ]]; then
            while IFS= read -r p; do
                [[ -z "${p}" ]] || patterns+=("${p}" "${p}.gz" "*/${p}" "*/${p}.gz")
            done <<<"${LAB_EXTRACT_MEMBERS}"
        fi
        if ! err="$(tar -xf "${src}" -C "${stage}" "${opts[@]}" "${patterns[@]}" 2>&1)"; then
            # A pattern with no member is no fault; any other message is.
            if grep -vE 'Not found in archive|Exiting with failure status|Error exit' \
                <<<"${err}" | grep -q .; then
                lab__error "tar failed on ${src}: ${err}"
                status=ERROR
            fi
        fi
        from="${stage}"
    fi

    # Choose the files, by name, and where each one goes.
    local -A dest=() origin=()
    local -a dumps=()
    local rel base name data="" data_orig="" parts=0
    if [[ "${status}" == OK ]]; then
        while IFS= read -r -d '' rel; do
            rel="${rel#./}"
            base="${rel##*/}"
            if is_dump "${base}"; then
                if is_part_dump "${base}"; then
                    parts=$((parts + 1))
                    continue
                fi
                name="trjs/${base%.gz}"
                dumps+=("${base%.gz}")
            elif [[ "${base%.gz}" == "${run}.all.original.data" ]]; then
                data_orig="${rel}"
                continue
            elif [[ "${base%.gz}" == "${run}.all.data" ]]; then
                data="${rel}"
                continue
            elif [[ "${base%.gz}" == log.lammps ]]; then
                name="logs/${run}.log"
            elif [[ "${base%.gz}" == "${run}".*.log ]]; then
                name="logs/${base%.gz}"
            else
                continue
            fi
            if [[ -n "${origin[${name}]+x}" ]]; then
                lab__error "${run}: ${origin[${name}]} and ${rel} both give ${name#*/}"
                status=ERROR
            fi
            origin["${name}"]="${rel}"
            dest["${name}"]="${from}/${rel}"
        done < <(cd "${from}" && find . -path ./restarts -prune -o -type f -print0)
        [[ -z "${data_orig}" ]] || data="${data_orig}"
        if [[ -n "${data}" ]]; then
            dest["trjs/${run}.all.data"]="${from}/${data}"
        fi
    fi

    local n_files=0 checks="-" names
    if [[ "${status}" == OK && ${#dest[@]} -eq 0 ]]; then
        status=NONE
    elif [[ "${status}" == OK ]]; then
        mkdir -p "${trjs}" "${logs}"
        mapfile -t names < <(printf '%s\n' "${!dest[@]}" | sort)
        for name in "${names[@]}"; do
            if [[ "${name}" == trjs/* ]]; then
                write_file "${dest[${name}]}" "${trjs}/${name#trjs/}" || status=ERROR
            else
                write_file "${dest[${name}]}" "${logs}/${name#logs/}" || status=ERROR
            fi
            [[ "${status}" == ERROR ]] || n_files=$((n_files + 1))
        done
        if [[ "${status}" == OK ]] && ((${#dumps[@]})); then
            check_dumps "${trjs}" "${dumps[@]}"
            [[ -z "${CHECKS}" ]] || checks="${CHECKS}"
        fi
        if [[ -n "${data_orig}" ]]; then
            [[ "${checks}" == - ]] && checks="" || checks="${checks}; "
            checks="${checks}data file from ${data_orig##*/}"
        fi
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${status}" "${n_files}" "${parts}" "${checks}" \
        "${space}" "${src#"${root}"/}"
    [[ "${status}" != ERROR ]]
}

if [[ "${1-}" == --one ]]; then
    (($# == 4)) || lab_die -c 2 "--one takes ROOT SPACE SOURCE"
    extract_one "$2" "$3" "$4"
    exit
fi

# --- The job ---------------------------------------------------------------

lab_job_begin extract

(($# >= 2)) || usage
study="$1" variant="$2"
shift 2
root_arg="" dry_run=0 spaces=() members=()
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
        --member)
            (($# >= 2)) || usage
            [[ -n "$2" && "$2" != */* ]] || lab_die -c 2 "--member takes a file-name glob: '$2'"
            members+=("$2")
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
[[ -d "${ROOT}/simsAll" ]] ||
    lab_die -c 2 "${ROOT} holds no simsAll/; --root is a study's root"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    lab_die -c 2 "${ROOT} is inside a git working tree; refusing to write there"
fi

if ((${#spaces[@]} == 0)); then
    for dir in "${ROOT}"/simsAll/*-simsAll/; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/}"
        dir="${dir##*/}"
        spaces+=("${dir%-simsAll}")
    done
fi
((${#spaces[@]})) || lab_die -c 2 "no <space>-simsAll/ folder in ${ROOT}/simsAll"

# The runs, in a fixed order, and the folders and tars that are not runs.
sources=() skipped=()
declare -A seen=()
for space in "${spaces[@]}"; do
    folder="${ROOT}/simsAll/${space}-simsAll"
    [[ -d "${folder}" ]] || lab_die -c 2 "no such folder: ${folder}"
    for src in "${folder}"/*; do
        [[ -d "${src}" || "${src}" == *.tar || "${src}" == *.tar.gz ]] || continue
        run="$(run_name "${src}")"
        if ! is_run_name "${run}"; then
            skipped+=("${space}"$'\t'"${src#"${ROOT}"/}")
            continue
        fi
        if [[ -n "${seen[${space}/${run}]+x}" ]]; then
            lab_die -c 2 "two sources for the run ${run}:" \
                "${seen[${space}/${run}]} and ${src##*/}"
        fi
        seen["${space}/${run}"]="${src##*/}"
        sources+=("${space}"$'\t'"${src}")
    done
done
lab_log "${#sources[@]} runs; ${#skipped[@]} folders or tars that are not runs"

if ((dry_run)); then
    for line in "${sources[@]}"; do
        space="${line%%$'\t'*}"
        src="${line#*$'\t'}"
        run="$(run_name "${src}")"
        printf 'DRY\t%s\t%s\ttrjs/%s-trjs/%s/\tlogs/%s-logs/\n' "${space}" \
            "${src#"${ROOT}"/}" "${space}" "${run}" "${space}"
    done
    for line in "${skipped[@]}"; do
        printf 'SKIP\t%s\n' "${line}"
    done
    exit 0
fi

# A tar is read into the node-local folder; check it before any run.
lab_tmpdir _node_tmp
command -v parallel >/dev/null || lab_die -c 2 "GNU parallel not found"
mkdir -p "${ROOT}/trjs" "${ROOT}/logs"
index="${ROOT}/trjs/extract-index.tsv"
[[ -s "${index}" ]] ||
    printf 'status\tfiles\tpart_dumps_left\tchecks\tspace\tsource\n' >"${index}"
for line in "${skipped[@]}"; do
    printf 'SKIP\t0\t0\t-\t%s\n' "${line}"
done | tee -a "${index}"
((${#sources[@]})) || exit 0

# The joblog is named for the list of runs: the same command resumes its
# own runs, and another list never reads that joblog.
list_sum="$(printf '%s\n' "${sources[@]}" | cksum | cut -d' ' -f1)"
joblog="${ROOT}/trjs/extract-${list_sum}.joblog"
if ((${#members[@]})); then
    LAB_EXTRACT_MEMBERS="$(printf '%s\n' "${members[@]}")"
    export LAB_EXTRACT_MEMBERS
fi

rc=0
printf '%s\n' "${sources[@]}" |
    parallel --will-cite --colsep '\t' --jobs "${SLURM_CPUS_PER_TASK:-1}" \
        --line-buffer --joblog "${joblog}" --resume-failed \
        -q "${BASH}" "${SELF}" --one "${ROOT}" '{1}' '{2}' |
    tee -a "${index}" || rc=$?
if ((rc != 0)); then
    lab__error "a run failed; see the ERROR lines in ${index}"
    exit 1
fi
lab_log "every run done; the index is ${index}"
