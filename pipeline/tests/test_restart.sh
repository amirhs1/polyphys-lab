# shellcheck shell=bash
# Tests of pipeline/2-restart: prepare.sh, continue.sh, and submit.sh,
# and of what 1-simulate's check.sh, generate.sh, and submit.sh do with a
# restarted or continued run, on a made-up study and run folders that each test builds. Python is
# replaced by a stub that gives a space for each run name, and sbatch and
# sacct by the harness's stubs.
#
# The made-up production starts at step 30 (10 + 20 steps of
# equilibration) and has 4 loops of 100 steps: its loops start at steps
# 30, 130, 230, and 330, and it ends at step 430.

# --- Fixtures -----------------------------------------------------------

# _r_setup: a made-up study with three runs, whose variant has a
# restart.lmp, site settings, and the three run folders that generate.sh
# makes. Sets P (the stage), S (1-simulate), R (the root), C (the
# study.conf), V (the variant's folder), D (the folder of the runs' space),
# and A and B (two run folders).
_r_setup() {
    local study="${T}/projects/mockstudy"
    V="${study}/lammps/plain"
    mkdir -p "${V}" "${study}/lammps/start" "${study}/runs"
    C="${V}/study.conf"
    cat >"${C}" <<'CONF'
STUDY="mockstudy"
VARIANT="plain"
START_DATA="chain.data"
MODULES="StdEnv/1 lammps/1"
CROWD_KEYWORD="nc"
EQUILIBRATION_STEPS="eq1_steps eq2_steps"
SWEEP=(
    # n_mon m_big n_crowd seed_group ens neigh_style
    "10 2 0  100 1-2 bin"
    "10 2 50 200 1-1 multi"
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
    cat >"${study}/runs/manifest.csv" <<'CSV'
variant,run_name,ens,seed
plain,N10nc0ens1.ring,1,101
plain,N10nc0ens2.ring,2,102
plain,N10nc50ens1.ring,1,201
CSV
    cat >"${V}/production.lmp" <<'LMP'
variable eq1_steps index 10  # the first equilibration
variable eq2_steps index 20
variable n_loops index 4
variable loop_steps index 100
run ${loop_steps}
LMP
    cat >"${V}/restart.lmp" <<'LMP'
variable loop_steps index 100
read_restart ${restart_file}
LMP
    echo chain >"${study}/lammps/start/chain.data"
    export LAB_PROJECTS_DIR="${T}/projects"
    export LAB_CLUSTER_CONF="${T}/site.conf"
    echo 'LAB_PYTHON_ENV=""' >"${LAB_CLUSTER_CONF}"
    P="${LAB_TEST_ROOT}/pipeline/2-restart"
    S="${LAB_TEST_ROOT}/pipeline/1-simulate"
    R="${T}/data/Mock"
    mkdir -p "${R}"
    cat >"${T}/bin/fakepython" <<'STUB'
#!/usr/bin/env bash
while IFS= read -r run; do
    printf '%s\t%s\n' "${run}" "sp${run%%nc*}"
done
STUB
    chmod +x "${T}/bin/fakepython"
    export LAB_SIMULATE_PYTHON="${T}/bin/fakepython"
    D="${R}/simsAll/spN10-simsAll"
    A="${D}/N10nc0ens1.ring"
    B="${D}/N10nc50ens1.ring"
    run_script "${S}/generate.sh" mockstudy plain --root "${R}"
    assert_status 0 "the fixture's run folders"
}

# _r_out FILE CODE: a job's output with the lab's begin block and a job
# line with CODE.
_r_out() {
    printf 'Lab job begin at: 2026-01-01T00:00:00Z\n  label: production\nProgram finished with exit code %s at: 2026-01-01T01:00:00Z\n' \
        "$2" >"$1"
}

# _r_stop DIR I STEP...: make the folder DIR that of a job of replicate I
# that failed, with a restart file at each STEP.
_r_stop() {
    local dir="$1" i="$2" step
    shift 2
    _r_out "${dir}/slurm-6.out" 1
    mkdir -p "${dir}/restarts"
    for step in "$@"; do
        echo "restart ${step}" >"${dir}/restarts/restart.${i}.${step}"
    done
}

# _r_log DIR SPEED...: a log.lammps in DIR with one Performance line per
# SPEED, in timesteps per second.
_r_log() {
    local dir="$1" speed
    shift
    for speed in "$@"; do
        printf 'Loop time of 5 on 4 procs\nPerformance: 86400.000 tau/day, %s timesteps/s, 1.0 katom-step/s\n' "${speed}"
    done >"${dir}/log.lammps"
}

_r_prepare() {
    run_script "${P}/prepare.sh" mockstudy plain --root "${R}" "$@"
}

_r_submit() {
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" "$@"
}

# _r_check RUN: 1-simulate's check.sh on RUN; sets LINE to its line.
_r_check() {
    run_script "${S}/check.sh" mockstudy plain --root "${R}" --run "$1"
    assert_status 0
    LINE="$(cat "${T}/out")"
}

# --- prepare.sh ---------------------------------------------------------

# A failed run is renamed RUN-incomplete with its files as they were, and
# gets a folder RUN-restart1 whose input.lmp is the variant's restart.lmp
# under the three restart variables and the run's header.
test_restart_prepare_makes_the_restart_folder() {
    _r_setup
    _r_stop "${A}" 1 130 230
    local before
    before="$(snapshot "${A}")"
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_content "${T}/out" \
        $'NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-restart1\t../N10nc0ens1.ring-incomplete/restarts/restart.1.230\t2\t-'
    assert_missing "${A}"
    [[ "$(snapshot "${A}-incomplete")" == "${before}" ]] || fail "a file of the stopped run changed"
    [[ "$(cd "${A}-restart1" && find . | sort | tr '\n' ' ')" == ". ./input.lmp ./restarts " ]] ||
        fail "the restart folder holds: $(ls -A "${A}-restart1")"
    # shellcheck disable=SC2016  # LAMMPS text, not shell
    assert_content "${A}-restart1/input.lmp" '# The restart of N10nc0ens1.ring from step 230, written by 2-restart.
variable restart_file string ../N10nc0ens1.ring-incomplete/restarts/restart.1.230
variable nloop equal 2
variable last_loop_steps equal 100
# The sweep row of N10nc0ens1.ring (mockstudy, variant plain), written by 1-simulate.
variable n_mon equal 10
variable mass2 equal 2
variable n_crowd equal 0
variable randseed equal 101
variable i equal 1
variable neigh_style string bin
variable loop_steps index 100
read_restart ${restart_file}'
    assert_exists "${A}-restart1/../N10nc0ens1.ring-incomplete/restarts/restart.1.230" \
        "the restart file's path does not hold from the restart folder"
    [[ -z "$(find "${R}" -name '.*.part.*')" ]] || fail "a partial folder is left"
}

# The restart file is the latest one at the start of a production loop
# that is still to run: a later file inside a loop, an empty file, a file
# of another replicate, and a file at the run's end are not taken.
test_restart_prepare_takes_a_loop_start() {
    _r_setup
    _r_stop "${A}" 1 30 130 200 300
    : >"${A}/restarts/restart.1.330"
    echo other >"${A}/restarts/restart.2.230"
    echo end >"${A}/restarts/restart.1.430"
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_match "${T}/out" $'\t\\.\\./N10nc0ens1.ring-incomplete/restarts/restart\\.1\\.130\t3\t-$'
    assert_match "${A}-restart1/input.lmp" '^variable nloop equal 3$'
}

# A run that did not fail is listed with its status and left alone, and
# so is a failed run without a usable restart file, such as one whose
# minimize job failed.
test_restart_prepare_leaves_the_other_runs() {
    _r_setup
    _r_stop "${A}" 1 200
    _r_out "${D}/N10nc0ens2.ring/minimize-5.out" 1
    _r_out "${B}/slurm-9.out" 0
    printf 'Total wall time: 0:00:01\n' >"${B}/log.lammps"
    local before
    before="$(snapshot "${R}")"
    _r_prepare
    assert_status 0
    assert_content "${T}/out" "$(printf '%s\n' \
        $'NOT_RESTARTABLE\tspN10\tN10nc0ens1.ring\t-\t-\t-\tno restart file at the start of a production loop that is still to run' \
        $'NOT_RESTARTABLE\tspN10\tN10nc0ens2.ring\t-\t-\t-\tno restart file at the start of a production loop that is still to run' \
        $'SKIP\tspN10\tN10nc50ens1.ring\t-\t-\t-\tCOMPLETE: -')"
    [[ "$(snapshot "${R}")" == "${before}" ]] || fail "a run that is not restarted changed"
    assert_exists "${A}"
    assert_missing "${A}-incomplete"
}

# A job with no job line is restarted only once SLURM's accounting says
# that it ended.
test_restart_prepare_reads_the_accounting() {
    _r_setup
    _r_stop "${A}" 1 130
    echo "Lab job begin at: 2026-01-01T00:00:00Z" >"${A}/slurm-6.out"
    stub sacct 'echo "6|RUNNING|0:0|node1|00:10:00||3G"'
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_match "${T}/out" $'^SKIP\tspN10\tN10nc0ens1.ring\t-\t-\t-\tUNFINISHED: '
    assert_exists "${A}"
    stub sacct 'echo "6|TIMEOUT|0:0|node1|1-00:00:00||3G"'
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_match "${T}/out" $'^NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-restart1\t'
}

# The dry run says what it would make, and writes and renames nothing.
test_restart_prepare_dry_run() {
    _r_setup
    _r_stop "${A}" 1 130
    local before
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    _r_prepare --dry-run
    assert_status 0
    assert_match "${T}/out" \
        $'^DRY\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-restart1\t\\.\\./N10nc0ens1.ring-incomplete/restarts/restart\\.1\\.130\t3\t-$'
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "the dry run changed the root"
}

# A restart that failed gets the next folder, from its own latest loop
# start, or from an older part when it wrote no usable restart file.
test_restart_prepare_a_second_restart() {
    _r_setup
    _r_stop "${A}" 1 130
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    _r_stop "${A}-restart1" 1 200 230 330
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_content "${T}/out" \
        $'NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-restart2\t../N10nc0ens1.ring-restart1/restarts/restart.1.330\t1\t-'
    _r_stop "${A}-restart2" 1
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_match "${T}/out" \
        $'^NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-restart3\t\\.\\./N10nc0ens1.ring-restart1/restarts/restart\\.1\\.330\t1\t-$'
    assert_exists "${A}-incomplete/input.lmp"
    assert_missing "${A}"
}

# A stopped run whose input does not give the production timeline, or
# gives another loop length than restart.lmp, is an error for that run,
# and is not renamed; the other runs are still made.
test_restart_prepare_needs_the_timeline() {
    _r_setup
    _r_stop "${A}" 1 130
    _r_stop "${B}" 1 130
    grep -v n_loops "${A}/input.lmp" >"${T}/input" && cat "${T}/input" >"${A}/input.lmp"
    _r_prepare
    assert_status 1
    assert_match "${T}/out" $'^ERROR\tspN10\tN10nc0ens1.ring\t-\t-\t-\tN10nc0ens1.ring/input.lmp gives no whole number for n_loops$'
    assert_match "${T}/out" $'^NEW\tspN10\tN10nc50ens1.ring\tN10nc50ens1.ring-restart1\t'
    assert_exists "${A}"
    assert_missing "${A}-restart1"
    sed 's/loop_steps index 100/loop_steps index 50/' "${V}/restart.lmp" >"${T}/input" &&
        cat "${T}/input" >"${V}/restart.lmp"
    _r_stop "${D}/N10nc0ens2.ring" 2 130
    _r_prepare --run N10nc0ens2.ring
    assert_status 1 "a restart.lmp with another loop length"
    assert_match "${T}/err" 'loop_steps is 100 in N10nc0ens2.ring/input.lmp and 50 in restart.lmp'
    assert_exists "${D}/N10nc0ens2.ring"
}

# Refused before any write: a variant without a restart.lmp, a study.conf
# without EQUILIBRATION_STEPS, a root without simsAll/, and a usage error.
test_restart_prepare_refusals() {
    _r_setup
    _r_stop "${A}" 1 130
    local before good
    before="$(cd "${R}" && find . | sort)"
    good="$(cat "${C}")"
    printf '%s\n' "${good}" | grep -v EQUILIBRATION_STEPS >"${C}"
    _r_prepare
    assert_status 2 "no EQUILIBRATION_STEPS"
    printf '%s\n' "${good}" >"${C}"
    mv "${V}/restart.lmp" "${T}/restart.lmp"
    _r_prepare
    assert_status 2 "no restart.lmp"
    assert_match "${T}/err" 'has no restart.lmp'
    mv "${T}/restart.lmp" "${V}/restart.lmp"
    run_script "${P}/prepare.sh" mockstudy plain --root "${T}"
    assert_status 2 "a root without simsAll/"
    run_script "${P}/prepare.sh" mockstudy plain
    assert_status 2 "no --root"
    _r_prepare --run 'nothing*'
    assert_status 2 "no run matches"
    [[ "$(cd "${R}" && find . | sort)" == "${before}" ]] || fail "a refusal changed the root"
}

# --- 1-simulate on a restarted run --------------------------------------

# check.sh gives a restarted run the status of its newest part, and
# names the part in the reason.
test_restart_check_reads_the_newest_part() {
    _r_setup
    _r_stop "${A}" 1 130
    _r_prepare --run N10nc0ens1.ring
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'NOT_SUBMITTED\tspN10\tN10nc0ens1.ring\t-\tno record of a submission (in N10nc0ens1.ring-restart1)' ]] ||
        fail "a restart folder without a job: ${LINE}"
    _r_out "${A}-restart1/slurm-8.out" 0
    printf 'Total wall time: 0:00:01\n' >"${A}-restart1/log.lammps"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'COMPLETE\tspN10\tN10nc0ens1.ring\t8\t(in N10nc0ens1.ring-restart1)' ]] ||
        fail "a restart that completed: ${LINE}"
    rm -r "${A}-restart1"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'FAILED\tspN10\tN10nc0ens1.ring\t6\texit code 1 (in N10nc0ens1.ring-incomplete)' ]] ||
        fail "a stopped run alone: ${LINE}"
}

