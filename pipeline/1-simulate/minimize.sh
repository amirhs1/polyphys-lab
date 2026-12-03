#!/bin/bash
# The minimize job of one run, submitted by submit.sh, which gives its
# resources from the variant's study.conf and starts it in the run's
# folder. pipeline/1-simulate/README.md is the runbook.
#
#   minimize.sh STUDY VARIANT
#
# Runs LAMMPS on minimize_initial_config.lmp with the variant's MODULES; LAMMPS's
# output goes to minimize_initial_config-output.txt and its log to log.minimize_initial_config.
# Exit codes: LAMMPS's own, or 2 refused.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

lab_job_begin minimize
(($# == 2)) || lab_die -c 2 "usage: minimize.sh STUDY VARIANT"
unset MODULES
lab_load_study "$1" "$2"
lab_require MODULES
[[ -f minimize_initial_config.lmp ]] || lab_die -c 2 "no minimize_initial_config.lmp in ${PWD}: not a run folder"
# shellcheck disable=SC2153  # MODULES is set by the study.conf
read -r -a mods <<<"${MODULES}"
for mod in "${mods[@]}"; do
    [[ "${mod}" =~ ^[A-Za-z0-9][A-Za-z0-9._/+-]*$ ]] ||
        lab_die -c 2 "not a module name in MODULES: '${mod}'"
done
declare -F module >/dev/null || command -v module >/dev/null ||
    lab_die -c 2 "there is no module command"
# Module scripts read variables that may be unset.
set +u
module --force purge || lab_die -c 2 "module purge failed"
module load "${mods[@]}" || lab_die -c 2 "module load ${mods[*]} failed"
# The begin block lists the modules before this load; list them again.
module list 2>&1 || true
set -u
lab_log "loaded the modules ${mods[*]}"

lab_run -o minimize_initial_config-output.txt -f log.minimize_initial_config minimize \
    srun --label --ntasks=1 lmp -in minimize_initial_config.lmp -log log.minimize_initial_config
