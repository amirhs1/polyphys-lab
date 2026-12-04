# 3-extract

Copies the logs and the trajectories of finished runs into `logs/` and
`trjs/`, with the dumps decompressed, and merges a restarted run's
segments. It reads and writes the folders that `pipeline/README.md`,
"Where a study's data sits", describes, under a study's root.

Not run on a cluster yet: the scripts are tested on made-up run folders
and run tars only (`pipeline/tests/test_extract.sh`).

## Files

| File         | Does                                                                     |
| ------------ | ------------------------------------------------------------------------ |
| `submit.sh`  | submits `extract.sh`, then `merge.sh` once it has succeeded              |
| `extract.sh` | step 1, a job: every run's logs, dumps, and data file, one task per run  |
| `merge.sh`   | step 2, a job: a stopped run's dump merged with its restart's, per row   |

Each job requests 1 task, 16 CPUs, 1G per CPU, and 1 day. Each starts
with the lab's begin block and ends with `Program finished with exit code
N at: <date>`: 0 when every run or row is done, 1 when one failed, 2 when
the stage refused to start (a usage error, a missing setting, or a
guard).

## Running it

On the cluster, from any folder, with the lab cloned at `LAB_DIR`:

```bash
bash "${LAB_DIR}/pipeline/3-extract/extract.sh" STUDY VARIANT --root ROOT --dry-run
bash "${LAB_DIR}/pipeline/3-extract/submit.sh" STUDY VARIANT --root ROOT
bash "${LAB_DIR}/pipeline/3-extract/submit.sh" STUDY VARIANT --root ROOT --list merge.tsv
```

- `ROOT` is the study's root, the folder that holds `simsAll/`. A root
  inside a git working tree is refused.
- `--space SPACE`, repeatable, limits step 1 to those spaces; by default
  it reads every `simsAll/<space>-simsAll/`.
- `--member GLOB`, repeatable, replaces the dump pattern (`*.lammpstrj`)
  for a study whose dumps are named otherwise. A glob is a file name, with
  no `/`.
- `--list FILE` is the merge list of step 2; without it only step 1 is
  submitted. `--only extract` or `--only merge` submits one step.
- `LAB_DRY_RUN=1 bash submit.sh ...` prints the two `sbatch` commands and
  submits nothing.
- The dry run of step 1 lists every run and where it would write, and
  every folder or tar it skips. It opens no tar and writes nothing.

Submitting the same command again resumes step 1: GNU parallel's joblog,
`trjs/extract-<checksum>.joblog`, named for the list of runs, skips the
runs done and redoes the ones that failed.

## Step 1: `extract.sh`

**What is a run.** Each folder or tar in `simsAll/<space>-simsAll/` whose
name, without `.tar` or `.tar.gz`, holds no `_` and no `-`: a run folder,
`<run>/`, or a run tar, `<run>.tar` or `<run>.tar.gz`. A part of a
restarted or continued run is never read, and is listed as `SKIP`:

- a part folder that `2-restart` made, `<run>-incomplete` or
  `<run>-restart<N>`. Its files are not in the run's own folder until
  `2-restart`'s `assemble.sh` has made `<run>/` from the parts; before
  that, the run has no line and nothing in `trjs/`;
- a part of an older archive, `<run>_incomplete`, `<run>_res`,
  `<run>_restart2nd`, `<run>_continue`, and the like, whose files are in
  the run's own folder or tar already.

A file that is no folder or tar is not read. A run with both a folder
and a tar is refused.

**What it takes from a run,** by file name, wherever it sits in the run
except under `restarts/`:

| File                                         | Written as                                      |
| -------------------------------------------- | ----------------------------------------------- |
| a dump, `*.lammpstrj` or `*.lammpstrj.gz`    | `trjs/<space>-trjs/<run>/<name>`, decompressed |
| `<run>.all.original.data`, else `<run>.all.data` | `trjs/<space>-trjs/<run>/<run>.all.data`   |
| `log.lammps`                                 | `logs/<space>-logs/<run>.log`                   |
| `<run>.<part>.log`, such as `<run>.restart.log` | `logs/<space>-logs/<run>.<part>.log`        |

Each of these may also be gzipped; it is then decompressed.

- A dump whose name holds a part word, starting a dot-separated part
  (`incomplete`, `res`, `restart`, `cont`, `continue`, `missing`), is
  left: `<run>.bug.incomplete.lammpstrj` and
  `<whole>.j21.ring.all.continue.lammpstrj.gz` are parts of a merged run,
  not its dumps. The index counts them.
- `<run>.all.original.data` is the data file LAMMPS wrote, kept by the
  old pipeline before it edited `<run>.all.data`; when a run has it, it
  is the one taken, and the index says so.
- No other file is taken: no restart file, input, SLURM output, or fake
  data file of a subsystem.
- From a tar, only these members are extracted, with one `tar -xf` and
  member patterns, into a folder under the job's node-local folder; the
  folder is removed when the run ends. A tar is never unpacked whole, and
  nothing is written into `simsAll/`.

**How it writes.** Each file is written to a temporary name,
`.<name>.part.<pid>`, beside its final name, and renamed once complete,
so a job killed mid-write leaves no file under a final name. A file that
exists is never overwritten: one with the same bytes is kept, and one
that differs is an error for its run and is left as it is.

**What it checks, and never fixes.** In each dump it took, the timesteps
increase; across a whole's segments, `j` runs from 1 with no gap, and
each segment starts at or after the end of the one before. A problem is
written in the index's `checks` column; the run's status stays `OK`.

**What it prints.** One line per run on stdout, appended to
`trjs/extract-index.tsv`, tab-separated:

```text
status  files  part_dumps_left  checks  space  source
```

`status` is `OK`, `NONE` (nothing to take), `ERROR`, or `SKIP` (a part
of a run). A run's error is on stderr.

## Step 2: `merge.sh`

Step 2 is for a run that stopped and was restarted, when its dumps reach
`trjs/` in two parts. An archived run needs none, and neither does a run
that `2-restart`'s `assemble.sh` put together: its run folder already
holds the merged dumps, merged by the same rule
(`lab_merge_dumps`, `pipeline/lib/README.md`). The merge list says what to merge; each row, in
`trjs/<space>-trjs/<run>/`:

```text
<space>  <run>  <stopped dump>  <restart dump>  <output dump>
```

tab-separated, with blank lines and lines starting with `#` skipped. Each
field is a name, with no `/`. A malformed list is refused before any
write.

