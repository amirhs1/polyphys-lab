# shellcheck shell=bash
# Tests of pipeline/3-extract: extract.sh, merge.sh, and submit.sh, on
# made-up run folders and run tars that each test builds. GNU parallel is
# replaced by a stub that runs the tasks one after another.

# --- Fixtures -----------------------------------------------------------

# _x_setup: a made-up study, a node-local folder, a study root with one
# space, and the serial parallel. Sets X (the stage), R (the root), and S
# (the space's simsAll folder).
_x_setup() {
    make_study "${T}/projects" mockstudy plain
    export LAB_PROJECTS_DIR="${T}/projects"
    export SLURM_TMPDIR="${T}/node"
    mkdir -p "${SLURM_TMPDIR}"
    X="${LAB_TEST_ROOT}/pipeline/3-extract"
    R="${T}/data/Mock"
    S="${R}/simsAll/sp1-simsAll"
    mkdir -p "${S}"
    _x_serial_parallel
}

# _x_serial_parallel: a parallel that logs its call, then runs the
# command once per line of stdin, {1} and {2} replaced by the line's
# tab-separated fields, and exits with the number of failed tasks.
_x_serial_parallel() {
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
while IFS=$'\t' read -r a b; do
    c=()
    for x in "${cmd[@]}"; do
        x="${x//\{1\}/${a}}"
        c+=("${x//\{2\}/${b}}")
    done
    "${c[@]}" || fails=$((fails + 1))
done
exit "${fails}"
STUB
    chmod +x "${T}/bin/parallel"
}

# _dump FILE TIMESTEP...: a LAMMPS dump of two atoms, one frame per
# timestep. Atom 1's x is TAG (default 0), so two dumps can be told apart.
_dump() {
    local file="$1" t
    shift
    for t in "$@"; do
        printf 'ITEM: TIMESTEP\n%s\nITEM: NUMBER OF ATOMS\n2\n' "${t}"
        printf 'ITEM: BOX BOUNDS pp pp pp\n0 10\n0 10\n0 10\n'
        printf 'ITEM: ATOMS id type x y z\n1 1 %s 0 0\n2 1 %s.5 1 1\n' "${TAG:-0}" "${t}"
    done >"${file}"
}

# _timesteps FILE: the timesteps of a dump, space-separated.
_timesteps() {
    awk 'w { printf "%s%s", s, $1; s = " "; w = 0; next } /^ITEM: TIMESTEP/ { w = 1 }' "$1"
}

# _run_folder DIR RUN: a finished run as LAMMPS leaves it: two gzipped
# all segments, a plain bug dump, the end-of-run data file, the log, a
# restart file, and a fake data file that is not the run's.
_run_folder() {
    local dir="$1" run="$2" whole="${2%.ring}"
    mkdir -p "${dir}/restarts"
    _dump "${dir}/${whole}.j01.ring.all.lammpstrj" 0 10
    _dump "${dir}/${whole}.j02.ring.all.lammpstrj" 10 20
    gzip "${dir}/${whole}.j01.ring.all.lammpstrj" "${dir}/${whole}.j02.ring.all.lammpstrj"
    _dump "${dir}/${run}.bug.lammpstrj" 0 10 20
    echo "data of ${run}" >"${dir}/${run}.all.data"
    echo "fake bug data" >"${dir}/${run}.bug.data"
    echo "log of ${run}" >"${dir}/log.lammps"
    echo "restart" >"${dir}/restarts/restart.1.100"
    echo "input" >"${dir}/input.lmp"
}

# _run_tar SPACEDIR RUN [EXT]: the same run packed as <run>.tar.gz (or
# EXT), with its files under <run>/.
_run_tar() {
    _run_folder "${T}/pack/$2" "$2"
    if [[ "${3:-.tar.gz}" == .tar ]]; then
        tar -cf "$1/$2.tar" -C "${T}/pack" "$2"
    else
        tar -czf "$1/$2.tar.gz" -C "${T}/pack" "$2"
    fi
}

_x_extract() {
    run_script "${X}/extract.sh" mockstudy plain --root "${R}" "$@"
}

_x_merge() {
    run_script "${X}/merge.sh" mockstudy plain --root "${R}" "$@"
}

_trjs() { printf '%s' "${R}/trjs/sp1-trjs/$1"; }

# --- extract.sh: what it copies -------------------------------------------