# Part folders that are not one stopped run and its restarts, numbered
# from 1, are AMBIGUOUS: a run folder beside them, a restart without the
# stopped run, a gap in the numbers, and a name that is no part.
test_restart_check_refuses_parts_it_cannot_read() {
    _r_setup
    mkdir "${A}-restart1"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\ta run folder beside its part folders' ]] ||
        fail "a run folder beside a part: ${LINE}"
    mv "${A}" "${T}/aside"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\t0 folders N10nc0ens1.ring-incomplete' ]] ||
        fail "a restart without the stopped run: ${LINE}"
    mv "${T}/aside" "${A}-incomplete"
    mv "${A}-restart1" "${A}-restart2"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\tthe restart folders are not numbered 1 to 2' ]] ||
        fail "a gap in the numbers: ${LINE}"
    mv "${A}-restart2" "${A}-res"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\tnot the name of a part, or a part found twice: N10nc0ens1.ring-res' ]] ||
        fail "a name that is no part: ${LINE}"
}

# generate.sh makes no new run folder for a restarted run, and
# 1-simulate's submit.sh skips it.
test_restart_simulate_leaves_a_restarted_run() {
    _r_setup
    _r_stop "${A}" 1 130
    _r_prepare --run N10nc0ens1.ring
    local before
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    run_script "${S}/generate.sh" mockstudy plain --root "${R}"
    assert_status 0
    assert_match "${T}/out" $'^RESTARTED\tspN10\tN10nc0ens1.ring$'
    stub sbatch 'echo 4242'
    run_script "${S}/submit.sh" mockstudy plain --root "${R}" --run N10nc0ens1.ring
    assert_status 0
    assert_content "${T}/out" $'SKIP\tN10nc0ens1.ring\t-\t-\t-\t-\t-'
    assert_not_called sbatch
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "1-simulate changed a restarted run"
}

