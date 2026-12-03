# shellcheck shell=bash
# Tests of pipeline/1-simulate: sweep.sh, generate.sh, submit.sh, the two
# job scripts, and check.sh, on a made-up study and run folders that each
# test builds. Python is replaced by a stub that gives a space for each
# run name, and sbatch, srun, sacct, and module by the harness's stubs.

# --- Fixtures -----------------------------------------------------------

# _s_setup: a made-up study with three runs (two replicates of a row
# without crowders, and one run that reads the shared relaxed chain),
# site settings, an empty study root, and the Python stub. Sets P (the
# stage), R (the root), C (the study.conf), and M (the manifest).
_s_setup() {
    local study="${T}/projects/mockstudy"
    mkdir -p "${study}/lammps/plain" "${study}/lammps/start" "${study}/runs"
    C="${study}/lammps/plain/study.conf"
    M="${study}/runs/manifest.csv"
    cat >"${C}" <<'CONF'
STUDY="mockstudy"
VARIANT="plain"
START_DATA="chain.data"
RELAXED_DATA="relaxed.data"
MODULES="StdEnv/1 lammps/1"
CROWD_KEYWORD="nc"
SWEEP=(
    # n_mon m_big n_crowd seed_group ens neigh_style neigh_skin relax_steps
    "10 2 0  100 1-2 bin   0.3 500"
    "10 2 50 200 1-1 multi 0.3 shared"
)
RESOURCES=(
    # max_particles cores mem_per_cpu time
    "20  2 1G 0-01:00"
    "100 4 2G 1-00:00"
)
PARTICLE_COLUMNS="n_mon n_crowd"
NOCROWD_RESOURCES="1 500M 0-00:30"
MINIMIZE_RESOURCES="1 500M 0-00:10"
CONF
    cat >"${M}" <<'CSV'
variant,run_name,ens,seed
other,X1nc0ens1.ring,1,1
plain,N10nc0ens1.ring,1,101
plain,N10nc0ens2.ring,2,102
plain,N10nc50ens1.ring,1,201
CSV
    # shellcheck disable=SC2016  # LAMMPS text, not shell
    printf 'variable loop_steps index 5\nrun ${loop_steps}\n' \
        >"${study}/lammps/plain/production.lmp"
    printf 'variable relax_steps index 100  # a default\nvariable neigh_skin equal 1\n' \
        >"${study}/lammps/plain/minimize.lmp"
    echo chain >"${study}/lammps/start/chain.data"
    echo relaxed >"${study}/lammps/start/relaxed.data"
    export LAB_PROJECTS_DIR="${T}/projects"
    export LAB_CLUSTER_CONF="${T}/site.conf"
    echo 'LAB_PYTHON_ENV=""' >"${LAB_CLUSTER_CONF}"
    P="${LAB_TEST_ROOT}/pipeline/1-simulate"
    R="${T}/data/Mock"
    mkdir -p "${R}"
    # The Python stub: for each run name on stdin, the name and a space,
    # "sp" and the name up to its crowders; exits with FAKE_SPACE_CODE.
    cat >"${T}/bin/fakepython" <<'STUB'
#!/usr/bin/env bash
while IFS= read -r run; do
    printf '%s\t%s\n' "${run}" "sp${run%%nc*}"
done
exit "${FAKE_SPACE_CODE:-0}"
STUB
    chmod +x "${T}/bin/fakepython"
    export LAB_SIMULATE_PYTHON="${T}/bin/fakepython"
    A="${R}/simsAll/spN10-simsAll/N10nc0ens1.ring"
    B="${R}/simsAll/spN10-simsAll/N10nc50ens1.ring"
}

_s_generate() {
    run_script "${P}/generate.sh" mockstudy plain --root "${R}" "$@"
}

_s_submit() {
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" "$@"
}

# _s_check [ARGS...]: check.sh on the first run; sets LINE to its line.
_s_check() {
    run_script "${P}/check.sh" mockstudy plain --root "${R}" --run N10nc0ens1.ring "$@"
    assert_status 0
    LINE="$(cat "${T}/out")"
}

