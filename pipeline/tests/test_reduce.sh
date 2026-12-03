# shellcheck shell=bash
# Tests of pipeline/5-reduce: analysis.sh, all_in_one.sh, and submit.sh,
# on made-up probes/ trees that each test builds. GNU parallel is replaced
# by a stub that runs the tasks one after another, and Python by a stub
# that prints a polymer group for the spec and logs each call of the
# driver.

# --- Fixtures -----------------------------------------------------------

# _r_setup: a made-up study; site settings; a study root with an empty
# probes/; and the stubs. Sets P (the stage) and R (the root).
_r_setup() {
    make_study "${T}/projects" mockstudy plain
    export LAB_PROJECTS_DIR="${T}/projects"
    export LAB_CLUSTER_CONF="${T}/site.conf"
    echo 'LAB_PYTHON_ENV=""' >"${LAB_CLUSTER_CONF}"
    P="${LAB_TEST_ROOT}/pipeline/5-reduce"
    R="${T}/data/Mock"
    mkdir -p "${R}/probes"
    _r_serial_parallel
    _r_python
    export LAB_REDUCE_PYTHON="${T}/bin/fakepython"
}

# _r_serial_parallel: a parallel that logs its call, then runs the
# command once per line of stdin, {1} and {2} replaced by the line's
# tab-separated fields, and exits with the number of failed tasks.
_r_serial_parallel() {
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
        x="${x//\{1\}/${f[0]}}"
        x="${x//\{2\}/${f[1]}}"
        c+=("${x}")
    done
    "${c[@]}" || fails=$((fails + 1))
done
exit "${fails}"
STUB
    chmod +x "${T}/bin/parallel"
}

# _r_python: the Python stub. With -c it prints FAKE_GROUP (default bug)
# and exits with FAKE_SPEC_CODE. With -m it logs its arguments to
# $T/driver.log, then fails when --probe-dir ends in FAKE_BAD_FOLDER, and
# exits with FAKE_AIO_CODE for all-in-one.
_r_python() {
    cat >"${T}/bin/fakepython" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -c ]]; then
    printf '%s\n' "${FAKE_GROUP-bug}"
    exit "${FAKE_SPEC_CODE:-0}"
fi
printf '%s\n' "$*" >>"${T}/driver.log"
echo "driver output"
if [[ "$*" == *" all-in-one "* ]]; then
    exit "${FAKE_AIO_CODE:-0}"
fi
if [[ -n "${FAKE_BAD_FOLDER:-}" && "$*" == *"/${FAKE_BAD_FOLDER}" ]]; then
    echo "FileNotFoundError: a property's file is missing" >&2
    exit 1
fi
STUB
    chmod +x "${T}/bin/fakepython"
}

# _r_folders NAME...: probe folders under probes/, each with one file.
_r_folders() {
    local name
    for name in "$@"; do
        mkdir -p "${R}/probes/${name}"
        echo probe >"${R}/probes/${name}/file.npy"
    done
}

_r_analysis() {
    run_script "${P}/analysis.sh" mockstudy plain --root "${R}" "$@"
}

_r_all_in_one() {
    run_script "${P}/all_in_one.sh" mockstudy plain --root "${R}" "$@"
}

# _r_calls: the driver's calls, with the root shortened to R.
_r_calls() {
    [[ -f "${T}/driver.log" ]] || return 0
    sed "s|${R}|R|g" "${T}/driver.log"
}

# --- analysis.sh --------------------------------------------------------

