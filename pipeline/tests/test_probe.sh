# shellcheck shell=bash
# Tests of pipeline/4-probe: probe.sh and submit.sh, on made-up trjs/
# trees that each test builds. GNU parallel is replaced by a stub that
# runs the tasks one after another, and Python by a stub that prints a
# topology for the spec and logs each call of the driver.

# --- Fixtures -----------------------------------------------------------

# _p_setup [CONF-LINE...]: a made-up study, whose study.conf gets the
# lines given; site settings; a study root with one space; and the stubs.
# Sets P (the stage), R (the root), and S (the space's trjs folder).
_p_setup() {
    make_study "${T}/projects" mockstudy plain
    (($# == 0)) || printf '%s\n' "$@" >>"${T}/projects/mockstudy/lammps/plain/study.conf"
    export LAB_PROJECTS_DIR="${T}/projects"
    export LAB_CLUSTER_CONF="${T}/site.conf"
    echo 'LAB_PYTHON_ENV=""' >"${LAB_CLUSTER_CONF}"
    P="${LAB_TEST_ROOT}/pipeline/4-probe"
    R="${T}/data/Mock"
    S="${R}/trjs/sp1-trjs"
    mkdir -p "${S}"
    _p_serial_parallel
    _p_python
    export LAB_PROBE_PYTHON="${T}/bin/fakepython"
}

# _p_serial_parallel: a parallel that logs its call, then runs the
# command once per line of stdin, {1} to {5} replaced by the line's
# tab-separated fields, and exits with the number of failed tasks.
_p_serial_parallel() {
    cat >"${T}/bin/parallel" <<'STUB'
#!/usr/bin/env bash
{ printf '%s\t%s' "${PWD}" parallel; printf ' %q' "$@"; printf '\n'; } >>"${STUB_LOG}"
cmd=()
while (($#)); do
    case "$1" in
        --will-cite | --line-buffer | --resume-failed | -q) shift ;;
        --jobs | --joblog | --colsep) shift 2 ;;
        *)
            cmd=("$@")
            break
            ;;
    esac
done
fails=0
while IFS=$'\t' read -r -a f; do
    c=()
    for x in "${cmd[@]}"; do
        for i in 1 2 3 4 5; do
            x="${x//\{${i}\}/${f[i - 1]}}"
        done
        c+=("${x}")
    done
    "${c[@]}" || fails=$((fails + 1))
done
exit "${fails}"
STUB
    chmod +x "${T}/bin/parallel"
}

# _p_python: the Python stub. With -c it prints FAKE_TOPOLOGY (default
# ring). With -m it logs its arguments to $T/driver.log, then fails as a
# check of the data file does when --topology is the file named in
# FAKE_BAD_DATA, and with another error when --dump is the file named in
# FAKE_BAD_DUMP.
_p_python() {
    cat >"${T}/bin/fakepython" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -c ]]; then
    printf '%s\n' "${FAKE_TOPOLOGY-ring}"
    exit "${FAKE_SPEC_CODE:-0}"
fi
printf '%s\n' "$*" >>"${T}/driver.log"
dump="" data=""
while (($#)); do
    case "$1" in
        --dump) dump="${2##*/}" ;;
        --topology) data="${2##*/}" ;;
    esac
    shift
done
echo "driver output for ${dump}"
if [[ -n "${FAKE_BAD_DATA:-}" && "${data}" == "${FAKE_BAD_DATA}" ]]; then
    echo "name: check 1 (atom IDs) failed: 3 atom IDs are not in ${data}" >&2
    exit 1
fi
if [[ -n "${FAKE_BAD_DUMP:-}" && "${dump}" == "${FAKE_BAD_DUMP}" ]]; then
    echo "ValueError: the first frame of ${dump} cannot be read" >&2
    exit 1
fi
STUB
    chmod +x "${T}/bin/fakepython"
}

# _p_run RUN [DUMP...]: a run folder under trjs/ with its data file and
# the dumps named, each one line long.
_p_run() {
    local run="$1" name
    shift
    mkdir -p "${S}/${run}"
    echo "data of ${run}" >"${S}/${run}/${run}.all.data"
    for name in "$@"; do
        echo "dump" >"${S}/${run}/${name}"
    done
}