# --- assemble.sh --------------------------------------------------------

# The name of the whole of the run that the tests restart.
H=N10nc0ens1

# _r_dump FILE TAG TIMESTEP...: a LAMMPS dump of two atoms, one frame per
# timestep. Atom 1's x is TAG, so the dumps of two parts can be told apart.
_r_dump() {
    local file="$1" tag="$2" t
    shift 2
    for t in "$@"; do
        printf 'ITEM: TIMESTEP\n%s\nITEM: NUMBER OF ATOMS\n2\n' "${t}"
        printf 'ITEM: BOX BOUNDS pp pp pp\n0 10\n0 10\n0 10\n'
        printf 'ITEM: ATOMS id type x y z\n1 1 %s 0 0\n2 1 %s.5 1 1\n' "${tag}" "${t}"
    done >"${file}"
}

# _r_seg FILE TAG TIMESTEP...: the same dump, gzipped, as a segment is.
_r_seg() {
    _r_dump "${1%.gz}" "${@:2}"
    gzip -n "${1%.gz}"
}

# _r_done DIR JOB: make the folder DIR that of a job that ran to its end.
_r_done() {
    _r_out "$1/slurm-$2.out" 0
    printf 'log of %s\nTotal wall time: 0:00:01\n' "${1##*/}" >"$1/log.lammps"
}

# _r_stopped: the fixture's first run, stopped inside its second loop: its
# first segment, a part of its second, its chain dump up to step 180, its
# log, and a restart file at step 130, the start of loop 2.
_r_stopped() {
    _r_setup
    _r_seg "${A}/${H}.j1.ring.all.lammpstrj.gz" 1 30 80 130
    _r_seg "${A}/${H}.j2.ring.all.lammpstrj.gz" 1 130 180
    _r_dump "${A}/${H}.ring.bug.lammpstrj" 1 30 80 130 180
    echo "log of the stopped run" >"${A}/log.lammps"
    _r_stop "${A}" 1 130
}

# _r_restarted: that run, restarted once from step 130, with a restart
# that ran loops 2 to 4 to the end, as its segments 1 to 3.
_r_restarted() {
    _r_stopped
    _r_prepare --run "${H}.ring"
    assert_status 0 "the fixture's restart folder"
    local r="${A}-restart1"
    _r_seg "${r}/${H}.j1.ring.all.restart.lammpstrj.gz" 2 130 180 230
    _r_seg "${r}/${H}.j2.ring.all.restart.lammpstrj.gz" 2 230 280 330
    _r_seg "${r}/${H}.j3.ring.all.restart.lammpstrj.gz" 2 330 380 430
    _r_dump "${r}/${H}.ring.bug.restart.lammpstrj" 2 130 180 230 280 330 380 430
    echo "the end-of-run data" >"${r}/${H}.ring.all.data"
    _r_done "${r}" 8
}

_r_assemble() {
    run_script "${P}/assemble.sh" mockstudy plain --root "${R}" "$@"
}

# _r_tree: every path under the root, and every file's checksum.
_r_tree() {
    (cd "${R}" && find . | sort)
    snapshot "${R}"
}