# _s_out FILE CODE: a job's output with the lab's begin block and a job
# line with CODE.
_s_out() {
    printf 'Lab job begin at: 2026-01-01T00:00:00Z\n  label: production\nProgram finished with exit code %s at: 2026-01-01T01:00:00Z\n' \
        "$2" >"$1"
}

# --- sweep.sh -----------------------------------------------------------

# The sweep is printed once per replicate, under the manifest's names of
# the variant, with the columns of the comment line that opens SWEEP.
test_simulate_sweep_expands_the_rows() {
    _s_setup
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 0
    assert_content "${T}/out" "$(printf '%s\n' \
        $'run\ti\tn_mon\tm_big\tn_crowd\tseed_group\tens\tneigh_style\tneigh_skin\trelax_steps' \
        $'N10nc0ens1.ring\t1\t10\t2\t0\t100\t1-2\tbin\t0.3\t500' \
        $'N10nc0ens2.ring\t2\t10\t2\t0\t100\t1-2\tbin\t0.3\t500' \
        $'N10nc50ens1.ring\t1\t10\t2\t50\t200\t1-1\tmulti\t0.3\tshared')"
}

# A sweep that its manifest does not match is refused: a seed, a
# replicate, or the number of runs.
test_simulate_sweep_refuses_a_manifest_that_differs() {
    _s_setup
    local good
    good="$(cat "${M}")"
    printf '%s\n' "${good/ens2.ring,2,102/ens2.ring,2,999}" >"${M}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "a seed that differs"
    assert_match "${T}/err" "the manifest's seed is 999, the sweep's 102"
    printf '%s\n' "${good/ens2.ring,2,102/ens2.ring,3,102}" >"${M}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "a replicate that differs"
    printf '%s\n' "${good}" | grep -v 'nc50' >"${M}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "a run missing from the manifest"
    printf '%s\nplain,N10nc50ens2.ring,2,202\n' "${good}" >"${M}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "a run more in the manifest"
}

# A SWEEP without its comment line, with a row of another width, or with
# an ens that is no range is refused.
test_simulate_sweep_refuses_a_malformed_table() {
    _s_setup
    local good
    good="$(cat "${C}")"
    printf '%s\n' "${good}" | grep -v '# n_mon' >"${C}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "no comment line"
    assert_match "${T}/err" 'does not open with a comment line'
    printf '%s\n' "${good/0.3 shared/shared}" >"${C}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "a short row"
    assert_match "${T}/err" 'row 2 of SWEEP has 7 values for 8 columns'
    printf '%s\n' "${good/1-2 bin/2 bin}" >"${C}"
    run_script "${P}/sweep.sh" mockstudy plain
    assert_status 2 "an ens that is no range"
}

# --- generate.sh --------------------------------------------------------

# A run folder holds input.lmp and minimize_initial_config.lmp, each the
# variant's input under the run's header, the start file, and restarts/.
test_simulate_generate_makes_the_run_folder() {
    _s_setup
    _s_generate
    assert_status 0
    assert_content "${T}/out" "$(printf '%s\n' \
        $'NEW\tspN10\tN10nc0ens1.ring' $'NEW\tspN10\tN10nc0ens2.ring' \
        $'NEW\tspN10\tN10nc50ens1.ring')"
    [[ "$(cd "${A}" && find . | sort | tr '\n' ' ')" == \
        ". ./chain.data ./input.lmp ./minimize_initial_config.lmp ./restarts " ]] ||
        fail "the run folder holds: $(ls -A "${A}")"
    assert_content "${A}/chain.data" chain
    # shellcheck disable=SC2016  # LAMMPS text, not shell
    assert_content "${A}/input.lmp" '# The sweep row of N10nc0ens1.ring (mockstudy, variant plain), written by 1-simulate.
variable n_mon equal 10
variable mass2 equal 2
variable n_crowd equal 0
variable randseed equal 101
variable i equal 1
variable neigh_style string bin
variable neigh_skin equal 0.3
variable relax_steps equal 500
variable loop_steps index 5
run ${loop_steps}'
    assert_match "${R}/simsAll/spN10-simsAll/N10nc0ens2.ring/input.lmp" '^variable randseed equal 102$'
    assert_match "${R}/simsAll/spN10-simsAll/N10nc0ens2.ring/input.lmp" '^variable i equal 2$'
}