# Each <space>-<group>-probe folder is one call of reduce-space, in a
# fixed order; another folder in probes/ is counted and not reduced.
test_reduce_one_call_per_probe_folder() {
    _r_setup
    _r_folders sp1-bug-probe sp1-all-probe sp2-bug-probe sp1-probe-bugWhole
    _r_analysis
    assert_status 0
    [[ "$(_r_calls)" == "-m polyphys_lab.mockstudy.driver reduce-space --probe-dir R/probes/sp1-all-probe
-m polyphys_lab.mockstudy.driver reduce-space --probe-dir R/probes/sp1-bug-probe
-m polyphys_lab.mockstudy.driver reduce-space --probe-dir R/probes/sp2-bug-probe" ]] ||
        fail "driver calls: $(_r_calls)"
    assert_match "${T}/err" '1 folders in .* are not <space>-<group>-probe'
    assert_match "${R}/analysis/reduce-index.tsv" $'^OK\tsp2\tbug\tsp2-bug-probe$'
}

# --group and --space limit the folders reduced; a named space with no
# folder is refused.
test_reduce_filters() {
    _r_setup
    _r_folders sp1-bug-probe sp1-all-probe sp2-bug-probe
    _r_analysis --group bug
    assert_status 0
    [[ "$(_r_calls | grep -c -- '-bug-probe$')" -eq 2 && "$(_r_calls | wc -l)" -eq 2 ]] ||
        fail "--group bug: $(_r_calls)"
    rm -f "${T}/driver.log"
    _r_analysis --space sp1
    assert_status 0
    [[ "$(_r_calls | grep -c -- '/sp1-')" -eq 2 && "$(_r_calls | wc -l)" -eq 2 ]] ||
        fail "--space sp1: $(_r_calls)"
    rm -f "${T}/driver.log"
    _r_analysis --space sp1 --space sp9
    assert_status 2 "a named space with no folder"
    assert_match "${T}/err" "no probe folder of the space sp9"
    assert_missing "${T}/driver.log"
}

# A failed folder does not stop the others; the job exits 1, and the
# index says which folder failed.
test_reduce_failed_folder_does_not_stop_the_others() {
    _r_setup
    _r_folders sp1-bug-probe sp2-bug-probe sp3-bug-probe
    FAKE_BAD_FOLDER=sp2-bug-probe _r_analysis
    assert_status 1
    [[ "$(_r_calls | wc -l)" -eq 3 ]] || fail "driver calls: $(_r_calls)"
    assert_match "${R}/analysis/reduce-index.tsv" $'^ERROR\tsp2\tbug\tsp2-bug-probe$'
    assert_match "${R}/analysis/reduce-index.tsv" $'^OK\tsp3\tbug\tsp3-bug-probe$'
    assert_match "${T}/err" 'sp2-bug-probe: the driver ended with exit code 1'
}

# The joblog is named for the list of folders and resumes failed tasks:
# the same list reads the same joblog, and another list another one.
test_reduce_joblog_resumes() {
    _r_setup
    _r_folders sp1-bug-probe
    _r_analysis
    _r_analysis
    assert_status 0
    local logs
    mapfile -t logs < <(stub_calls parallel | grep -oE -- '--joblog [^ ]+' | sort -u)
    [[ "${#logs[@]}" -eq 1 && "${logs[0]}" == *"/analysis/reduce-"*".joblog" ]] ||
        fail "joblogs: ${logs[*]}"
    stub_calls parallel | grep -q -- '--resume-failed' || fail "no --resume-failed"
    _r_folders sp2-bug-probe
    _r_analysis
    mapfile -t logs < <(stub_calls parallel | grep -oE -- '--joblog [^ ]+' | sort -u)
    [[ "${#logs[@]}" -eq 2 ]] || fail "one joblog for two lists: ${logs[*]}"
}

# Step 1 writes only under analysis/ and changes nothing under probes/.
test_reduce_writes_only_under_analysis() {
    _r_setup
    _r_folders sp1-bug-probe
    local before
    before="$(snapshot "${R}/probes")"
    _r_analysis
    assert_status 0
    [[ "$(snapshot "${R}/probes")" == "${before}" ]] || fail "probes/ changed"
    [[ "$(cd "${R}" && find . -mindepth 1 -maxdepth 1 | sort | tr '\n' ' ')" == "./analysis ./probes " ]] ||
        fail "the root holds: $(ls -A "${R}")"
}

# Step 1 refuses, with exit code 2 and before any call, a root without
# probes/, a bad group or space, no folder to reduce, missing site
# settings, and a root in a git working tree.
test_reduce_refusals() {
    _r_setup
    run_script "${P}/analysis.sh" mockstudy plain --root "${T}/data"
    assert_status 2 "no probes/"
    _r_analysis
    assert_status 2 "no folder to reduce"
    _r_folders sp1-bug-probe
    _r_analysis --group 'b/g'
    assert_status 2 "a bad group"
    _r_analysis --space 'a/b'
    assert_status 2 "a bad space"
    LAB_CLUSTER_CONF="${T}/absent.conf" _r_analysis
    assert_status 2 "no site settings"
    command -v git >/dev/null || skip "git not installed"
    git -C "${R}" init -q
    _r_analysis
    assert_status 2 "a git working tree"
    assert_match "${T}/err" 'inside a git working tree'
    assert_missing "${T}/driver.log"
}

# The dry run lists each folder, calls no driver, and writes nothing.
test_reduce_dry_run() {
    _r_setup
    _r_folders sp1-bug-probe sp1-all-probe
    _r_analysis --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tsp1\tbug\tsp1-bug-probe$'
    assert_match "${T}/out" $'^DRY\tsp1\tall\tsp1-all-probe$'
    assert_missing "${T}/driver.log"
    assert_missing "${R}/analysis"
    assert_not_called parallel
}

# The job loads LAB_PYTHON_MODULES before it calls the driver.
test_reduce_loads_the_modules() {
    _r_setup
    _r_folders sp1-bug-probe
    echo 'LAB_PYTHON_MODULES="gcc arrow"' >"${LAB_CLUSTER_CONF}"
    _r_analysis
    assert_status 0
    [[ "$(stub_calls module | cut -f2 | grep -F 'module load')" == "module load gcc arrow" ]] ||
        fail "module loads: $(stub_calls module)"
}

# --- all_in_one.sh ------------------------------------------------------

# One call of all-in-one with every space that has a probe folder of the
# spec's polymer group, by name; a space with only another group's
# folder is not gathered.
test_all_in_one_gathers_the_polymer_group_spaces() {
    _r_setup
    _r_folders sp1-bug-probe sp2-bug-probe sp1-all-probe sp3-all-probe
    _r_all_in_one
    assert_status 0
    [[ "$(_r_calls)" == "-m polyphys_lab.mockstudy.driver all-in-one --out-root R --space sp1 --space sp2" ]] ||
        fail "driver calls: $(_r_calls)"
    FAKE_GROUP=all _r_all_in_one
    assert_status 0
    [[ "$(_r_calls | tail -n 1)" == *"--space sp1 --space sp3" ]] ||
        fail "the spec's group: $(_r_calls)"
}

# --space gives the spaces, in their order, in place of the probe
# folders.
test_all_in_one_space_list() {
    _r_setup
    _r_folders sp1-bug-probe sp2-bug-probe
    _r_all_in_one --space sp2 --space sp9
    assert_status 0
    [[ "$(_r_calls)" == *"all-in-one --out-root R --space sp2 --space sp9" ]] ||
        fail "driver calls: $(_r_calls)"
}

# A failed driver ends the job with exit code 1.
test_all_in_one_driver_failure() {
    _r_setup
    _r_folders sp1-bug-probe
    FAKE_AIO_CODE=1 _r_all_in_one
    assert_status 1
    assert_match "${T}/err" 'the driver ended with exit code 1'
}

# Step 2 refuses, with exit code 2 and before any call, a root without
# probes/, no probe folder of the polymer group, a bad space, an
# unreadable spec, a bad group, and a root in a git working tree.
test_all_in_one_refusals() {
    _r_setup
    run_script "${P}/all_in_one.sh" mockstudy plain --root "${T}/data"
    assert_status 2 "no probes/"
    _r_folders sp1-all-probe
    _r_all_in_one
    assert_status 2 "no folder of the polymer group"
    _r_folders sp1-bug-probe
    _r_all_in_one --space 'a/b'
    assert_status 2 "a bad space"
    FAKE_SPEC_CODE=1 _r_all_in_one
    assert_status 2 "an unreadable spec"
    FAKE_GROUP='b g' _r_all_in_one
    assert_status 2 "a bad group"
    command -v git >/dev/null || skip "git not installed"
    git -C "${R}" init -q
    _r_all_in_one
    assert_status 2 "a git working tree"
    assert_missing "${T}/driver.log"
}

# The dry run lists each space and whether its ens folder exists, calls
# no driver, and writes nothing.
test_all_in_one_dry_run() {
    _r_setup
    _r_folders sp1-bug-probe sp2-bug-probe
    mkdir -p "${R}/analysis/sp1-bug-ens"
    local before
    before="$(cd "${R}" && find . | sort)"
    _r_all_in_one --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tsp1\tsp1-bug-ens\tyes$'
    assert_match "${T}/out" $'^DRY\tsp2\tsp2-bug-ens\tno$'
    assert_missing "${T}/driver.log"
    [[ "$(cd "${R}" && find . | sort)" == "${before}" ]] || fail "the dry run wrote"
}

# --- submit.sh ----------------------------------------------------------

# Two jobs: analysis.sh with the filters, then all_in_one.sh with the
# same spaces, after the first succeeds and cancelled if it fails; no
# account or address.
test_reduce_submit() {
    _r_setup
    stub sbatch 'echo 4242'
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" --group bug --space sp1
    assert_status 0
    local calls
    calls="$(stub_calls sbatch)"
    [[ "$(wc -l <<<"${calls}")" -eq 2 ]] || fail "sbatch calls: ${calls}"
    grep -q -- '--parsable .*/analysis\.sh mockstudy plain --root .* --group bug --space sp1$' \
        <<<"$(sed -n 1p <<<"${calls}")" || fail "the first call: ${calls}"
    grep -q -- '--parsable --dependency=afterok:4242 --kill-on-invalid-dep=yes .*/all_in_one\.sh mockstudy plain --root .* --space sp1$' \
        <<<"$(sed -n 2p <<<"${calls}")" || fail "the second call: ${calls}"
    ! grep -qE -- '--account|-A |--mail' <<<"${calls}" || fail "an identity is passed"
}

# --only submits one step, all_in_one.sh then without a dependency;
# --group with --only allInOne is refused.
test_reduce_submit_only() {
    _r_setup
    stub sbatch 'echo 4242'
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" --only analysis
    assert_status 0
    [[ "$(stub_calls sbatch | wc -l)" -eq 1 ]] || fail "sbatch calls: $(stub_calls sbatch)"
    stub_calls sbatch | grep -q 'analysis\.sh' || fail "not analysis.sh"
    : >"${STUB_LOG}"
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" --only allInOne
    assert_status 0
    [[ "$(stub_calls sbatch | wc -l)" -eq 1 ]] || fail "sbatch calls: $(stub_calls sbatch)"
    ! stub_calls sbatch | grep -q -- '--dependency' || fail "a dependency without step 1"
    stub_calls sbatch | grep -q 'all_in_one\.sh' || fail "not all_in_one.sh"
    run_script "${P}/submit.sh" mockstudy plain --root "${R}" --only allInOne --group bug
    assert_status 2 "--group with --only allInOne"
}

# A failed submission of step 1 submits nothing more.
test_reduce_submit_stops_when_sbatch_fails() {
    _r_setup
    stub sbatch 'exit 1'
    run_script "${P}/submit.sh" mockstudy plain --root "${R}"
    assert_status 1
    [[ "$(stub_calls sbatch | wc -l)" -eq 1 ]] || fail "sbatch calls: $(stub_calls sbatch)"
}

# With LAB_DRY_RUN=1 both commands are printed and nothing is submitted.
test_reduce_submit_dry_run() {
    _r_setup
    LAB_DRY_RUN=1 run_script "${P}/submit.sh" mockstudy plain --root "${R}"
    assert_status 0
    assert_not_called sbatch
    assert_match "${T}/out" '^dry run: sbatch --parsable .*analysis\.sh mockstudy plain'
    assert_match "${T}/out" '^dry run: sbatch --parsable --dependency=afterok:\\<analysis\\ job\\ id\\> --kill-on-invalid-dep=yes .*all_in_one\.sh'
}