# The run folder of a restarted run holds hard links to the stopped run's
# whole segments and to the restart's, renumbered onto the whole's j; the
# chain dump merged at the restart's first timestep; the data file; each
# part's log under the part's name; and the record. The parts are kept.
test_restart_assemble_makes_the_run_folder() {
    _r_restarted
    local before i="${A}-incomplete" r="${A}-restart1"
    before="$(cd "${D}" && find "${i##*/}" "${r##*/}" | sort)$(snapshot "${i}")$(snapshot "${r}")"
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^NEW\tspN10\t'"${H}"$'.ring\t8\t2\t-$'
    assert_match "${T}/out" '^Program finished with exit code 0 at: '
    [[ "$(cd "${A}" && find . | sort | tr '\n' ' ')" == ". ./${H}.j1.ring.all.lammpstrj.gz ./${H}.j2.ring.all.lammpstrj.gz ./${H}.j3.ring.all.lammpstrj.gz ./${H}.j4.ring.all.lammpstrj.gz ./${H}.ring.all.data ./${H}.ring.bug.lammpstrj ./${H}.ring.incomplete.log ./${H}.ring.restart1.log ./assembled.tsv " ]] ||
        fail "the run folder holds: $(ls -A "${A}")"
    [[ "${A}/${H}.j1.ring.all.lammpstrj.gz" -ef "${i}/${H}.j1.ring.all.lammpstrj.gz" ]] ||
        fail "segment 1 is not the stopped run's first"
    [[ "${A}/${H}.j2.ring.all.lammpstrj.gz" -ef "${r}/${H}.j1.ring.all.restart.lammpstrj.gz" ]] ||
        fail "segment 2 is not the restart's first: the interrupted loop is not dropped"
    [[ "${A}/${H}.j4.ring.all.lammpstrj.gz" -ef "${r}/${H}.j3.ring.all.restart.lammpstrj.gz" ]] ||
        fail "segment 4 is not the restart's third"
    [[ "${A}/${H}.ring.all.data" -ef "${r}/${H}.ring.all.data" ]] || fail "the data file"
    [[ "${A}/${H}.ring.incomplete.log" -ef "${i}/log.lammps" ]] || fail "the stopped run's log"
    [[ "${A}/${H}.ring.restart1.log" -ef "${r}/log.lammps" ]] || fail "the restart's log"
    # The chain: the stopped run's frames up to step 130, the restart's after.
    _r_dump "${T}/head" 1 30 80 130
    _r_dump "${T}/tail" 2 180 230 280 330 380 430
    cat "${T}/head" "${T}/tail" | cmp -s - "${A}/${H}.ring.bug.lammpstrj" ||
        fail "the chain dump is not the two parts merged at step 130"
    assert_content "${A}/assembled.tsv" "$(printf '%s\t%s\t%s\t%s\n' \
        file how part source \
        "${H}.j1.ring.all.lammpstrj.gz" link "${H}.ring-incomplete" "${H}.j1.ring.all.lammpstrj.gz" \
        "${H}.j2.ring.all.lammpstrj.gz" link "${H}.ring-restart1" "${H}.j1.ring.all.restart.lammpstrj.gz" \
        "${H}.j3.ring.all.lammpstrj.gz" link "${H}.ring-restart1" "${H}.j2.ring.all.restart.lammpstrj.gz" \
        "${H}.j4.ring.all.lammpstrj.gz" link "${H}.ring-restart1" "${H}.j3.ring.all.restart.lammpstrj.gz" \
        "${H}.ring.bug.lammpstrj" merge "${H}.ring-incomplete" "${H}.ring.bug.lammpstrj" \
        "${H}.ring.bug.lammpstrj" merge "${H}.ring-restart1" "${H}.ring.bug.restart.lammpstrj" \
        "${H}.ring.all.data" link "${H}.ring-restart1" "${H}.ring.all.data" \
        "${H}.ring.incomplete.log" link "${H}.ring-incomplete" log.lammps \
        "${H}.ring.restart1.log" link "${H}.ring-restart1" log.lammps)"
    [[ "$(cd "${D}" && find "${i##*/}" "${r##*/}" | sort)$(snapshot "${i}")$(snapshot "${r}")" == "${before}" ]] ||
        fail "a part folder changed"
    [[ -z "$(find "${R}" -name '.*.part.*' -o -name '.merge.*')" ]] || fail "a temporary file is left"
}

# With two restarts, each loop is taken from the newest part that starts
# at or before it, and the chain dump is merged over the three parts.
test_restart_assemble_takes_each_loop_from_the_newest_part() {
    _r_stopped
    _r_prepare --run "${H}.ring"
    local r1="${A}-restart1" r2="${A}-restart2"
    _r_seg "${r1}/${H}.j1.ring.all.restart.lammpstrj.gz" 2 130 180 230
    _r_seg "${r1}/${H}.j2.ring.all.restart.lammpstrj.gz" 2 230 280
    _r_dump "${r1}/${H}.ring.bug.restart.lammpstrj" 2 130 180 230 280
    _r_stop "${r1}" 1 230
    _r_prepare --run "${H}.ring"
    assert_status 0 "the second restart folder"
    _r_seg "${r2}/${H}.j1.ring.all.restart.lammpstrj.gz" 3 230 280 330
    _r_seg "${r2}/${H}.j2.ring.all.restart.lammpstrj.gz" 3 330 380 430
    _r_dump "${r2}/${H}.ring.bug.restart.lammpstrj" 3 230 280 330 380 430
    _r_done "${r2}" 9
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^NEW\tspN10\t'"${H}"$'.ring\t7\t3\t-$'
    [[ "${A}/${H}.j1.ring.all.lammpstrj.gz" -ef "${A}-incomplete/${H}.j1.ring.all.lammpstrj.gz" ]] ||
        fail "loop 1 is not the stopped run's"
    [[ "${A}/${H}.j2.ring.all.lammpstrj.gz" -ef "${r1}/${H}.j1.ring.all.restart.lammpstrj.gz" ]] ||
        fail "loop 2 is not the first restart's"
    [[ "${A}/${H}.j3.ring.all.lammpstrj.gz" -ef "${r2}/${H}.j1.ring.all.restart.lammpstrj.gz" ]] ||
        fail "loop 3 is not the second restart's: the first restart's part of it is not dropped"
    [[ "${A}/${H}.j4.ring.all.lammpstrj.gz" -ef "${r2}/${H}.j2.ring.all.restart.lammpstrj.gz" ]] ||
        fail "loop 4 is not the second restart's"
    _r_dump "${T}/froma" 1 30 80 130
    _r_dump "${T}/fromb" 2 180 230
    _r_dump "${T}/fromc" 3 280 330 380 430
    cat "${T}/froma" "${T}/fromb" "${T}/fromc" | cmp -s - "${A}/${H}.ring.bug.lammpstrj" ||
        fail "the chain dump is not the three parts merged at steps 130 and 230"
    [[ -z "$(find "${R}" -name '.merge.*')" ]] || fail "a temporary merge is left"
}

# A restart that gives no loop, because the next one starts from an
# older part, gives no file but its log: none of its dumps is read.
test_restart_assemble_leaves_a_part_that_gives_no_loop() {
    _r_stopped
    _r_prepare --run "${H}.ring"
    local r1="${A}-restart1" r2="${A}-restart2"
    _r_seg "${r1}/${H}.j1.ring.all.restart.lammpstrj.gz" 2 130
    _r_stop "${r1}" 1
    _r_prepare --run "${H}.ring"
    assert_match "${T}/out" 'restart2.*\.\./'"${H}"'\.ring-incomplete/restarts/restart\.1\.130'
    _r_seg "${r2}/${H}.j1.ring.all.restart.lammpstrj.gz" 3 130 180 230
    _r_seg "${r2}/${H}.j2.ring.all.restart.lammpstrj.gz" 3 230 280 330
    _r_seg "${r2}/${H}.j3.ring.all.restart.lammpstrj.gz" 3 330 380 430
    _r_dump "${r2}/${H}.ring.bug.restart.lammpstrj" 3 130 180 230 280 330 380 430
    _r_done "${r2}" 9
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^NEW\tspN10\t'"${H}"$'.ring\t7\t3\t-$'
    [[ "${A}/${H}.j2.ring.all.lammpstrj.gz" -ef "${r2}/${H}.j1.ring.all.restart.lammpstrj.gz" ]] ||
        fail "loop 2 is not the second restart's"
    assert_no_match "${A}/assembled.tsv" 'restart1'
    _r_dump "${T}/froma" 1 30 80 130
    _r_dump "${T}/fromc" 3 180 230 280 330 380 430
    cat "${T}/froma" "${T}/fromc" | cmp -s - "${A}/${H}.ring.bug.lammpstrj" ||
        fail "the chain dump is not the stopped run and the second restart"
}

# A segment's number is padded to the width of the whole's number of
# loops, whatever the width of the restart's own numbers: with 12 loops,
# a restart's segments 1 and 2 are the whole's j11 and j12.
test_restart_assemble_pads_to_the_whole() {
    _r_setup
    sed 's/n_loops index 4/n_loops index 12/' "${A}/input.lmp" >"${T}/input.lmp"
    grep -q 'n_loops index 12' "${T}/input.lmp" || fail "the fixture's input holds no n_loops"
    mv "${T}/input.lmp" "${A}/input.lmp"
    local j
    for j in 01 02 03 04 05 06 07 08 09 10 11; do
        _r_seg "${A}/${H}.j${j}.ring.all.lammpstrj.gz" 1 "$((30 + (10#${j} - 1) * 100))"
    done
    _r_stop "${A}" 1 1030
    _r_prepare --run "${H}.ring"
    assert_match "${T}/out" $'^NEW\t.*\t2\t-$'
    local r="${A}-restart1"
    _r_seg "${r}/${H}.j1.ring.all.restart.lammpstrj.gz" 2 1030 1130
    _r_seg "${r}/${H}.j2.ring.all.restart.lammpstrj.gz" 2 1130 1230
    _r_done "${r}" 8
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^NEW\tspN10\t'"${H}"$'.ring\t13\t2\t-$'
    [[ "${A}/${H}.j10.ring.all.lammpstrj.gz" -ef "${A}-incomplete/${H}.j10.ring.all.lammpstrj.gz" ]] ||
        fail "j10 is not the stopped run's"
    [[ "${A}/${H}.j11.ring.all.lammpstrj.gz" -ef "${r}/${H}.j1.ring.all.restart.lammpstrj.gz" ]] ||
        fail "j11 is not the restart's first segment"
    [[ "${A}/${H}.j12.ring.all.lammpstrj.gz" -ef "${r}/${H}.j2.ring.all.restart.lammpstrj.gz" ]] ||
        fail "j12 is not the restart's second segment"
    assert_exists "${A}/${H}.j01.ring.all.lammpstrj.gz"
}

# Only a restarted run whose newest part ran to its end is assembled: a
# run that was never restarted, one that was never submitted, and one
# whose restart has not run are listed with the reason, and nothing is
# written.
test_restart_assemble_leaves_the_other_runs() {
    _r_stopped
    _r_prepare --run "${H}.ring"
    _r_done "${B}" 7
    local before
    before="$(_r_tree)"
    _r_assemble
    assert_status 0
    assert_match "${T}/out" $'^SKIP\tspN10\t'"${H}"$'.ring\t-\t-\tNOT_SUBMITTED: no record of a submission \\(in '"${H}"$'.ring-restart1\\)$'
    assert_match "${T}/out" $'^SKIP\tspN10\tN10nc50ens1.ring\t-\t-\tnot restarted$'
    assert_match "${T}/out" $'^SKIP\tspN10\tN10nc0ens2.ring\t-\t-\tNOT_SUBMITTED: no record of a submission$'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a skipped run changed the root"
}

# The dry run says what it would make, and writes nothing.
test_restart_assemble_dry_run() {
    _r_restarted
    local before
    before="$(_r_tree)"
    _r_assemble --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tspN10\t'"${H}"$'.ring\t8\t2\t-$'
    assert_match "${T}/err" 'dry run: nothing was written'
    [[ "$(_r_tree)" == "${before}" ]] || fail "the dry run changed the root"
}

# A run whose parts do not give every loop, whose restart's chain dump
# does not start at a timestep of the stopped one, or whose chain dump is
# compressed is an error, with no run folder and no temporary file left.
test_restart_assemble_errors_leave_no_run_folder() {
    _r_restarted
    local r="${A}-restart1" before
    mv "${r}/${H}.j2.ring.all.restart.lammpstrj.gz" "${T}/aside.gz"
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 1 "a missing segment"
    assert_match "${T}/out" $'^ERROR\tspN10\t'"${H}"$'.ring\t-\t2\tsegment 3 of '"${H}"$'\\.j\\*\\.ring\\.all\\.lammpstrj\\.gz is not in '"${H}"$'\\.ring-restart1, as its segment 2$'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a missing segment changed the root"
    mv "${T}/aside.gz" "${r}/${H}.j2.ring.all.restart.lammpstrj.gz"

    _r_dump "${r}/${H}.ring.bug.restart.lammpstrj" 2 135 185
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 1 "a restart that starts at no timestep of the stopped dump"
    assert_match "${T}/out" $'^ERROR\tspN10\t'"${H}"$'.ring\t-\t2\tthe merge of '
    [[ "$(_r_tree)" == "${before}" ]] || fail "a failed merge changed the root"

    _r_dump "${r}/${H}.ring.bug.restart.lammpstrj" 2 130 180
    gzip -n "${A}-incomplete/${H}.ring.bug.lammpstrj"
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 1 "a compressed chain dump"
    assert_match "${T}/out" $'^ERROR\t.*\\.ring\\.bug\\.lammpstrj\\.gz is compressed'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a compressed dump changed the root"
}

# A run folder that is this assembly is kept as it is; one whose record
# differs is an error, and is left as it is.
test_restart_assemble_never_overwrites() {
    _r_restarted
    _r_assemble --run "${H}.ring"
    assert_status 0
    local before
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^KEPT\tspN10\t'"${H}"$'.ring\t8\t2\t-$'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a kept run folder changed"
    printf 'extra\tlink\t%s.ring-restart1\textra\n' "${H}" >>"${A}/assembled.tsv"
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 1
    assert_match "${T}/out" $'^ERROR\tspN10\t'"${H}"$'.ring\t-\t2\t'"${H}"$'.ring exists and is not this assembly'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a run folder that differs changed"
}

# Refused before any write: a root without simsAll/, a pattern that
# matches no run, and a usage error.
test_restart_assemble_refusals() {
    _r_restarted
    local before
    before="$(_r_tree)"
    run_script "${P}/assemble.sh" mockstudy plain --root "${T}/nowhere"
    assert_status 2 "a root without simsAll/"
    _r_assemble --run 'Z*'
    assert_status 2 "no run matches"
    _r_assemble --bogus
    assert_status 2 "an unknown option"
    run_script "${P}/assemble.sh" mockstudy
    assert_status 2 "no variant"
    [[ "$(_r_tree)" == "${before}" ]] || fail "a refusal changed the root"
}

# check.sh says an assembled run is COMPLETE, from the record in its run
# folder, with the parts beside it and without them; a record it cannot
# read is AMBIGUOUS, never complete.
test_restart_check_reads_an_assembled_run() {
    _r_restarted
    _r_assemble --run "${H}.ring"
    assert_status 0
    _r_check "${H}.ring"
    [[ "${LINE}" == $'COMPLETE\tspN10\t'"${H}"$'.ring\t-\tassembled from 2 parts' ]] ||
        fail "an assembled run beside its parts: ${LINE}"
    mkdir "${T}/aside"
    mv "${A}-incomplete" "${A}-restart1" "${T}/aside/"
    _r_check "${H}.ring"
    [[ "${LINE}" == $'COMPLETE\tspN10\t'"${H}"$'.ring\t-\tassembled from 2 parts' ]] ||
        fail "an assembled run without its parts: ${LINE}"
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^SKIP\tspN10\t'"${H}"$'.ring\t-\t-\tassembled, with no part folder left$'
    echo "not a record" >"${A}/assembled.tsv"
    _r_check "${H}.ring"
    [[ "${LINE}" == $'AMBIGUOUS\tspN10\t'"${H}"$'.ring\t-\tassembled.tsv is not an assembly record' ]] ||
        fail "a record that cannot be read: ${LINE}"
}

# No stage makes a job or a folder for an assembled run: generate.sh
# lists it as RESTARTED, both submit scripts skip it, and prepare.sh
# leaves it.
test_restart_stages_leave_an_assembled_run() {
    _r_restarted
    _r_assemble --run "${H}.ring"
    assert_status 0
    local before
    before="$(_r_tree)"
    run_script "${S}/generate.sh" mockstudy plain --root "${R}" --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^RESTARTED\tspN10\t'"${H}"$'.ring$'
    stub sbatch 'echo 4242'
    run_script "${S}/submit.sh" mockstudy plain --root "${R}" --run "${H}.ring"
    assert_status 0
    assert_content "${T}/out" $'SKIP\t'"${H}"$'.ring\t-\t-\t-\t-\t-'
    _r_submit --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^SKIP\t'"${H}"$'.ring\t'"${H}"$'.ring-restart1\t'
    assert_not_called sbatch
    _r_prepare --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" $'^SKIP\tspN10\t'"${H}"$'.ring\t-\t-\t-\tCOMPLETE: assembled from 2 parts$'
    [[ "$(_r_tree)" == "${before}" ]] || fail "a stage changed an assembled run"
}

# 3-extract takes an assembled run as it takes any run folder, and skips
# its parts: the segments decompressed under the whole's numbers with no
# gap or overlap for its checks to report, the merged chain dump, the
# data file, and each part's log under the part's name, with no <run>.log.
test_restart_extract_takes_an_assembled_run() {
    _r_restarted
    _r_assemble --run "${H}.ring"
    assert_status 0
    local x="${LAB_TEST_ROOT}/pipeline/3-extract/extract.sh"
    run_script "${x}" mockstudy plain --root "${R}" --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tspN10\tsimsAll/spN10-simsAll/'"${H}"$'.ring\t'
    assert_match "${T}/out" $'^SKIP\tspN10\tsimsAll/spN10-simsAll/'"${H}"$'.ring-incomplete$'
    assert_match "${T}/out" $'^SKIP\tspN10\tsimsAll/spN10-simsAll/'"${H}"$'.ring-restart1$'
    run_script "${x}" --one "${R}" spN10 "${A}"
    assert_status 0
    assert_content "${T}/out" $'OK\t8\t0\t-\tspN10\tsimsAll/spN10-simsAll/'"${H}"'.ring'
    local d="${R}/trjs/spN10-trjs/${H}.ring" l="${R}/logs/spN10-logs"
    gzip -dc "${A}-restart1/${H}.j3.ring.all.restart.lammpstrj.gz" |
        cmp -s - "${d}/${H}.j4.ring.all.lammpstrj" || fail "trjs' j4 is not the restart's third segment"
    cmp -s "${A}/${H}.ring.bug.lammpstrj" "${d}/${H}.ring.bug.lammpstrj" || fail "the chain dump in trjs"
    assert_content "${d}/${H}.ring.all.data" "the end-of-run data"
    assert_content "${l}/${H}.ring.incomplete.log" "log of the stopped run"
    assert_match "${l}/${H}.ring.restart1.log" '^Total wall time'
    assert_missing "${l}/${H}.ring.log"
}

# submit.sh --assemble submits assemble.sh once, for the same study,
# variant, root, and runs, and prints the job's id; in a dry run it
# submits nothing.
test_restart_submit_assemble() {
    _r_restarted
    stub sbatch 'echo 777'
    _r_submit --assemble --run "${H}.ring"
    assert_status 0
    assert_content "${T}/out" "777"
    [[ "$(stub_calls sbatch | wc -l)" -eq 1 ]] || fail "sbatch ran $(stub_calls sbatch | wc -l) times"
    stub_calls sbatch >"${T}/calls"
    assert_match "${T}/calls" "sbatch --parsable ${P}/assemble\\.sh mockstudy plain --root ${R} --run ${H}\\.ring\$"
    assert_missing "${A}"
    : >"${STUB_LOG}"
    LAB_DRY_RUN=1 _r_submit --assemble
    assert_status 0
    assert_match "${T}/err" 'dry run: sbatch .*assemble\.sh mockstudy plain --root '
    assert_not_called sbatch
}

# --- submit.sh ----------------------------------------------------------

# A restart folder is one production job in it, with the cores and memory
# of the run's size class and the estimated time, and gets a record of
# the job. The time: 200 steps left at a mean of 0.02 steps per second
# (0.01 and 0.03; the first line is not counted) are 10000 s, times 1.30,
# 13000 s, or 217 minutes; with a margin of 2, 20000 s, or 334 minutes.
test_restart_submit_job_and_estimate() {
    _r_setup
    _r_stop "${B}" 1 230
    _r_log "${B}" 5 0.01 0.03
    _r_prepare --run 'N10nc50*'
    assert_status 0
    stub sbatch 'echo 4242'
    LAB_DRY_RUN=1 _r_submit --margin 2
    assert_status 0
    assert_content "${T}/out" $'DRY\tN10nc50ens1.ring\tN10nc50ens1.ring-restart1\t<job id>\t4\t2G\t0-05:34\testimate'
    assert_not_called sbatch
    assert_missing "${B}-restart1/jobs.tsv"
    _r_submit
    assert_status 0
    [[ "$(stub_calls sbatch | cut -f2)" == "sbatch --parsable --chdir=${B}-restart1 --job-name=N10nc50ens1.ring-restart1 --output=${B}-restart1/slurm-%j.out --nodes=1 --ntasks=4 --mem-per-cpu=2G --time=0-03:37 ${S}/production.sh mockstudy plain" ]] ||
        fail "the sbatch call: $(stub_calls sbatch)"
    assert_content "${T}/out" $'SUBMITTED\tN10nc50ens1.ring\tN10nc50ens1.ring-restart1\t4242\t4\t2G\t0-03:37\testimate'
    assert_match "${B}-restart1/jobs.tsv" $'^production\t4242\t'
    : >"${STUB_LOG}"
    _r_submit
    assert_status 0
    assert_content "${T}/out" $'SKIP\tN10nc50ens1.ring\tN10nc50ens1.ring-restart1\t-\t-\t-\t-\t-'
    assert_not_called sbatch
}

# The time is the size class's when the estimate is not below it, and
# when the stopped job's log has fewer than two Performance lines, or
# none; a size class's time is read in each of SLURM's forms.
test_restart_submit_time_is_capped() {
    _r_setup
    _r_stop "${B}" 1 230
    _r_prepare --run 'N10nc50*'
    local good
    good="$(cat "${C}")"
    _r_time() {
        LAB_DRY_RUN=1 _r_submit
        assert_status 0 "$1"
        [[ "$(cut -f7,8 "${T}/out")" == "$2" ]] || fail "$1: $(cat "${T}/out")"
    }
    _r_time "no log" $'1-00:00\tsize class'
    _r_log "${B}-incomplete" 0.02
    _r_time "one Performance line" $'1-00:00\tsize class'
    _r_log "${B}-incomplete" 5 0.02
    _r_time "217 minutes, below a day" $'0-03:37\testimate'
    printf '%s\n' "${good/2G 1-00:00/2G 2:00:00}" >"${C}"
    _r_time "above two hours" $'2:00:00\tsize class'
    printf '%s\n' "${good/2G 1-00:00/2G 217}" >"${C}"
    _r_time "not below 217 minutes" $'217\tsize class'
    printf '%s\n' "${good/2G 1-00:00/2G 218:30}" >"${C}"
    _r_time "below 218 minutes and 30 seconds" $'0-03:37\testimate'
    printf '%s\n' "${good/2G 1-00:00/2G 0-4}" >"${C}"
    _r_time "below 4 hours" $'0-03:37\testimate'
}

# The speed is read from the stopped job whose restart file the folder
# reads, wherever the number stands on the Performance line.
test_restart_submit_reads_the_stopped_job() {
    _r_setup
    _r_stop "${B}" 1 130
    _r_log "${B}" 5 100
    _r_prepare --run 'N10nc50*'
    _r_stop "${B}-restart1" 1 230
    printf 'Performance: 1.0 tau/day, 5 timesteps/s\nPerformance: 1.0 tau/day, 0.02 timesteps/s\n' \
        >"${B}-restart1/log.lammps"
    _r_prepare --run 'N10nc50*'
    assert_match "${T}/out" $'\tN10nc50ens1.ring-restart2\t'
    LAB_DRY_RUN=1 _r_submit
    assert_status 0
    assert_content "${T}/out" $'DRY\tN10nc50ens1.ring\tN10nc50ens1.ring-restart2\t<job id>\t4\t2G\t0-03:37\testimate'
}

# A restart folder whose job is not submitted, or whose restart file is
# gone, is an error for that run; a run without parts is not listed.
test_restart_submit_errors() {
    _r_setup
    _r_stop "${A}" 1 130
    _r_stop "${B}" 1 130
    _r_prepare
    assert_status 0
    stub sbatch 'exit 1'
    _r_submit
    assert_status 1
    [[ "$(cut -f1,2 "${T}/out" | tr '\n\t' ' :')" == "ERROR:N10nc0ens1.ring ERROR:N10nc50ens1.ring " ]] ||
        fail "the runs listed: $(cat "${T}/out")"
    assert_missing "${A}-restart1/jobs.tsv"
    stub sbatch 'echo 4242'
    : >"${STUB_LOG}"
    rm "${A}-incomplete/restarts/restart.1.130"
    rm -r "${B}-restart1"
    _r_submit
    assert_status 1
    assert_match "${T}/err" 'N10nc0ens1.ring-restart1: no restart file'
    assert_match "${T}/err" 'N10nc50ens1.ring: no restart folder with an input.lmp'
    assert_not_called sbatch
}

# Refused: a margin that is no factor of 1 or more, a root without
# simsAll/, a pattern that matches no run, and a usage error.
test_restart_submit_refusals() {
    _r_setup
    _r_submit --margin 0.5
    assert_status 2 "a margin below 1"
    _r_submit --margin much
    assert_status 2 "a margin that is no number"
    run_script "${P}/submit.sh" mockstudy plain --root "${T}"
    assert_status 2 "a root without simsAll/"
    run_script "${P}/submit.sh" mockstudy plain
    assert_status 2 "no --root"
    _r_submit --run 'nothing*'
    assert_status 2 "no run matches"
    _r_submit
    assert_status 0 "no restarted run"
    assert_empty "${T}/out"
    assert_match "${T}/err" 'has a restart folder'
    assert_not_called sbatch
}

# --- continue.sh --------------------------------------------------------

# _r_finish DIR I JOB: make the folder DIR that of a job JOB of replicate
# I that ran to its end, with the restart file written there.
_r_finish() {
    _r_out "$1/slurm-$3.out" 0
    printf 'Total wall time: 0:00:01\n' >>"$1/log.lammps"
    echo "restart after" >"$1/restart_after.i$2"
}

# _r_continue ARG...: continue.sh on the made-up study, whose variant
# gets a continue.lmp.
_r_continue() {
    [[ -f "${V}/continue.lmp" || -f "${T}/continue.lmp" ]] || cat >"${V}/continue.lmp" <<'LMP'
variable loop_steps index 100
read_restart ${restart_file}
LMP
    run_script "${P}/continue.sh" mockstudy plain --root "${R}" "$@"
}

# A finished run is renamed RUN-incomplete with its files as they were,
# and gets a folder RUN-continue1 whose input.lmp is the variant's
# continue.lmp under the two continuation variables and the run's header.
test_restart_continue_makes_the_continuation_folder() {
    _r_setup
    _r_finish "${A}" 1 7
    local before
    before="$(snapshot "${A}")"
    _r_continue --run N10nc0ens1.ring --loops 3
    assert_status 0
    assert_content "${T}/out" \
        $'NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-continue1\t../N10nc0ens1.ring-incomplete/restart_after.i1\t3\t-'
    assert_missing "${A}"
    [[ "$(snapshot "${A}-incomplete")" == "${before}" ]] || fail "a file of the finished run changed"
    [[ "$(cd "${A}-continue1" && find . | sort | tr '\n' ' ')" == ". ./input.lmp ./restarts " ]] ||
        fail "the continuation folder holds: $(ls -A "${A}-continue1")"
    # shellcheck disable=SC2016  # LAMMPS text, not shell
    assert_content "${A}-continue1/input.lmp" '# The continuation of N10nc0ens1.ring by 3 loops, written by 2-restart.
variable restart_file string ../N10nc0ens1.ring-incomplete/restart_after.i1
variable nloop equal 3
# The sweep row of N10nc0ens1.ring (mockstudy, variant plain), written by 1-simulate.
variable n_mon equal 10
variable mass2 equal 2
variable n_crowd equal 0
variable randseed equal 101
variable i equal 1
variable neigh_style string bin
variable loop_steps index 100
read_restart ${restart_file}'
    assert_exists "${A}-continue1/../N10nc0ens1.ring-incomplete/restart_after.i1" \
        "the restart file's path does not hold from the continuation folder"
    [[ -z "$(find "${R}" -name '.*.part.*')" ]] || fail "a partial folder is left"
}

# Only a named run that is complete is continued: a run that --run does
# not name has no line, a run that is not complete is listed with its
# status, and a complete run without a restart file written at its end,
# or with an empty one, is NOT_CONTINUABLE; none of them changes.
test_restart_continue_leaves_the_other_runs() {
    _r_setup
    _r_finish "${A}" 1 7
    : >"${A}/restart_after.i1"
    _r_stop "${D}/N10nc0ens2.ring" 2 130
    _r_finish "${B}" 1 9
    local before
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    _r_continue --run 'N10nc0*' --loops 2
    assert_status 0
    assert_content "${T}/out" "$(printf '%s\n' \
        $'NOT_CONTINUABLE\tspN10\tN10nc0ens1.ring\t-\t-\t-\tno restart file restart_after.i1 in N10nc0ens1.ring' \
        $'SKIP\tspN10\tN10nc0ens2.ring\t-\t-\t-\tFAILED: exit code 1')"
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "a run that is not continued changed"
    rm "${A}/restart_after.i1"
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    _r_continue --run 'N10nc0ens1*' --loops 2
    assert_status 0
    assert_match "${T}/out" $'^NOT_CONTINUABLE\tspN10\tN10nc0ens1.ring\t'
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "a run that is not continued changed"
}

# The dry run says what it would make, and writes and renames nothing.
test_restart_continue_dry_run() {
    _r_setup
    _r_finish "${A}" 1 7
    local before
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    _r_continue --run N10nc0ens1.ring --loops 5 --dry-run
    assert_status 0
    assert_content "${T}/out" \
        $'DRY\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-continue1\t../N10nc0ens1.ring-incomplete/restart_after.i1\t5\t-'
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "the dry run changed the root"
}

# A continuation that finished gets the next folder, from its own end;
# and a restarted run that finished is continued from its last restart,
# with no rename.
test_restart_continue_reads_the_newest_part() {
    _r_setup
    _r_finish "${A}" 1 7
    _r_continue --run N10nc0ens1.ring --loops 2
    assert_status 0
    _r_finish "${A}-continue1" 1 8
    _r_continue --run N10nc0ens1.ring --loops 4
    assert_status 0
    assert_content "${T}/out" \
        $'NEW\tspN10\tN10nc0ens1.ring\tN10nc0ens1.ring-continue2\t../N10nc0ens1.ring-continue1/restart_after.i1\t4\t-'
    assert_match "${A}-continue2/input.lmp" '^variable nloop equal 4$'
    _r_stop "${B}" 1 130
    _r_prepare --run 'N10nc50*'
    assert_status 0
    _r_finish "${B}-restart1" 1 10
    _r_continue --run 'N10nc50*' --loops 1
    assert_status 0
    assert_content "${T}/out" \
        $'NEW\tspN10\tN10nc50ens1.ring\tN10nc50ens1.ring-continue1\t../N10nc50ens1.ring-restart1/restart_after.i1\t1\t-'
    assert_exists "${B}-incomplete/input.lmp"
    assert_missing "${B}"
}

# A finished run whose input gives another loop length than continue.lmp,
# or none, is an error for that run, and is not renamed.
test_restart_continue_needs_the_loop_length() {
    _r_setup
    _r_finish "${A}" 1 7
    _r_finish "${B}" 1 9
    grep -v loop_steps "${A}/input.lmp" >"${T}/input" && cat "${T}/input" >"${A}/input.lmp"
    _r_continue --run '*ens1.ring' --loops 2
    assert_status 1
    assert_match "${T}/out" $'^ERROR\tspN10\tN10nc0ens1.ring\t-\t-\t-\tN10nc0ens1.ring/input.lmp gives no whole number for loop_steps$'
    assert_match "${T}/out" $'^NEW\tspN10\tN10nc50ens1.ring\tN10nc50ens1.ring-continue1\t'
    assert_exists "${A}"
    assert_missing "${A}-continue1"
    sed 's/loop_steps index 100/loop_steps index 50/' "${V}/continue.lmp" >"${T}/input" &&
        cat "${T}/input" >"${V}/continue.lmp"
    _r_finish "${D}/N10nc0ens2.ring" 2 11
    _r_continue --run N10nc0ens2.ring --loops 2
    assert_status 1 "a continue.lmp with another loop length"
    assert_match "${T}/err" 'loop_steps is 100 in N10nc0ens2.ring/input.lmp and 50 in continue.lmp'
    assert_exists "${D}/N10nc0ens2.ring"
}

# Refused before any write: no --run, a --loops that is no whole number
# of 1 or more, a variant without a continue.lmp, a root without
# simsAll/, and a pattern that matches no run.
test_restart_continue_refusals() {
    _r_setup
    _r_finish "${A}" 1 7
    local before
    before="$(cd "${R}" && find . | sort)"
    _r_continue --loops 2
    assert_status 2 "no --run"
    assert_match "${T}/err" 'name the runs to continue'
    _r_continue --run N10nc0ens1.ring
    assert_status 2 "no --loops"
    _r_continue --run N10nc0ens1.ring --loops 0
    assert_status 2 "no loop"
    _r_continue --run N10nc0ens1.ring --loops 2.5
    assert_status 2 "a part of a loop"
    run_script "${P}/continue.sh" mockstudy plain --root "${T}" --run N10nc0ens1.ring --loops 2
    assert_status 2 "a root without simsAll/"
    _r_continue --run 'nothing*' --loops 2
    assert_status 2 "no run matches"
    mv "${V}/continue.lmp" "${T}/continue.lmp"
    _r_continue --run N10nc0ens1.ring --loops 2
    assert_status 2 "no continue.lmp"
    assert_match "${T}/err" 'has no continue.lmp'
    [[ "$(cd "${R}" && find . | sort)" == "${before}" ]] || fail "a refusal changed the root"
}

# --- A continued run in the other scripts -------------------------------

# check.sh gives a continued run the status of its newest continuation,
# and names it in the reason; continuation folders that are not numbered
# from 1 are AMBIGUOUS.
test_restart_check_reads_a_continuation() {
    _r_setup
    _r_finish "${A}" 1 7
    _r_continue --run N10nc0ens1.ring --loops 2
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'NOT_SUBMITTED\tspN10\tN10nc0ens1.ring\t-\tno record of a submission (in N10nc0ens1.ring-continue1)' ]] ||
        fail "a continuation folder without a job: ${LINE}"
    _r_finish "${A}-continue1" 1 8
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'COMPLETE\tspN10\tN10nc0ens1.ring\t8\t(in N10nc0ens1.ring-continue1)' ]] ||
        fail "a continuation that completed: ${LINE}"
    mv "${A}-continue1" "${A}-continue2"
    _r_check N10nc0ens1.ring
    [[ "${LINE}" == $'AMBIGUOUS\t-\tN10nc0ens1.ring\t-\tthe continuation folders are not numbered 1 to 2' ]] ||
        fail "a gap in the numbers: ${LINE}"
}