# A run folder's dumps land decompressed and byte-equal in trjs, its data
# file beside them, and its log in logs as <run>.log; a file in the space
# folder that is no run folder or tar is not read.
test_extract_run_folder() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    echo "notes" >"${S}/README"
    echo "a script" >"${S}/submit.sh"
    _x_extract
    assert_status 0
    assert_no_match "${T}/out" 'README|submit\.sh' "a file that is no folder or tar is read"
    local d
    d="$(_trjs w1ens1.ring)"
    gzip -dc "${S}/w1ens1.ring/w1ens1.j01.ring.all.lammpstrj.gz" | cmp -s - "${d}/w1ens1.j01.ring.all.lammpstrj" ||
        fail "j01 is not the decompressed source"
    gzip -dc "${S}/w1ens1.ring/w1ens1.j02.ring.all.lammpstrj.gz" | cmp -s - "${d}/w1ens1.j02.ring.all.lammpstrj" ||
        fail "j02 is not the decompressed source"
    cmp -s "${S}/w1ens1.ring/w1ens1.ring.bug.lammpstrj" "${d}/w1ens1.ring.bug.lammpstrj" ||
        fail "the bug dump is not the source"
    assert_content "${d}/w1ens1.ring.all.data" "data of w1ens1.ring"
    assert_content "${R}/logs/sp1-logs/w1ens1.ring.log" "log of w1ens1.ring"
    assert_missing "${d}/w1ens1.ring.bug.data" "the fake data file is copied"
    assert_missing "${d}/restarts" "restarts/ is copied"
    assert_missing "${d}/input.lmp" "an input is copied"
    [[ -z "$(find "${R}/trjs" "${R}/logs" -name '*.gz' -o -name '.*.part.*')" ]] ||
        fail "a compressed or partial file is left"
    assert_match "${R}/trjs/extract-index.tsv" $'^OK\t5\t0\t-\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring$'
}

# A run tar, gzipped or not, gives the same files, by member selection,
# and its staging folder is removed from the node-local folder.
test_extract_run_tars() {
    _x_setup
    _run_tar "${S}" w1ens1.ring
    _run_tar "${S}" w2ens1.ring .tar
    _x_extract
    assert_status 0
    local run
    for run in w1ens1.ring w2ens1.ring; do
        assert_exists "$(_trjs "${run}")/${run%.ring}.j01.ring.all.lammpstrj"
        assert_exists "$(_trjs "${run}")/${run%.ring}.j02.ring.all.lammpstrj"
        assert_exists "$(_trjs "${run}")/${run}.bug.lammpstrj"
        assert_content "$(_trjs "${run}")/${run}.all.data" "data of ${run}"
        assert_content "${R}/logs/sp1-logs/${run}.log" "log of ${run}"
        assert_missing "$(_trjs "${run}")/${run}.bug.data"
    done
    [[ -z "$(find "${SLURM_TMPDIR}" -type f)" ]] ||
        fail "files left in the node-local folder: $(find "${SLURM_TMPDIR}" -type f)"
}

# Part folders and tars of a restarted run are skipped and never read;
# part dumps are left and counted; part logs are copied under their names.
test_extract_skips_parts() {
    _x_setup
    local src="${T}/pack/w1ens1.ring"
    _run_folder "${src}" w1ens1.ring
    _dump "${src}/w1ens1.ring.bug.incomplete.lammpstrj" 0 10
    _dump "${src}/w1ens1.j02.ring.all.restart.lammpstrj" 10 20
    gzip "${src}/w1ens1.j02.ring.all.restart.lammpstrj"
    echo "first job" >"${src}/w1ens1.ring.incomplete.log"
    rm "${src}/log.lammps"
    tar -czf "${S}/w1ens1.ring.tar.gz" -C "${T}/pack" w1ens1.ring
    echo "not a tar" >"${S}/w1ens1.ring_incomplete.tar.gz"
    mkdir -p "${S}/w1ens1.ring_res"
    echo "never read" >"${S}/w1ens1.ring_res/log.lammps"
    _x_extract
    assert_status 0
    local d
    d="$(_trjs w1ens1.ring)"
    assert_missing "${d}/w1ens1.ring.bug.incomplete.lammpstrj"
    assert_missing "${d}/w1ens1.j02.ring.all.restart.lammpstrj"
    assert_content "${R}/logs/sp1-logs/w1ens1.ring.incomplete.log" "first job"
    assert_missing "${R}/trjs/sp1-trjs/w1ens1.ring_res"
    assert_missing "${R}/trjs/sp1-trjs/w1ens1.ring_incomplete"
    local index="${R}/trjs/extract-index.tsv"
    assert_match "${index}" $'^OK\t5\t2\t'
    assert_match "${index}" $'^SKIP\t0\t0\t-\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring_incomplete.tar.gz$'
    assert_match "${index}" $'^SKIP\t0\t0\t-\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring_res$'
}