# A name that an input itself defines as an index variable is written as
# one in that input's header, and as `equal` in the other input's.
test_simulate_generate_header_follows_the_input() {
    _s_setup
    _s_generate
    assert_match "${A}/minimize_initial_config.lmp" '^variable relax_steps index 500$'
    assert_match "${A}/minimize_initial_config.lmp" '^variable neigh_skin equal 0\.3$'
    assert_match "${A}/input.lmp" '^variable relax_steps equal 500$'
    [[ "$(tail -n 2 "${A}/minimize_initial_config.lmp")" == \
        "$(cat "${T}/projects/mockstudy/lammps/plain/minimize.lmp")" ]] ||
        fail "the input does not follow its header"
}

# A run whose relax_steps is "shared" gets the relaxed chain, and neither
# a minimize input nor the start file.
test_simulate_generate_shared_relaxed_chain() {
    _s_setup
    _s_generate
    [[ "$(cd "${B}" && find . | sort | tr '\n' ' ')" == \
        ". ./input.lmp ./relaxed.data ./restarts " ]] ||
        fail "the run folder holds: $(ls -A "${B}")"
    assert_match "${B}/input.lmp" '^variable relax_steps string shared$'
    rm "${T}/projects/mockstudy/lammps/start/relaxed.data"
    _s_generate --run 'N10nc50*'
    assert_status 2 "no relaxed chain in start/"
}

# A second run keeps every folder as it is, whatever a run added to it; a
# folder whose input differs is an error for that run, and is left.
test_simulate_generate_never_overwrites() {
    _s_setup
    _s_generate
    echo "a log" >"${A}/log.lammps"
    local before
    before="$(snapshot "${R}")"
    _s_generate
    assert_status 0
    assert_match "${T}/out" $'^EXISTS\tspN10\tN10nc0ens1.ring$'
    [[ "$(grep -c '^EXISTS' "${T}/out")" -eq 3 ]] || fail "not every run exists"
    [[ "$(snapshot "${R}")" == "${before}" ]] || fail "a second run changed the root"
    echo "edited" >>"${A}/input.lmp"
    before="$(snapshot "${R}")"
    _s_generate
    assert_status 1
    assert_match "${T}/out" $'^ERROR\tspN10\tN10nc0ens1.ring$'
    assert_match "${T}/err" 'exists and its input.lmp differs'
    [[ "$(snapshot "${R}")" == "${before}" ]] || fail "the differing folder was changed"
    [[ -z "$(find "${R}" -name '.*.part.*')" ]] || fail "a partial folder is left"
}

# The dry run lists the runs and writes nothing under the root.
test_simulate_generate_dry_run() {
    _s_setup
    _s_generate --dry-run
    assert_status 0
    [[ "$(grep -c $'^DRY\tspN10\t' "${T}/out")" -eq 3 ]] || fail "dry run lines: $(cat "${T}/out")"
    [[ -z "$(ls -A "${R}")" ]] || fail "the dry run wrote: $(ls -A "${R}")"
}

# --run limits the runs made; a pattern that matches none is refused.
test_simulate_generate_run_filter() {
    _s_setup
    _s_generate --run '*ens2.ring' --run 'N10nc50*'
    assert_status 0
    [[ "$(cut -f3 "${T}/out" | tr '\n' ' ')" == "N10nc0ens2.ring N10nc50ens1.ring " ]] ||
        fail "runs made: $(cat "${T}/out")"
    assert_missing "${A}"
    _s_generate --run 'nothing*'
    assert_status 2 "no run matches"
}