# prepare.sh makes no restart folder for a continuation that stopped.
test_restart_prepare_leaves_a_stopped_continuation() {
    _r_setup
    _r_stop "${A}" 1 130 230
    _r_finish "${A}" 1 6
    _r_continue --run N10nc0ens1.ring --loops 2
    assert_status 0
    _r_stop "${A}-continue1" 1 530
    local before
    before="$(cd "${R}" && find . | sort)$(snapshot "${R}")"
    _r_prepare --run N10nc0ens1.ring
    assert_status 0
    assert_content "${T}/out" \
        $'NOT_RESTARTABLE\tspN10\tN10nc0ens1.ring\t-\t-\t-\tits newest part is a continuation, which this stage does not restart'
    [[ "$(cd "${R}" && find . | sort)$(snapshot "${R}")" == "${before}" ]] ||
        fail "prepare.sh changed a continued run"
}

# A continuation folder is one production job in it, with the cores and
# memory of the run's size class, and gets a record of the job. The time:
# 3 loops of 100 steps at a mean of 0.02 steps per second (0.01 and 0.03;
# the first line is not counted) are 15000 s, times 1.30, 19500 s, or
# 325 minutes; the speed is that of the job that finished.
test_restart_submit_a_continuation() {
    _r_setup
    _r_log "${B}" 5 0.01 0.03
    _r_finish "${B}" 1 9
    _r_continue --run 'N10nc50*' --loops 3
    assert_status 0
    stub sbatch 'echo 4242'
    LAB_DRY_RUN=1 _r_submit
    assert_status 0
    assert_content "${T}/out" $'DRY\tN10nc50ens1.ring\tN10nc50ens1.ring-continue1\t<job id>\t4\t2G\t0-05:25\testimate'
    assert_not_called sbatch
    _r_submit
    assert_status 0
    [[ "$(stub_calls sbatch | cut -f2)" == "sbatch --parsable --chdir=${B}-continue1 --job-name=N10nc50ens1.ring-continue1 --output=${B}-continue1/slurm-%j.out --nodes=1 --ntasks=4 --mem-per-cpu=2G --time=0-05:25 ${S}/production.sh mockstudy plain" ]] ||
        fail "the sbatch call: $(stub_calls sbatch)"
    assert_match "${B}-continue1/jobs.tsv" $'^production\t4242\t'
    : >"${STUB_LOG}"
    _r_submit
    assert_status 0
    assert_content "${T}/out" $'SKIP\tN10nc50ens1.ring\tN10nc50ens1.ring-continue1\t-\t-\t-\t-\t-'
    assert_not_called sbatch
    rm "${B}-continue1/jobs.tsv" "${B}-incomplete/restart_after.i1"
    _r_submit
    assert_status 1
    assert_match "${T}/err" 'N10nc50ens1.ring-continue1: no restart file'
    assert_not_called sbatch
}