_p_probe() {
    run_script "${P}/probe.sh" mockstudy plain --root "${R}" "$@"
}

# _p_calls: the driver's calls, with the root shortened to R.
_p_calls() {
    [[ -f "${T}/driver.log" ]] || return 0
    sed "s|${R}|R|g" "${T}/driver.log"
}

# --- probe.sh ---------------------------------------------------------------

# A whole dump is one task: the run's own data file, the whole's name
# without the topology, no dropped frame, and the driver's command line.
test_probe_whole_dump() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj w1ens1.j01.ring.all.lammpstrj
    _p_probe --group bug
    assert_status 0
    [[ "$(_p_calls)" == "-m polyphys_lab.mockstudy.driver probe --dump R/trjs/sp1-trjs/w1ens1.ring/w1ens1.ring.bug.lammpstrj --topology R/trjs/sp1-trjs/w1ens1.ring/w1ens1.ring.all.data --whole w1ens1 --group bug --out-root R" ]] ||
        fail "the driver's call: $(_p_calls)"
    assert_match "${T}/out" $'^OK\t-\tsp1\tw1ens1.ring\tw1ens1.ring.bug.lammpstrj$'
    assert_content "${R}/probes/probe-index.tsv" \
        $'status\tfallback\tspace\trun\tdump\nOK\t-\tsp1\tw1ens1.ring\tw1ens1.ring.bug.lammpstrj'
    assert_match "${T}/out" '^Program finished with exit code 0 at: '
    assert_no_match "${T}/out" 'driver output' "the driver's stdout is no index line"
    assert_match "${T}/err" '^driver output for w1ens1.ring.bug.lammpstrj$'
}

# Every segment but the one with the highest j drops its last frame, in
# the order of j as a number; each is named <whole>.j<NN>.
test_probe_segments_drop_all_but_the_last() {
    _p_setup
    _p_run w1ens1.ring w1ens1.j2.ring.all.lammpstrj w1ens1.j10.ring.all.lammpstrj \
        w1ens1.j1.ring.all.lammpstrj
    _p_probe --group all
    assert_status 0
    local calls
    calls="$(_p_calls | sed -E 's/.*--whole ([^ ]+) --group all --out-root R(.*)/\1\2/')"
    [[ "${calls}" == $'w1ens1.j1 --drop-last-frame\nw1ens1.j2 --drop-last-frame\nw1ens1.j10' ]] ||
        fail "the segments: ${calls}"
}

# A run of one segment keeps its last frame.
test_probe_one_segment_keeps_its_last_frame() {
    _p_setup
    _p_run w1ens1.ring w1ens1.j01.ring.all.lammpstrj
    _p_probe --group all
    assert_status 0
    assert_no_match "${T}/driver.log" 'drop-last-frame'
    assert_match "${T}/driver.log" '--whole w1ens1\.j01 '
}

# The topology comes from the study's spec: a study whose files do not
# carry it is probed under the same names, and a name is cut only at the
# spec's own topology.
test_probe_names_without_the_topology() {
    _p_setup
    export FAKE_TOPOLOGY=linear
    _p_run w1dt0.005ens1 w1dt0.005ens1.bug.lammpstrj
    _p_run w2ens1 w2ens1.j01.all.lammpstrj w2ens1.j02.all.lammpstrj
    _p_run w3ens1.ring w3ens1.ring.bug.lammpstrj
    _p_probe --group bug
    assert_status 0
    assert_match "${T}/driver.log" '--whole w1dt0\.005ens1 --group bug'
    assert_match "${T}/driver.log" '--whole w3ens1\.ring --group bug'
    _p_probe --group all
    assert_status 0
    assert_match "${T}/driver.log" '--whole w2ens1\.j01 --group all .* --drop-last-frame$'
    assert_match "${T}/driver.log" '--whole w2ens1\.j02 --group all --out-root [^ ]+$'
}