# Refused before any write: no root, a root in a git working tree, a
# parser that fails, and a usage error.
test_simulate_generate_refusals() {
    _s_setup
    run_script "${P}/generate.sh" mockstudy plain --root "${T}/nowhere"
    assert_status 2 "no such root"
    run_script "${P}/generate.sh" mockstudy plain
    assert_status 2 "no --root"
    FAKE_SPACE_CODE=1 _s_generate
    assert_status 2 "a parser that fails"
    assert_match "${T}/err" "cannot read the runs' spaces"
    command -v git >/dev/null || skip "git not installed"
    git -C "${R}" init -q
    _s_generate
    assert_status 2 "a git working tree"
    rm -rf "${R}/.git"
    [[ -z "$(ls -A "${R}")" ]] || fail "a refusal wrote: $(ls -A "${R}")"
}

# A sweep value that is neither a number nor a word is an error for its
# runs, and leaves no folder.
test_simulate_generate_refuses_a_value_that_is_no_number_or_word() {
    _s_setup
    local good
    good="$(cat "${C}")"
    printf '%s\n' "${good/1-2 bin/1-2 a;b}" >"${C}"
    _s_generate
    assert_status 1
    assert_match "${T}/err" "neigh_style is neither a number nor a word: 'a;b'"
    assert_missing "${A}"
    assert_exists "${B}/input.lmp"
    [[ -z "$(find "${R}" -name '.*.part.*')" ]] || fail "a partial folder is left"
}

# --- submit.sh ----------------------------------------------------------

# A run with a minimize input is two jobs in its folder, production after
# minimize; a run without one is one job. Each gets its size class, and
# the folder a record of its jobs.
test_simulate_submit_jobs_and_resources() {
    _s_setup
    _s_generate
    stub sbatch 'echo 4242'
    _s_submit --run 'N10nc0ens1.ring' --run 'N10nc50*'
    assert_status 0
    local calls
    calls="$(stub_calls sbatch | cut -f2)"
    [[ "$(wc -l <<<"${calls}")" -eq 3 ]] || fail "sbatch calls: ${calls}"
    [[ "$(sed -n 1p <<<"${calls}")" == "sbatch --parsable --chdir=${A} --job-name=N10nc0ens1.ring --output=${A}/minimize-%j.out --ntasks=1 --mem-per-cpu=500M --time=0-00:10 ${P}/minimize.sh mockstudy plain" ]] ||
        fail "the minimize call: $(sed -n 1p <<<"${calls}")"
    [[ "$(sed -n 2p <<<"${calls}")" == "sbatch --parsable --chdir=${A} --job-name=N10nc0ens1.ring --output=${A}/slurm-%j.out --nodes=1 --ntasks=1 --mem-per-cpu=500M --time=0-00:30 --dependency=afterok:4242 --kill-on-invalid-dep=yes ${P}/production.sh mockstudy plain" ]] ||
        fail "the production call: $(sed -n 2p <<<"${calls}")"
    [[ "$(sed -n 3p <<<"${calls}")" == "sbatch --parsable --chdir=${B} --job-name=N10nc50ens1.ring --output=${B}/slurm-%j.out --nodes=1 --ntasks=4 --mem-per-cpu=2G --time=1-00:00 ${P}/production.sh mockstudy plain" ]] ||
        fail "the call of the run without a minimize input: $(sed -n 3p <<<"${calls}")"
    ! grep -qE -- '--account|-A |--mail' <<<"${calls}" || fail "an identity is passed"
    assert_content "${T}/out" "$(printf '%s\n' \
        $'SUBMITTED\tN10nc0ens1.ring\t4242\t4242\t1\t500M\t0-00:30' \
        $'SUBMITTED\tN10nc50ens1.ring\t-\t4242\t4\t2G\t1-00:00')"
    assert_match "${A}/jobs.tsv" $'^minimize\t4242\t'
    assert_match "${A}/jobs.tsv" $'^production\t4242\t'
    assert_no_match "${B}/jobs.tsv" '^minimize'
}