# The data file LAMMPS wrote, <run>.all.original.data, is preferred to an
# edited <run>.all.data, and the index says so.
test_extract_prefers_original_data() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    echo "edited" >"${S}/w1ens1.ring/w1ens1.ring.all.data"
    echo "as written" >"${S}/w1ens1.ring/w1ens1.ring.all.original.data"
    _x_extract
    assert_status 0
    assert_content "$(_trjs w1ens1.ring)/w1ens1.ring.all.data" "as written"
    assert_missing "$(_trjs w1ens1.ring)/w1ens1.ring.all.original.data"
    assert_match "${R}/trjs/extract-index.tsv" 'data file from w1ens1\.ring\.all\.original\.data'
}

# --member replaces the dump patterns: only the files it names are taken.
test_extract_member_glob() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    echo "custom" >"${S}/w1ens1.ring/w1ens1.ring.custom.xyz"
    _x_extract --member '*.custom.xyz'
    assert_status 0
    assert_content "$(_trjs w1ens1.ring)/w1ens1.ring.custom.xyz" "custom"
    assert_missing "$(_trjs w1ens1.ring)/w1ens1.ring.bug.lammpstrj"
}

# --- extract.sh: what it never does ---------------------------------------

# Nothing under simsAll/ changes, for a run folder or a run tar.
test_extract_leaves_simsall_unchanged() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    _run_tar "${S}" w2ens1.ring
    local before
    before="$(snapshot "${R}/simsAll")"
    _x_extract
    assert_status 0
    [[ "$(snapshot "${R}/simsAll")" == "${before}" ]] || fail "simsAll/ changed"
}

# A second submission keeps identical files; a differing file is an error
# and is left as it is. Both submissions name the same joblog.
test_extract_never_overwrites() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    _x_extract
    assert_status 0
    _x_extract
    assert_status 0 "second submission"
    local jl
    jl="$(stub_calls parallel | grep -oE 'extract-[0-9]+\.joblog' | sort -u)"
    [[ "$(wc -l <<<"${jl}")" -eq 1 && -n "${jl}" ]] || fail "joblogs: ${jl}"
    local f
    f="$(_trjs w1ens1.ring)/w1ens1.ring.bug.lammpstrj"
    echo "changed by hand" >"${f}"
    _x_extract
    assert_status 1 "a differing file"
    assert_content "${f}" "changed by hand"
    assert_match "${T}/out" $'^ERROR\t'
}

# A corrupt .gz is an error for its run only: no file under a final name,
# no partial file, the job exits 1 with its status line, the other run is
# done.
test_extract_corrupt_gzip() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    _run_folder "${S}/w2ens1.ring" w2ens1.ring
    printf 'not gzip at all' >"${S}/w1ens1.ring/w1ens1.j01.ring.all.lammpstrj.gz"
    _x_extract
    assert_status 1
    assert_missing "$(_trjs w1ens1.ring)/w1ens1.j01.ring.all.lammpstrj"
    [[ -z "$(find "${R}/trjs" -name '.*.part.*')" ]] || fail "a partial file is left"
    assert_exists "$(_trjs w2ens1.ring)/w2ens1.j01.ring.all.lammpstrj"
    assert_match "${T}/out" $'^ERROR\t[0-9]+\t0\t-\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring$'
    assert_match "${T}/out" $'^OK\t5\t0\t-\tsp1\tsimsAll/sp1-simsAll/w2ens1.ring$'
    assert_match "${T}/out" '^Program finished with exit code 1 at: '
}

# A job killed while it writes a file leaves no file under the final
# name, only its temporary one.
test_extract_killed_write_leaves_no_final_file() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    local gz
    gz="$(command -v gzip)"
    cat >"${T}/bin/gzip" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == -dc ]]; then
    printf 'ITEM: TIMESTEP\n'
    kill -9 "\${PPID}"
    exit 137
fi
exec "${gz}" "\$@"
STUB
    chmod +x "${T}/bin/gzip"
    _x_extract
    assert_status 1
    assert_missing "$(_trjs w1ens1.ring)/w1ens1.j01.ring.all.lammpstrj"
    [[ -n "$(find "$(_trjs w1ens1.ring)" -name '.w1ens1.j01.ring.all.lammpstrj.part.*')" ]] ||
        fail "no temporary file: the write did not start"
}