# A compressed dump, both kinds of dump, and a missing data file are
# errors of their run, with no task; a run with no dump of the group is
# NONE; the other runs are still probed, and the job ends with 1.
test_probe_run_errors() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj.gz
    _p_run w2ens1.ring w2ens1.ring.bug.lammpstrj w2ens1.j01.ring.bug.lammpstrj
    _p_run w3ens1.ring w3ens1.ring.bug.lammpstrj
    rm "${S}/w3ens1.ring/w3ens1.ring.all.data"
    _p_run w4ens1.ring w4ens1.j01.ring.all.lammpstrj
    _p_run w5ens1.ring w5ens1.ring.bug.lammpstrj
    mkdir "${S}/w6ens1.ring_incomplete"
    _p_probe --group bug
    assert_status 1
    assert_match "${T}/out" $'^ERROR\t-\tsp1\tw1ens1.ring\tw1ens1.ring.bug.lammpstrj.gz is compressed$'
    assert_match "${T}/out" $'^ERROR\t-\tsp1\tw2ens1.ring\tboth '
    assert_match "${T}/out" $'^ERROR\t-\tsp1\tw3ens1.ring\tno w3ens1.ring.all.data$'
    assert_match "${T}/out" $'^NONE\t-\tsp1\tw4ens1.ring\tno bug dump$'
    assert_match "${T}/out" $'^OK\t-\tsp1\tw5ens1.ring\t'
    assert_no_match "${T}/out" 'w6ens1'
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "driver calls: $(_p_calls)"
    assert_match "${T}/out" '^Program finished with exit code 1 at: '
}

# When a check of the run's data file fails, the dump is probed once more
# with the data file of the one crowder-free run of the same replicate in
# the space, whatever its other values; the index names that run.
test_probe_fallback_on_a_failed_check() {
    _p_setup 'CROWD_KEYWORD="nc"' 'REPLICATE_KEYWORD="ens"'
    _p_run ac1nc50l30ens2.ring ac1nc50l30ens2.ring.bug.lammpstrj
    _p_run ac1nc0l48ens2.ring
    _p_run ac1nc0l48ens1.ring
    _p_run ac1nc10l48ens2.ring
    export FAKE_BAD_DATA=ac1nc50l30ens2.ring.all.data
    _p_probe --group bug
    assert_status 0
    local data
    data="$(_p_calls | sed -E 's/.*--topology ([^ ]+) .*/\1/')"
    [[ "${data}" == $'R/trjs/sp1-trjs/ac1nc50l30ens2.ring/ac1nc50l30ens2.ring.all.data\nR/trjs/sp1-trjs/ac1nc0l48ens2.ring/ac1nc0l48ens2.ring.all.data' ]] ||
        fail "the data files tried: ${data}"
    assert_match "${T}/out" $'^OK\tac1nc0l48ens2.ring\tsp1\tac1nc50l30ens2.ring\t'
}

# The fallback is not taken after another failure, without the study's
# keywords, without a crowder-free run, or with two that fit; the task
# stays failed and the job ends with 1.
test_probe_no_fallback() {
    _p_setup 'CROWD_KEYWORD="nc"' 'REPLICATE_KEYWORD="ens"'
    _p_run ac1nc50l30ens2.ring ac1nc50l30ens2.ring.bug.lammpstrj
    _p_run ac1nc0l48ens2.ring
    export FAKE_BAD_DUMP=ac1nc50l30ens2.ring.bug.lammpstrj
    _p_probe --group bug
    assert_status 1 "another failure"
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "retried: $(_p_calls)"
    assert_match "${T}/out" $'^ERROR\t-\tsp1\tac1nc50l30ens2.ring\t'
    assert_match "${T}/err" 'ValueError: the first frame'

    unset FAKE_BAD_DUMP
    export FAKE_BAD_DATA=ac1nc50l30ens2.ring.all.data
    rm -r "${R}/probes" "${T}/driver.log"
    _p_run ac1nc0l55ens2.ring
    _p_probe --group bug
    assert_status 1 "two crowder-free runs"
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "retried: $(_p_calls)"
    assert_match "${T}/err" 'no one crowder-free run'

    rm -r "${R}/probes" "${T}/driver.log" "${S}/ac1nc0l55ens2.ring" "${S}/ac1nc0l48ens2.ring"
    _p_probe --group bug
    assert_status 1 "no crowder-free run"
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "retried: $(_p_calls)"

    _p_setup
    rm -r "${R}/probes" "${T}/driver.log"
    _p_run ac1nc0l48ens2.ring
    _p_probe --group bug
    assert_status 1 "no keywords in study.conf"
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "retried: $(_p_calls)"
}