# A run that was submitted, by its record or by a job's output, is not
# submitted again.
test_simulate_submit_skips_a_submitted_run() {
    _s_setup
    _s_generate
    stub sbatch 'echo 4242'
    _s_submit
    : >"${STUB_LOG}"
    rm "${B}/jobs.tsv"
    : >"${B}/slurm-7.out"
    _s_submit
    assert_status 0
    assert_not_called sbatch
    [[ "$(grep -c '^SKIP' "${T}/out")" -eq 3 ]] || fail "not every run is skipped: $(cat "${T}/out")"
}

# With LAB_DRY_RUN=1 the commands are printed, and nothing is submitted
# or recorded.
test_simulate_submit_dry_run() {
    _s_setup
    _s_generate
    LAB_DRY_RUN=1 _s_submit --run 'N10nc0ens1.ring'
    assert_status 0
    assert_not_called sbatch
    assert_match "${T}/err" '^dry run: sbatch --parsable .*/minimize\.sh mockstudy plain'
    assert_match "${T}/err" '^dry run: sbatch --parsable .*--dependency=afterok:\\<job\\ id\\> --kill-on-invalid-dep=yes .*/production\.sh'
    assert_match "${T}/out" $'^DRY\tN10nc0ens1.ring\t'
    assert_missing "${A}/jobs.tsv"
}

# When a run's minimize job is not submitted, its production job is not
# either; the other runs are still submitted, and the stage exits 1.
test_simulate_submit_goes_on_after_a_failed_sbatch() {
    _s_setup
    _s_generate
    stub sbatch '[[ "$*" != *minimize.sh* ]] || exit 1; echo 4242'
    _s_submit
    assert_status 1
    [[ "$(stub_calls sbatch | grep -c 'production\.sh')" -eq 1 ]] ||
        fail "production jobs: $(stub_calls sbatch)"
    assert_match "${T}/out" $'^ERROR\tN10nc0ens1.ring\t-\t-\t'
    assert_match "${T}/out" $'^SUBMITTED\tN10nc50ens1.ring\t'
    assert_missing "${A}/jobs.tsv"
}

# A run with no folder, or larger than every size class, is an error for
# that run; a study.conf without PARTICLE_COLUMNS, or one that names no
# column of SWEEP, is refused.
test_simulate_submit_refusals() {
    _s_setup
    _s_generate --run 'N10nc50*'
    stub sbatch 'echo 4242'
    local good
    good="$(cat "${C}")"
    printf '%s\n' "${good/\"100 4 2G 1-00:00\"/}" >"${C}"
    _s_submit
    assert_status 1
    assert_match "${T}/err" 'N10nc0ens1.ring: 0 run folders'
    assert_match "${T}/err" 'N10nc50ens1.ring: no RESOURCES row holds 60 particles'
    assert_not_called sbatch
    printf '%s\n' "${good}" | grep -v PARTICLE_COLUMNS >"${C}"
    _s_submit
    assert_status 2 "no PARTICLE_COLUMNS"
    printf '%s\n' "${good/n_mon n_crowd\"/n_mon n_other\"}" >"${C}"
    _s_submit
    assert_status 2 "a particle column that SWEEP does not have"
    printf '%s\n' "${good/1G 0-01:00/1G soon}" >"${C}"
    _s_submit
    assert_status 2 "a time that is none"
}

# --- The job scripts ----------------------------------------------------

# production.sh loads the variant's modules after a purge and lists them,
# runs LAMMPS on input.lmp under srun --label, and ends with LAMMPS's exit
# code.
test_simulate_production_job() {
    _s_setup
    _s_generate
    stub module "echo \"module \$*\" >>\"${T}/order\""
    stub srun 'echo "0: LAMMPS output"'
    cd "${A}" || fail "no run folder"
    run_script "${P}/production.sh" mockstudy plain
    assert_status 0
    assert_content "${T}/order" "module list
module --force purge
module load StdEnv/1 lammps/1
module list"
    [[ "$(stub_calls srun)" == "${A}"$'\t'"srun --label lmp -in input.lmp -log log.lammps" ]] ||
        fail "srun call: $(stub_calls srun)"
    assert_content "${A}/output.txt" "0: LAMMPS output"
    assert_match "${T}/out" '^Lab job begin at: '
    assert_match "${T}/out" '^Program finished with exit code 0 at: '
    stub srun 'echo "ERROR: Lost atoms" >log.lammps; exit 3'
    run_script "${P}/production.sh" mockstudy plain
    assert_status 3
    assert_match "${T}/out" '^Program finished with exit code 3 at: '
    assert_match "${T}/out" 'log.lammps:1:ERROR: Lost atoms'
}

