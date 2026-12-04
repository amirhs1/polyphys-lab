#!/bin/bash
# Prints the resources of one run's production job: those of its size
# class, from the variant's study.conf. submit.sh and 2-restart's
# submit.sh read it. pipeline/1-simulate/README.md is the runbook.
#
#   resources.sh STUDY VARIANT RUN <SWEEP
#   resources.sh STUDY VARIANT --minimize
#
# stdin is the output of sweep.sh. stdout, tab-separated: cores, memory
# per core, time. With --minimize it prints the resources of a minimize
# job instead, and reads no sweep. Every table of resources is checked
# either way. Exit codes: 0 printed, 1 a run that no size class holds,
# 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

# keyword_value NAME KEYWORD: the whole number that follows KEYWORD in a
# run's name, where KEYWORD starts the name or follows a digit; nothing
# when there is none.
keyword_value() {
    [[ "$1" =~ (^|[0-9])$2([0-9]+)([^0-9.]|\.[^0-9]|$) ]] || return 0
    printf '%s' "$((10#${BASH_REMATCH[2]}))"
}

# check_resources WHAT CORES MEMORY TIME: refuse a row that sbatch could
# not take.
check_resources() {
    [[ "${2-}" =~ ^[1-9][0-9]*$ && "${3-}" =~ ^[1-9][0-9]*[KMGT]?$ &&
        "${4-}" =~ ^([0-9]+-)?[0-9]+(:[0-9]+){0,2}$ ]] ||
        lab_die -c 2 "$1 is not cores, memory per core, and time: '${*:2}'"
}

(($# == 3)) || lab_die -c 2 "usage: resources.sh STUDY VARIANT RUN|--minimize"
study="$1" variant="$2" run="$3"

unset RESOURCES NOCROWD_RESOURCES MINIMIZE_RESOURCES PARTICLE_COLUMNS CROWD_KEYWORD
lab_load_study "${study}" "${variant}"
lab_require PARTICLE_COLUMNS NOCROWD_RESOURCES MINIMIZE_RESOURCES
if [[ "$(declare -p RESOURCES 2>/dev/null)" != "declare -a"* ]] || ((${#RESOURCES[@]} == 0)); then
    lab_die -c 2 "study.conf sets no RESOURCES rows"
fi
[[ "${CROWD_KEYWORD:-}" =~ ^[A-Za-z]*$ ]] ||
    lab_die -c 2 "not a keyword in study.conf: '${CROWD_KEYWORD}'"
for row in "${RESOURCES[@]}"; do
    read -r -a r <<<"${row}"
    [[ "${r[0]-}" =~ ^[0-9]+$ ]] || lab_die -c 2 "not a RESOURCES row: '${row}'"
    check_resources "the RESOURCES row '${row}'" "${r[@]:1}"
done
read -r -a nocrowd <<<"${NOCROWD_RESOURCES}"
check_resources NOCROWD_RESOURCES "${nocrowd[@]}"
read -r -a minimize <<<"${MINIMIZE_RESOURCES}"
check_resources MINIMIZE_RESOURCES "${minimize[@]}"

if [[ "${run}" == --minimize ]]; then
    printf '%s\t%s\t%s\n' "${minimize[@]}"
    exit 0
fi

IFS=$'\t' read -r -a head || lab_die -c 2 "no sweep on stdin"
[[ "${head[0]-}" == run && "${head[1]-}" == i ]] ||
    lab_die -c 2 "stdin is not the output of sweep.sh"
columns=("${head[@]:2}")
read -r -a pcols <<<"${PARTICLE_COLUMNS[*]}"
particle_at=()
for name in "${pcols[@]}"; do
    found=""
    for k in "${!columns[@]}"; do
        [[ "${columns[k]}" != "${name}" ]] || found="${k}"
    done
    [[ -n "${found}" ]] || lab_die -c 2 "PARTICLE_COLUMNS names ${name}, which is no column of SWEEP"
    particle_at+=("${found}")
done
f=()
while IFS=$'\t' read -r -a row; do
    if [[ "${row[0]-}" == "${run}" ]]; then
        f=("${row[@]}")
        break
    fi
done
((${#f[@]})) || lab_die -c 2 "${run} is no run of the sweep of ${study}/${variant}"

# The run's number of particles, and its size class.
count=0
for k in "${particle_at[@]}"; do
    value="${f[k + 2]-}"
    if [[ ! "${value}" =~ ^[0-9]+$ ]]; then
        lab__error "${run}: not a particle count: ${columns[k]}='${value}'"
        exit 1
    fi
    count=$((count + 10#${value}))
done
if [[ -n "${CROWD_KEYWORD:-}" && "$(keyword_value "${run}" "${CROWD_KEYWORD}")" == 0 ]]; then
    printf '%s\t%s\t%s\n' "${nocrowd[@]}"
    exit 0
fi
for row in "${RESOURCES[@]}"; do
    read -r -a r <<<"${row}"
    if ((count <= r[0])); then
        printf '%s\t%s\t%s\n' "${r[@]:1}"
        exit 0
    fi
done
lab__error "${run}: no RESOURCES row holds ${count} particles"
exit 1