# A crowder-free run whose own check fails has no other run to try.
test_probe_no_fallback_for_the_crowder_free_run() {
    _p_setup 'CROWD_KEYWORD="nc"' 'REPLICATE_KEYWORD="ens"'
    _p_run ac1nc0l48ens2.ring ac1nc0l48ens2.ring.bug.lammpstrj
    export FAKE_BAD_DATA=ac1nc0l48ens2.ring.all.data
    _p_probe --group bug
    assert_status 1
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "retried: $(_p_calls)"
}

# The joblog is named for the group and the list of dumps, and GNU
# parallel is told to resume it; another list gets another joblog.
test_probe_joblog_resumes() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    _p_probe --group bug
    _p_probe --group bug
    assert_status 0
    local logs
    mapfile -t logs < <(stub_calls parallel | grep -oE -- '--joblog [^ ]+' | sort -u)
    [[ "${#logs[@]}" -eq 1 && "${logs[0]}" == *"/probes/probe-bug-"*".joblog" ]] ||
        fail "joblogs: ${logs[*]}"
    stub_calls parallel | grep -q -- '--resume-failed' || fail "no --resume-failed"
    _p_run w2ens1.ring w2ens1.ring.bug.lammpstrj
    _p_probe --group bug
    mapfile -t logs < <(stub_calls parallel | grep -oE -- '--joblog [^ ]+' | sort -u)
    [[ "${#logs[@]}" -eq 2 ]] || fail "one joblog for two lists: ${logs[*]}"
}

# The stage writes only under probes/ and changes nothing under trjs/.
test_probe_writes_only_under_probes() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    local before
    before="$(snapshot "${R}/trjs")"
    _p_probe --group bug
    assert_status 0
    [[ "$(snapshot "${R}/trjs")" == "${before}" ]] || fail "trjs/ changed"
    [[ "$(cd "${R}" && find . -mindepth 1 -maxdepth 1 | sort | tr '\n' ' ')" == "./probes ./trjs " ]] ||
        fail "the root holds: $(ls -A "${R}")"
}

# The stage refuses, with exit code 2 and before any task, a root without
# trjs/, a root in a git working tree, a bad group or space, a missing
# space, missing site settings, an unreadable spec, and a bad keyword.
test_probe_refusals() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    run_script "${P}/probe.sh" mockstudy plain --root "${T}/data" --group bug
    assert_status 2 "no trjs/"
    _p_probe
    assert_status 2 "no group"
    _p_probe --group 'b/g'
    assert_status 2 "a bad group"
    _p_probe --group bug --space 'a/b'
    assert_status 2 "a bad space"
    _p_probe --group bug --space absent
    assert_status 2 "a missing space"
    FAKE_SPEC_CODE=1 _p_probe --group bug
    assert_status 2 "an unreadable spec"
    FAKE_TOPOLOGY='a b' _p_probe --group bug
    assert_status 2 "a bad topology"
    LAB_CLUSTER_CONF="${T}/absent.conf" _p_probe --group bug
    assert_status 2 "no site settings"
    command -v git >/dev/null || skip "git not installed"
    git -C "${R}" init -q
    _p_probe --group bug
    assert_status 2 "a git working tree"
    assert_match "${T}/err" 'inside a git working tree'
    rm -rf "${R}/.git"
    _p_setup 'CROWD_KEYWORD="n c"'
    _p_probe --group bug
    assert_status 2 "a bad keyword"
    assert_missing "${T}/driver.log"
    assert_missing "${R}/probes"
}