# A run whose source holds nothing to take is NONE, not a failure.
test_extract_none() {
    _x_setup
    mkdir -p "${S}/w1ens1.ring"
    echo "input" >"${S}/w1ens1.ring/input.lmp"
    _x_extract
    assert_status 0
    assert_match "${T}/out" $'^NONE\t0\t0\t-\tsp1\t'
    assert_match "${T}/out" '^Program finished with exit code 0 at: '
}

# Two files of one run with the same name (in two folders of it) are an
# error; a run with both a folder and a tar is refused.
test_extract_name_clash() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    mkdir -p "${S}/w1ens1.ring/copy"
    cp "${S}/w1ens1.ring/w1ens1.ring.bug.lammpstrj" "${S}/w1ens1.ring/copy/"
    _x_extract
    assert_status 1
    assert_match "${T}/err" 'both give w1ens1\.ring\.bug\.lammpstrj'
    rm -rf "${S}/w1ens1.ring/copy" "${R}/trjs" "${R}/logs"
    _run_tar "${S}" w1ens1.ring
    _x_extract
    assert_status 2
    assert_match "${T}/err" 'two sources for the run w1ens1\.ring'
}

# The checks report, never fix: a gap in the segments, a segment that
# starts before the last ends, and timesteps that do not increase.
test_extract_checks_report() {
    _x_setup
    local d="${S}/w1ens1.ring"
    mkdir -p "${d}"
    _dump "${d}/w1ens1.j01.ring.all.lammpstrj" 0 10 20
    _dump "${d}/w1ens1.j03.ring.all.lammpstrj" 30 40
    _dump "${d}/w1ens1.j02.ring.all.lammpstrj" 15 30
    _dump "${d}/w1ens1.ring.bug.lammpstrj" 0 20 10
    _x_extract
    assert_status 0
    local index="${R}/trjs/extract-index.tsv"
    assert_match "${index}" 'segment 2 of w1ens1\.j\*\.ring\.all\.lammpstrj starts before segment 1 ends'
    assert_match "${index}" 'timesteps not increasing in w1ens1\.ring\.bug\.lammpstrj at 10'
    rm "$(_trjs w1ens1.ring)/w1ens1.j02.ring.all.lammpstrj" "${d}/w1ens1.j02.ring.all.lammpstrj"
    rm "${index}"
    _x_extract
    assert_match "${index}" 'segment 2 of w1ens1\.j\*\.ring\.all\.lammpstrj missing'
    [[ "$(_timesteps "$(_trjs w1ens1.ring)/w1ens1.ring.bug.lammpstrj")" == "0 20 10" ]] ||
        fail "a checked dump was changed"
}

# --- extract.sh: refusals and the dry run ---------------------------------

# Refused with exit 2 and nothing written: no --root, a root without
# simsAll/, a root in a git working tree, an unknown study or variant, a
# bad space, an unknown option, and a missing SLURM_TMPDIR.
test_extract_refusals() {
    _x_setup
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    run_script "${X}/extract.sh" mockstudy plain
    assert_status 2 "no --root"
    run_script "${X}/extract.sh" mockstudy plain --root "${T}/data"
    assert_status 2 "no simsAll"
    run_script "${X}/extract.sh" nostudy plain --root "${R}"
    assert_status 2 "unknown study"
    run_script "${X}/extract.sh" mockstudy novariant --root "${R}"
    assert_status 2 "unknown variant"
    _x_extract --space '../sp1'
    assert_status 2 "bad space"
    _x_extract --space sp9
    assert_status 2 "missing space"
    _x_extract --bogus
    assert_status 2 "unknown option"
    (
        unset SLURM_TMPDIR
        _x_extract
        assert_status 2 "no SLURM_TMPDIR"
    ) || exit 1
    git init -q "${T}/data"
    _x_extract
    assert_status 2 "git working tree"
    assert_match "${T}/err" 'inside a git working tree'
    assert_match "${T}/out" '^Program finished with exit code 2 at: '
    assert_missing "${R}/trjs"
    assert_missing "${R}/logs"
    assert_not_called parallel
}

# The dry run lists the runs and the skipped parts, needs no
# SLURM_TMPDIR, and writes nothing.
test_extract_dry_run() {
    _x_setup
    unset SLURM_TMPDIR
    _run_folder "${S}/w1ens1.ring" w1ens1.ring
    mkdir "${S}/w1ens1.ring_res"
    _x_extract --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring\ttrjs/sp1-trjs/w1ens1.ring/\tlogs/sp1-logs/$'
    assert_match "${T}/out" $'^SKIP\tsp1\tsimsAll/sp1-simsAll/w1ens1.ring_res$'
    assert_missing "${R}/trjs"
    assert_missing "${R}/logs"
    assert_not_called parallel
}