# minimize.sh runs LAMMPS on the minimize input, on one task, with its
# own log and output; outside a run folder each job script is refused.
test_simulate_minimize_job() {
    _s_setup
    _s_generate
    cd "${A}" || fail "no run folder"
    run_script "${P}/minimize.sh" mockstudy plain
    assert_status 0
    [[ "$(stub_calls srun)" == "${A}"$'\t'"srun --label --ntasks=1 lmp -in minimize_initial_config.lmp -log log.minimize_initial_config" ]] ||
        fail "srun call: $(stub_calls srun)"
    assert_exists "${A}/minimize_initial_config-output.txt"
    : >"${STUB_LOG}"
    cd "${W}" || fail "no working folder"
    run_script "${P}/minimize.sh" mockstudy plain
    assert_status 2 "minimize.sh outside a run folder"
    run_script "${P}/production.sh" mockstudy plain
    assert_status 2 "production.sh outside a run folder"
    assert_match "${T}/out" '^Program finished with exit code 2 at: '
    assert_not_called srun
}

# --- check.sh -----------------------------------------------------------

# A run is COMPLETE only with a job line of code 0 and a log that ends
# with LAMMPS's wall-time line; either one alone is FAILED.
test_simulate_check_complete_needs_both() {
    _s_setup
    _s_generate
    _s_out "${A}/slurm-11.out" 0
    printf 'Loop time of 1\nTotal wall time: 0:00:01\n' >"${A}/log.lammps"
    _s_check
    [[ "${LINE}" == $'COMPLETE\tspN10\tN10nc0ens1.ring\t11\t-' ]] || fail "complete: ${LINE}"
    printf 'Loop time of 1\n' >"${A}/log.lammps"
    _s_check
    [[ "${LINE}" == $'FAILED\tspN10\tN10nc0ens1.ring\t11\texit code 0, but log.lammps does not end with Total wall time' ]] ||
        fail "code 0 without the end of the log: ${LINE}"
    printf 'Total wall time: 0:00:01\n' >"${A}/log.lammps"
    _s_out "${A}/slurm-11.out" 1
    _s_check
    [[ "${LINE}" == $'FAILED\tspN10\tN10nc0ens1.ring\t11\texit code 1' ]] || fail "code 1: ${LINE}"
}

# A run with no folder or no record is NOT_SUBMITTED; a submitted run
# with no job line is UNFINISHED; a failed minimize job is FAILED.
test_simulate_check_before_the_job_ends() {
    _s_setup
    mkdir -p "${R}/simsAll"
    _s_check
    [[ "${LINE}" == $'NOT_SUBMITTED\t-\tN10nc0ens1.ring\t-\tno run folder' ]] || fail "no folder: ${LINE}"
    _s_generate
    _s_check
    [[ "${LINE}" == $'NOT_SUBMITTED\tspN10\tN10nc0ens1.ring\t-\tno record of a submission' ]] ||
        fail "no record: ${LINE}"
    printf 'minimize\t5\tT\nproduction\t6\tT\n' >"${A}/jobs.tsv"
    _s_check
    [[ "${LINE}" == $'UNFINISHED\tspN10\tN10nc0ens1.ring\t6\tsubmitted; no slurm-*.out yet' ]] ||
        fail "pending: ${LINE}"
    echo "Lab job begin at: 2026-01-01T00:00:00Z" >"${A}/slurm-6.out"
    _s_check
    [[ "${LINE}" == $'UNFINISHED\tspN10\tN10nc0ens1.ring\t6\tno job line in slurm-6.out' ]] ||
        fail "running: ${LINE}"
    rm "${A}/slurm-6.out"
    _s_out "${A}/minimize-5.out" 1
    _s_check
    [[ "${LINE}" == $'FAILED\tspN10\tN10nc0ens1.ring\t-\tminimize-5.out: exit code 1' ]] ||
        fail "a failed minimize job: ${LINE}"
}