# The dry run lists each task and each run without one, calls no driver,
# and writes nothing.
test_probe_dry_run() {
    _p_setup
    _p_run w1ens1.ring w1ens1.j01.ring.all.lammpstrj w1ens1.j02.ring.all.lammpstrj
    _p_run w2ens1.ring
    _p_probe --group all --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tsp1\tw1ens1.ring\tw1ens1.j01.ring.all.lammpstrj\tw1ens1.j01\t1$'
    assert_match "${T}/out" $'^DRY\tsp1\tw1ens1.ring\tw1ens1.j02.ring.all.lammpstrj\tw1ens1.j02\t0$'
    assert_match "${T}/out" $'^NONE\t-\tsp1\tw2ens1.ring\tno all dump$'
    assert_missing "${T}/driver.log"
    assert_missing "${R}/probes"
    assert_not_called parallel
}

# --space limits the job to the spaces named.
test_probe_space_filter() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    mkdir -p "${R}/trjs/sp2-trjs/w9ens1.ring"
    echo dump >"${R}/trjs/sp2-trjs/w9ens1.ring/w9ens1.ring.bug.lammpstrj"
    echo data >"${R}/trjs/sp2-trjs/w9ens1.ring/w9ens1.ring.all.data"
    _p_probe --group bug --space sp2
    assert_status 0
    [[ "$(wc -l <"${T}/driver.log")" -eq 1 ]] || fail "driver calls: $(_p_calls)"
    assert_match "${T}/driver.log" 'sp2-trjs/w9ens1.ring'
}

# LAB_PYTHON_ENV, when set, is activated before the spec is read; one
# without bin/activate is refused.
test_probe_activates_the_environment() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    mkdir -p "${T}/env/bin"
    echo "echo activated >\"${T}/activated\"" >"${T}/env/bin/activate"
    echo "LAB_PYTHON_ENV=\"${T}/env\"" >"${LAB_CLUSTER_CONF}"
    _p_probe --group bug
    assert_status 0
    assert_exists "${T}/activated"
    ! stub_calls module | grep -qF 'module load' ||
        fail "module loads: $(stub_calls module)"
    echo "LAB_PYTHON_ENV=\"${T}/none\"" >"${LAB_CLUSTER_CONF}"
    _p_probe --group bug
    assert_status 2
}

# LAB_PYTHON_MODULES, when set, are loaded before the spec is read.
test_probe_loads_the_modules() {
    _p_setup
    _p_run w1ens1.ring w1ens1.ring.bug.lammpstrj
    echo 'LAB_PYTHON_MODULES="gcc arrow"' >"${LAB_CLUSTER_CONF}"
    _p_probe --group bug
    assert_status 0
    [[ "$(stub_calls module | cut -f2 | grep -F 'module load')" == "module load gcc arrow" ]] ||
        fail "module loads: $(stub_calls module)"
}

# --- submit.sh ------------------------------------------------------------

# One job, named for the group, with the stage's arguments and no account
# or address.
test_probe_submit() {
    _p_setup
    stub sbatch 'echo 4242'
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" --group bug --space sp1
    assert_status 0
    local calls
    calls="$(stub_calls sbatch)"
    [[ "$(wc -l <<<"${calls}")" -eq 1 ]] || fail "sbatch calls: ${calls}"
    grep -q -- '--job-name=probe-bug .*probe.sh mockstudy plain --root .* --group bug --space sp1$' <<<"${calls}" ||
        fail "the call: ${calls}"
    ! grep -qE -- '--account|-A |--mail' <<<"${calls}" || fail "an identity is passed"
    run_script "${P}/submit.sh" mockstudy plain --root "${R}"
    assert_status 2 "no group"
}

# With LAB_DRY_RUN=1 the command is printed and nothing is submitted.
test_probe_submit_dry_run() {
    _p_setup
    LAB_DRY_RUN=1 run_script "${P}/submit.sh" mockstudy plain --root "${R}" --group all
    assert_status 0
    assert_not_called sbatch
    assert_match "${T}/out" '^dry run: sbatch --parsable --job-name=probe-all .*probe\.sh mockstudy plain'
}