# --- Assembly and continuation ------------------------------------------

# assemble.sh puts no continued run together, and continue.sh continues
# no run that assemble.sh put together; neither changes the root.
test_restart_assemble_and_continue_leave_each_other() {
    _r_restarted
    _r_finish "${A}-restart1" 1 8
    _r_continue --run "${H}.ring" --loops 1
    assert_status 0
    _r_finish "${A}-continue1" 1 9
    local before
    before="$(_r_tree)"
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_match "${T}/out" \
        $'^SKIP\tspN10\t'"${H}"$'\\.ring\t-\t-\tcontinued: a continuation is not put together$'
    [[ "$(_r_tree)" == "${before}" ]] || fail "assemble.sh changed a continued run"
    rm -r "${A}-continue1"
    _r_assemble --run "${H}.ring"
    assert_status 0
    assert_exists "${A}/assembled.tsv"
    before="$(_r_tree)"
    _r_continue --run "${H}.ring" --loops 1
    assert_status 0
    assert_content "${T}/out" \
        $'NOT_CONTINUABLE\tspN10\t'"${H}"$'.ring\t-\t-\t-\tassembled from its parts by assemble.sh, which this script does not continue'
    [[ "$(_r_tree)" == "${before}" ]] || fail "continue.sh changed an assembled run"
}