**The rule.** T_r is the timestep of the restart dump's first frame. The
output holds the stopped dump's frames up to and including T_r, then the
restart's frames after its first. A timestep is read only on the line
after `ITEM: TIMESTEP`, never on any other line.

A row is an error, with no output, when T_r is no timestep of the stopped
dump, a dump is compressed or empty, a dump does not start with
`ITEM: TIMESTEP`, the timesteps of a dump or of the output do not
increase, or the output would replace an input. An existing output is
kept when the merge gives the same bytes, and is an error otherwise. The
inputs are never changed, and no log is changed or merged.

One line per row on stdout, appended to `trjs/merge-index.tsv`: status,
space, run, output, and the frames kept from the stopped dump, dropped
from it, and taken from the restart.

## What it never does

- It unpacks, copies, or moves no tar whole, and changes, renames, or
  deletes nothing in `simsAll/`.
- It deletes nothing but its own folder under the node-local folder and
  the temporary file of a failed write.
- It edits no file in place, changes no log, and writes no data file of
  its own.

## Tests

`pipeline/tests/test_extract.sh`, on made-up run folders and tars, with
GNU parallel replaced by a stub that runs the tasks one after another:

- step 1: a run folder and run tars give the same files, decompressed;
  part folders, tars, and dumps are skipped; the original data file is
  preferred; `--member`; `simsAll/` unchanged; no overwrite; a corrupt
  `.gz` and a killed write; a run with nothing to take; a name taken
  twice; the checks; the refusals; the dry run;
- step 2: the rule, byte for byte; a timestep inside an atom line; each
  refusal; a malformed list; the dry run;
- `submit.sh`: the dependency, no account or address, and its dry run.
