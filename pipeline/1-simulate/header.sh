#!/bin/bash
# Prints the header of one run's copy of one of its variant's inputs: a
# LAMMPS variable line per column of the run's sweep row. generate.sh and
# 2-restart's prepare.sh write it above the input.
# pipeline/1-simulate/README.md is the runbook.
#
#   header.sh STUDY VARIANT INPUT RUN <SWEEP
#
# INPUT is the name of an input in the variant's folder, such as
# production.lmp; stdin is the output of sweep.sh. A name that INPUT
# itself defines as an index variable is written as an index variable, so
# that its own line and a -var on the command line still work; any other
# value is written as `equal` when it is a number and as `string` when it
# is a word. Exit codes: 0 printed, 1 a value that is neither, 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

(($# == 4)) || lab_die -c 2 "usage: header.sh STUDY VARIANT INPUT RUN <SWEEP"
study="$1" variant="$2" input_name="$3" run="$4"
[[ "${input_name}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
    lab_die -c 2 "not the name of an input: '${input_name}'"
lab_study_conf conf "${study}" "${variant}"
lab_load_study "${study}" "${variant}"
input="$(dirname -- "${conf}")/${input_name}"
[[ -f "${input}" ]] || lab_die -c 2 "no ${input_name} in $(dirname -- "${conf}")"

# The sweep columns that the inputs read under another name; ens is
# written as i, the run's replicate, and seed_group as randseed,
# seed_group + i.
declare -A RENAME=([m_big]=mass2 [ens]=i [seed_group]=randseed)
NUMBER='^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?$'
WORD='^[A-Za-z][A-Za-z0-9_]*$'

IFS=$'\t' read -r -a head || lab_die -c 2 "no sweep on stdin"
[[ "${head[0]-}" == run && "${head[1]-}" == i ]] ||
    lab_die -c 2 "stdin is not the output of sweep.sh"
columns=("${head[@]:2}")
f=()
while IFS=$'\t' read -r -a row; do
    if [[ "${row[0]-}" == "${run}" ]]; then
        f=("${row[@]}")
        break
    fi
done
((${#f[@]})) || lab_die -c 2 "${run} is no run of the sweep of ${study}/${variant}"
i="${f[1]}"

# The names that the input itself defines as index variables.
indexed=" $(sed 's/#.*//' "${input}" |
    awk '$1 == "variable" && $3 == "index" { print $2 }' | tr '\n' ' ')"

lines=()
for k in "${!columns[@]}"; do
    name="${columns[k]}" value="${f[k + 2]-}"
    case "${name}" in
        ens) value="${i}" ;;
        seed_group) value=$((10#${value} + i)) ;;
    esac
    name="${RENAME[${name}]:-${name}}"
    if [[ ! "${value}" =~ ${NUMBER} && ! "${value}" =~ ${WORD} ]]; then
        lab__error "${run}: ${name} is neither a number nor a word: '${value}'"
        exit 1
    elif [[ "${indexed}" == *" ${name} "* ]]; then
        style=index
    elif [[ "${value}" =~ ${NUMBER} ]]; then
        style=equal
    else
        style=string
    fi
    lines+=("variable ${name} ${style} ${value}")
done
# shellcheck disable=SC2153  # STUDY and VARIANT are set by the study.conf
printf '# The sweep row of %s (%s, variant %s), written by 1-simulate.\n' \
    "${run}" "${STUDY}" "${VARIANT}"
printf '%s\n' "${lines[@]}"