# --- merge.sh -------------------------------------------------------------

_merge_list() { # _merge_list ROW...: the list file, one row per argument
    printf '%s\n' "$@" | tr '|' '\t' >"${T}/merge.tsv"
}

# The rule: the stopped dump's frames up to and including the restart's
# first timestep, then the restart's frames after its first; inputs kept.
test_merge_rule() {
    _x_setup
    local d
    d="$(_trjs w1ens1.ring)"
    mkdir -p "${d}"
    TAG=1 _dump "${d}/stopped.lammpstrj" 0 10 20 30 40 50
    TAG=2 _dump "${d}/restart.lammpstrj" 30 40 50 60
    cp "${d}/stopped.lammpstrj" "${T}/s.copy"
    cp "${d}/restart.lammpstrj" "${T}/r.copy"
    _merge_list "sp1|w1ens1.ring|stopped.lammpstrj|restart.lammpstrj|merged.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 0
    [[ "$(_timesteps "${d}/merged.lammpstrj")" == "0 10 20 30 40 50 60" ]] ||
        fail "timesteps: $(_timesteps "${d}/merged.lammpstrj")"
    # 30 comes from the stopped dump (x = 1), 40 on from the restart (x = 2).
    [[ "$(awk '/^1 1 /{ printf "%s", $3 }' "${d}/merged.lammpstrj")" == "1111222" ]] ||
        fail "the frames' sources: $(awk '/^1 1 /{ printf "%s", $3 }' "${d}/merged.lammpstrj")"
    TAG=1 _dump "${T}/head" 0 10 20 30
    TAG=2 _dump "${T}/tail" 40 50 60
    cat "${T}/head" "${T}/tail" | cmp -s - "${d}/merged.lammpstrj" || fail "the merged bytes"
    cmp -s "${d}/stopped.lammpstrj" "${T}/s.copy" || fail "the stopped dump changed"
    cmp -s "${d}/restart.lammpstrj" "${T}/r.copy" || fail "the restart dump changed"
    assert_match "${T}/out" $'^OK\tsp1\tw1ens1.ring\tmerged.lammpstrj\tT_r 30, from stopped 4, dropped 2, from restart 3$'
    assert_match "${T}/out" '^Program finished with exit code 0 at: '
}

# Timesteps are read only on the line after ITEM: TIMESTEP: an atom line
# that holds T_r does not cut the stopped dump.
test_merge_reads_only_timestep_lines() {
    _x_setup
    local d
    d="$(_trjs w1ens1.ring)"
    mkdir -p "${d}"
    TAG=30 _dump "${d}/s.lammpstrj" 0 10 20 30 40
    _dump "${d}/r.lammpstrj" 30 40 50
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r.lammpstrj|m.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 0
    TAG=30 _dump "${T}/head" 0 10 20 30
    _dump "${T}/tail" 40 50
    cat "${T}/head" "${T}/tail" | cmp -s - "${d}/m.lammpstrj" ||
        fail "the merged dump is not frames 0 to 30 of the stopped and 40 on of the restart"
}

# Each fault is an error for its row, with no output and the inputs kept:
# T_r not in the stopped dump, a compressed input, an empty restart, and
# an existing output that is not this merge. An existing output that is
# this merge is kept.
test_merge_refusals() {
    _x_setup
    local d
    d="$(_trjs w1ens1.ring)"
    mkdir -p "${d}"
    _dump "${d}/s.lammpstrj" 0 10 20 30
    _dump "${d}/r35.lammpstrj" 35 45
    _dump "${d}/r20.lammpstrj" 20 30 40
    gzip -c "${d}/s.lammpstrj" >"${d}/sz.lammpstrj"
    : >"${d}/empty.lammpstrj"
    echo "someone else's" >"${d}/taken.lammpstrj"
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r35.lammpstrj|m1.lammpstrj" \
        "sp1|w1ens1.ring|sz.lammpstrj|r20.lammpstrj|m2.lammpstrj" \
        "sp1|w1ens1.ring|s.lammpstrj|empty.lammpstrj|m3.lammpstrj" \
        "sp1|w1ens1.ring|s.lammpstrj|r20.lammpstrj|taken.lammpstrj" \
        "sp1|w1ens1.ring|s.lammpstrj|r20.lammpstrj|good.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 1
    assert_missing "${d}/m1.lammpstrj"
    assert_missing "${d}/m2.lammpstrj"
    assert_missing "${d}/m3.lammpstrj"
    assert_content "${d}/taken.lammpstrj" "someone else's"
    assert_match "${T}/err" 'restart starts at 35, which is no timestep of the stopped dump'
    assert_match "${T}/err" 'a compressed dump'
    assert_match "${T}/err" 'empty'
    assert_match "${T}/err" 'taken\.lammpstrj exists and is not this merge'
    [[ "$(_timesteps "${d}/good.lammpstrj")" == "0 10 20 30 40" ]] || fail "the good row"
    [[ -z "$(find "${d}" -name '.*')" ]] || fail "a partial file is left"
    assert_match "${T}/out" '^Program finished with exit code 1 at: '
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r20.lammpstrj|good.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 0 "the same merge again"
    assert_match "${T}/out" $'^OK\t.*\tkept; '
}

