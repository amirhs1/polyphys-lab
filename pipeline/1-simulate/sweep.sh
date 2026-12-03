#!/bin/bash
# Prints a variant's runs: its SWEEP expanded once per replicate, each run
# named as the study's runs/manifest.csv names it. generate.sh, submit.sh,
# and check.sh read it; pipeline/1-simulate/README.md is the runbook.
#
#   sweep.sh STUDY VARIANT
#
# stdout, tab-separated: a first line "run i <column>...", with the
# columns that the comment line opening SWEEP names, then one line per
# run: its name, its replicate, and its row's values as SWEEP writes them.
# Exit codes: 0 printed, 2 refused (a usage error, or a sweep that does
# not match the manifest).
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

(($# == 2)) || lab_die -c 2 "usage: sweep.sh STUDY VARIANT"
study="$1" variant="$2"
lab_study_conf conf "${study}" "${variant}"
lab_load_study "${study}" "${variant}"
[[ "$(declare -p SWEEP 2>/dev/null)" == "declare -a"* ]] ||
    lab_die -c 2 "${conf} sets no SWEEP array"
((${#SWEEP[@]})) || lab_die -c 2 "SWEEP of ${conf} has no row"

# The column names: the comment line right after "SWEEP=(".
header="$(awk 'open { print; exit } /^SWEEP=\($/ { open = 1 }' "${conf}")"
[[ "${header}" =~ ^[[:space:]]*#[[:space:]]*(.+)$ ]] ||
    lab_die -c 2 "SWEEP of ${conf} does not open with a comment line naming its columns"
read -r -a columns <<<"${BASH_REMATCH[1]}"
declare -A at=()
for k in "${!columns[@]}"; do
    name="${columns[k]}"
    [[ "${name}" =~ ^[a-z][a-z0-9_]*$ ]] || lab_die -c 2 "not a column name in ${conf}: '${name}'"
    [[ -z "${at[${name}]+x}" ]] || lab_die -c 2 "column ${name} is named twice in ${conf}"
    at["${name}"]="${k}"
done
[[ -n "${at[ens]+x}" ]] || lab_die -c 2 "SWEEP of ${conf} has no ens column"

# The manifest's rows of this variant, in order.
manifest="${conf%/lammps/*}/runs/manifest.csv"
[[ -f "${manifest}" ]] || lab_die -c 2 "no manifest at ${manifest}"
grep -q '"' "${manifest}" && lab_die -c 2 "${manifest} holds a quoted field; refusing to read it"
IFS=, read -r -a mcols <"${manifest}"
declare -A mat=()
for k in "${!mcols[@]}"; do
    mat["${mcols[k]%$'\r'}"]="${k}"
done
for name in variant run_name; do
    [[ -n "${mat[${name}]+x}" ]] || lab_die -c 2 "${manifest} has no ${name} column"
done
mrows=()
while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -n "${line}" ]] || continue
    IFS=, read -r -a f <<<"${line}"
    [[ "${f[${mat[variant]}]-}" == "${variant}" ]] && mrows+=("${line}")
done < <(tail -n +2 "${manifest}")

seed_check=0
[[ -n "${at[seed_group]+x}" && -n "${mat[seed]+x}" ]] && seed_check=1

printf 'run\ti'
printf '\t%s' "${columns[@]}"
printf '\n'
n=0
for r in "${!SWEEP[@]}"; do
    read -r -a values <<<"${SWEEP[r]}"
    ((${#values[@]} == ${#columns[@]})) ||
        lab_die -c 2 "row $((r + 1)) of SWEEP has ${#values[@]} values for ${#columns[@]} columns"
    ens="${values[${at[ens]}]}"
    if [[ ! "${ens}" =~ ^([0-9]+)-([0-9]+)$ ]] || ((10#${BASH_REMATCH[1]} > 10#${BASH_REMATCH[2]})); then
        lab_die -c 2 "row $((r + 1)) of SWEEP: ens is not first-last: '${ens}'"
    fi
    first=$((10#${BASH_REMATCH[1]})) last=$((10#${BASH_REMATCH[2]}))
    for ((i = first; i <= last; i++)); do
        ((n < ${#mrows[@]})) ||
            lab_die -c 2 "${manifest} has fewer rows of variant ${variant} than its sweep has runs"
        IFS=, read -r -a f <<<"${mrows[n]}"
        run="${f[${mat[run_name]}]}"
        [[ "${run}" =~ ^[A-Za-z0-9][A-Za-z0-9.]*$ ]] ||
            lab_die -c 2 "not a run name in ${manifest}: '${run}'"
        if [[ -n "${mat[ens]+x}" && "${f[${mat[ens]}]}" != "${i}" ]]; then
            lab_die -c 2 "${run}: the manifest's ens is ${f[${mat[ens]}]}, the sweep's $i"
        fi
        if ((seed_check)); then
            [[ "${values[${at[seed_group]}]}" =~ ^[0-9]+$ ]] ||
                lab_die -c 2 "row $((r + 1)) of SWEEP: seed_group is not a number"
            seed=$((${values[${at[seed_group]}]} + i))
            [[ "${f[${mat[seed]}]}" == "${seed}" ]] ||
                lab_die -c 2 "${run}: the manifest's seed is ${f[${mat[seed]}]}, the sweep's ${seed}"
        fi
        printf '%s\t%s' "${run}" "${i}"
        printf '\t%s' "${values[@]}"
        printf '\n'
        n=$((n + 1))
    done
done
((n == ${#mrows[@]})) ||
    lab_die -c 2 "${manifest} has ${#mrows[@]} rows of variant ${variant}; its sweep has ${n} runs"