# Two SLURM outputs in a run folder, or two folders of a run, are
# AMBIGUOUS, and a job line without a begin block is LEGACY: none is
# read as complete, and none is skipped.
test_simulate_check_reports_what_it_cannot_read() {
    _s_setup
    _s_generate
    printf 'Total wall time: 0:00:01\n' >"${A}/log.lammps"
    echo "Program finished with exit code 0 at: a date" >"${A}/slurm-3.out"
    _s_check
    [[ "${LINE}" == $'LEGACY\tspN10\tN10nc0ens1.ring\t3\ta job line without a begin block in slurm-3.out' ]] ||
        fail "legacy: ${LINE}"
    _s_out "${A}/slurm-4.out" 0
    _s_check
    [[ "${LINE}" == $'AMBIGUOUS\tspN10\tN10nc0ens1.ring\t-\t2 SLURM outputs: slurm-3.out slurm-4.out' ]] ||
        fail "two outputs: ${LINE}"
    mkdir -p "${R}/simsAll/other-simsAll/N10nc0ens1.ring"
    _s_check
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\t2 run folders' ]] || fail "two folders: ${LINE}"
}

# With --sacct, a job with no job line that SLURM ended is FAILED with
# its state, and one that SLURM still runs stays UNFINISHED.
test_simulate_check_reads_the_accounting() {
    _s_setup
    _s_generate
    echo "Lab job begin at: 2026-01-01T00:00:00Z" >"${A}/slurm-6.out"
    stub sacct 'echo "6|TIMEOUT|0:0|node1|1-00:00:00||3G"; echo "6.batch|CANCELLED|0:15|node1|1-00:00:00|1G|"'
    _s_check --sacct
    [[ "${LINE}" == $'FAILED\tspN10\tN10nc0ens1.ring\t6\tno job line in slurm-6.out; SLURM state TIMEOUT' ]] ||
        fail "a time limit: ${LINE}"
    stub_calls sacct | grep -q -- '-j 6 ' || fail "sacct call: $(stub_calls sacct)"
    stub sacct 'echo "6|RUNNING|0:0|node1|00:10:00||3G"'
    _s_check --sacct
    [[ "${LINE}" == $'UNFINISHED\tspN10\tN10nc0ens1.ring\t6\tno job line in slurm-6.out; SLURM state RUNNING' ]] ||
        fail "a running job: ${LINE}"
    : >"${STUB_LOG}"
    _s_check
    assert_not_called sacct "sacct without --sacct"
}

# check.sh reports every run of the variant, counts the statuses, and
# changes nothing under the root.
test_simulate_check_changes_nothing() {
    _s_setup
    _s_generate
    _s_out "${A}/slurm-11.out" 0
    printf 'Total wall time: 0:00:01\n' >"${A}/log.lammps"
    local before
    before="$(snapshot "${R}")"
    run_script "${P}/check.sh" mockstudy plain --root "${R}"
    assert_status 0
    [[ "$(cut -f1 "${T}/out" | tr '\n' ' ')" == "COMPLETE NOT_SUBMITTED NOT_SUBMITTED " ]] ||
        fail "statuses: $(cat "${T}/out")"
    assert_match "${T}/err" 'runs: COMPLETE 1 FAILED 0 UNFINISHED 0 NOT_SUBMITTED 2 AMBIGUOUS 0 LEGACY 0'
    [[ "$(snapshot "${R}")" == "${before}" ]] || fail "check.sh changed the root"
    run_script "${P}/check.sh" mockstudy plain --root "${T}/nowhere"
    assert_status 2 "no such root"
}