# A malformed list, or a name with a slash, is refused before any write.
test_merge_list_refused() {
    _x_setup
    mkdir -p "$(_trjs w1ens1.ring)"
    _dump "$(_trjs w1ens1.ring)/s.lammpstrj" 0 10
    _dump "$(_trjs w1ens1.ring)/r.lammpstrj" 10 20
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r.lammpstrj|ok.lammpstrj" \
        "sp1|w1ens1.ring|s.lammpstrj|r.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 2 "four fields"
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r.lammpstrj|../out.lammpstrj"
    _x_merge --list "${T}/merge.tsv"
    assert_status 2 "a path"
    assert_missing "$(_trjs w1ens1.ring)/ok.lammpstrj"
    _x_merge --list "${T}/merge.tsv" --dry-run
    assert_status 2 "the dry run reads the list too"
    _merge_list "sp1|w1ens1.ring|s.lammpstrj|r.lammpstrj|ok.lammpstrj"
    _x_merge --list "${T}/merge.tsv" --dry-run
    assert_status 0
    assert_match "${T}/out" $'^DRY\tsp1\tw1ens1.ring\ts.lammpstrj \\+ r.lammpstrj -> ok.lammpstrj$'
    assert_missing "$(_trjs w1ens1.ring)/ok.lammpstrj"
}

# --- submit.sh ------------------------------------------------------------

# The merge job waits for the extraction (afterok); no account or address
# is passed; without a list only the extraction is submitted.
test_submit_chains_the_jobs() {
    _x_setup
    stub sbatch 'echo 4242'
    _merge_list "sp1|w1ens1.ring|s|r|m"
    run_script "${X}/submit.sh" mockstudy plain --root "${R}" --list "${T}/merge.tsv" --space sp1
    assert_status 0
    local calls
    calls="$(stub_calls sbatch)"
    [[ "$(wc -l <<<"${calls}")" -eq 2 ]] || fail "sbatch calls: ${calls}"
    grep -q 'extract.sh mockstudy plain --root .* --space sp1' <<<"$(sed -n 1p <<<"${calls}")" ||
        fail "the extract call: ${calls}"
    grep -q -- '--dependency=afterok:4242 .*merge.sh mockstudy plain --root .* --list ' <<<"$(sed -n 2p <<<"${calls}")" ||
        fail "the merge call: ${calls}"
    ! grep -qE -- '--account|-A |--mail' <<<"${calls}" || fail "an identity is passed"
    : >"${STUB_LOG}"
    run_script "${X}/submit.sh" mockstudy plain --root "${R}"
    assert_status 0
    [[ "$(stub_calls sbatch | wc -l)" -eq 1 ]] || fail "without a list: $(stub_calls sbatch)"
}

# With LAB_DRY_RUN=1 both commands are printed and nothing is submitted.
test_submit_dry_run() {
    _x_setup
    _merge_list "sp1|w1ens1.ring|s|r|m"
    LAB_DRY_RUN=1 run_script "${X}/submit.sh" mockstudy plain --root "${R}" --list "${T}/merge.tsv"
    assert_status 0
    assert_not_called sbatch
    assert_match "${T}/out" '^dry run: sbatch --parsable .*extract\.sh mockstudy plain'
    assert_match "${T}/out" '^dry run: sbatch --parsable --dependency=afterok:.*merge\.sh mockstudy plain'
    run_script "${X}/submit.sh" mockstudy plain --root "${R}" --only merge
    assert_status 2 "--only merge without a list"
}
