# 2-restart

Restarts the runs of a variant that stopped before their end. For each one
it makes a restart folder beside the stopped run, from the variant's
`restart.lmp` and the run's latest usable restart file, and submits it.
It also continues a run that finished: for each run it is given, it
makes a continuation folder that adds production loops, from the
variant's `continue.lmp` and the restart file written at the run's end.
Once the last restart of a run ran to its end, it puts the run's parts
together into the run folder. It works in `simsAll/<space>-simsAll/`,
the folders that `pipeline/README.md`, "Where a study's data sits",
describes.

Not run on a cluster yet: the scripts are tested on a made-up study, with
stubs in place of `sbatch`, `sacct`, and the study's parser
(`pipeline/tests/test_restart.sh`). On a workstation, with a LAMMPS newer
than the runs' own and a copy of one variant's inputs with shortened run
lengths, one run was stopped by hand after its third production loop
began, and the restart folder that `prepare.sh` made for it ran from the
start of that loop to the run's last step. `assemble.sh` was run on
made-up part folders only, never on a run's own. With the run lengths
shortened on the command line, one run without crowders ran to its end,
at step 24000, and the continuation folder that `continue.sh` made for
it ran two more loops, from step 24000 to step 44000.

## Files

| File          | Does                                                                   |
| ------------- | ---------------------------------------------------------------------- |
| `prepare.sh`  | on a login node: makes the restart folder of each stopped run          |
| `continue.sh` | on a login node: makes the continuation folder of each named run that finished |
| `submit.sh`   | on a login node: submits the job of each restart or continuation folder, or, with `--assemble`, `assemble.sh` |
| `assemble.sh` | a job: makes the run folder of each restarted run that ran to its end  |

The job of a restart or a continuation is `1-simulate`'s
`production.sh`: its folder holds its input as `input.lmp`, as a run
folder does. The stage also calls `1-simulate`'s `check.sh`,
`sweep.sh`, `header.sh`, and `resources.sh`. `assemble.sh` requests 1
task, 1 CPU, 1G, and 1 day.

## The folders

```text
simsAll/<space>-simsAll/
├── <run>-incomplete/   the run's first part: the run folder, renamed, with every file as it was
├── <run>-restart1/     the first restart
├── <run>-restart2/     a second one, when the first stopped too
├── <run>-continue1/    a continuation, once the part before it finished
└── <run>/              the run, put together from its parts once the last restart ran to its end
```

- The first part is `<run>-incomplete` whether the run stopped or
  finished: it is not the whole run while a part follows it.
- A run's restarts come before its continuations: a continuation that
  stopped is not restarted by this stage.
- A run that is restarted or continued has no folder `<run>/` until
  `assemble.sh` makes it: `3-extract` reads no part folder, so a run
  whose parts are not put together yet is absent from `trjs/`, not half
  there.
- `assemble.sh` puts no continuation together: it lists a run with a
  continuation folder as `SKIP`, and `continue.sh` continues no run that
  `assemble.sh` put together.
- `1-simulate`'s `generate.sh` makes no new folder for such a run, and
  its `submit.sh` skips it, before and after its parts are put
  together.

## Running it

On the cluster, from any folder, with the lab cloned at `LAB_DIR`:

```bash
bash "${LAB_DIR}/pipeline/2-restart/prepare.sh" STUDY VARIANT --root ROOT --dry-run
bash "${LAB_DIR}/pipeline/2-restart/prepare.sh" STUDY VARIANT --root ROOT
LAB_DRY_RUN=1 bash "${LAB_DIR}/pipeline/2-restart/submit.sh" STUDY VARIANT --root ROOT
bash "${LAB_DIR}/pipeline/2-restart/submit.sh" STUDY VARIANT --root ROOT
bash "${LAB_DIR}/pipeline/1-simulate/check.sh" STUDY VARIANT --root ROOT --sacct
bash "${LAB_DIR}/pipeline/2-restart/assemble.sh" STUDY VARIANT --root ROOT --dry-run
bash "${LAB_DIR}/pipeline/2-restart/submit.sh" STUDY VARIANT --root ROOT --assemble
```

- `ROOT` is the study's root, and `--run GLOB`, repeatable, limits a
  script to the runs whose name matches a pattern, as in `1-simulate`.
- The variant needs a `restart.lmp` beside its `production.lmp`, and its
  `study.conf` the setting `EQUILIBRATION_STEPS`; without either,
  `prepare.sh` refuses.
- A restart that stops too is restarted the same way: run the two
  scripts again.
- The last two lines are for the runs whose newest restart `check.sh`
  gives as `COMPLETE`: the dry run of `assemble.sh`, on a login node,
  then its job.

To continue runs that finished, `continue.sh` takes the place of
`prepare.sh`:

```bash
bash "${LAB_DIR}/pipeline/2-restart/continue.sh" STUDY VARIANT --root ROOT --run GLOB --loops N --dry-run
bash "${LAB_DIR}/pipeline/2-restart/continue.sh" STUDY VARIANT --root ROOT --run GLOB --loops N
```

- `--run GLOB`, repeatable, and `--loops N` are required: no run is
  continued unless it is named, and by a stated number of loops.
- The variant needs a `continue.lmp` beside its `production.lmp`;
  without one, `continue.sh` refuses.
- `submit.sh` and `check.sh` are then run as for a restart.

Each script prints one tab-separated line per run on stdout, and its
messages on stderr. It exits 0 when every run is done, 1 when one had an
error, and 2 when it refused to start.

## Step 1: `prepare.sh`

**Which runs.** It asks `1-simulate`'s `check.sh --sacct`, and takes the
runs whose status is `FAILED`: a job that ended, by its job line or by
SLURM's accounting, without completing. Every other run is listed as
`SKIP` with its status and reason, and left alone; a job that is pending
or running is `UNFINISHED`, and is never restarted.

**The production timeline** is read from the stopped run's own
`input.lmp`:

- production starts at step S, the sum of the variables that
  `EQUILIBRATION_STEPS` names;
- it has `n_loops` loops of `loop_steps` steps, so loop m + 1 starts at
  step S + m × `loop_steps`.

Each is the whole number of the input's first `index` or `equal`
definition of that variable. An input that does not give them, or that
gives another `loop_steps` than `restart.lmp` sets, is an error for its
run.

**The restart file** is `restarts/restart.<i>.<step>` of replicate `i`:
the latest one whose step is the start of a production loop that is
still to run, in the newest part that has one. The loop that was
interrupted is run again whole.

- A file inside a loop, an empty file, and a file at the run's last step
  are not taken.
- A restart that wrote no such file is restarted from the part before
  it.
- A failed run with no such file in any part is `NOT_RESTARTABLE`, and
  nothing is made or renamed: a run whose minimize job failed, or that
  stopped before its first loop wrote a restart file.
- The stage cannot tell a restart file that LAMMPS did not finish
  writing from a whole one; LAMMPS refuses such a file when the restart
  job reads it.

**The restart folder** `<run>-restart<N>` holds an empty `restarts/` and
`input.lmp`: the variant's `restart.lmp`, whole, under these lines.

| Line                                    | Is                                                        |
| --------------------------------------- | --------------------------------------------------------- |
| `variable restart_file string <path>`   | the restart file, by its path from the restart folder     |
| `variable nloop equal <n>`              | the production loops left, `n_loops` − m                  |
| `variable last_loop_steps equal <n>`    | `loop_steps`: the run ends on the step where it would have |
| the run's header                        | what `1-simulate`'s `header.sh` writes for `restart.lmp`  |

The restart file is not copied: the path points into the part that wrote
it, `../<run>-incomplete/restarts/` or `../<run>-restart<k>/restarts/`.

**What it changes.** Before the first restart folder of a run is put in
place, the stopped run's folder `<run>` is renamed `<run>-incomplete`;
no file in it is changed. The restart folder is written under a
temporary name, `.<run>-restart<N>.part.<pid>`, and renamed once whole.
Nothing is overwritten.

```text
status  space  run  restart folder  restart file  loops left  reason
```

`status` is `NEW`, `NOT_RESTARTABLE`, `SKIP`, `ERROR`, or, in the dry
run, `DRY`. The dry run writes and renames nothing under the root.

## Continuing a finished run: `continue.sh`

**Which runs.** It asks `1-simulate`'s `check.sh` about the runs that
`--run` names, and takes those whose status is `COMPLETE`. Every other
one is listed as `SKIP` with its status and reason, and left alone.

**The restart file** is `restart_after.i<i>` of replicate `i`, which the
input writes after its last loop, in the run's newest part: the run
folder, or, of a run with part folders, its last continuation, else its
last restart. A complete run whose newest part has no such file, or an
empty one, is `NOT_CONTINUABLE`, and nothing is made or renamed; so is a
run whose run folder `assemble.sh` put together.

**The loops.** The continuation runs `--loops` loops of `loop_steps`
steps, the length that `continue.lmp` sets. The `input.lmp` of the run's
first part must give the same `loop_steps`; one that gives another, or
none, is an error for its run.

**The continuation folder** `<run>-continue<N>` holds an empty
`restarts/` and `input.lmp`: the variant's `continue.lmp`, whole, under
these lines.

| Line                                  | Is                                                        |
| ------------------------------------- | --------------------------------------------------------- |
| `variable restart_file string <path>` | the restart file, by its path from the continuation folder |
| `variable nloop equal <n>`            | the production loops to add, `--loops`                    |
| the run's header                      | what `1-simulate`'s `header.sh` writes for `continue.lmp` |

The restart file is not copied: the path points into the part that wrote
it, `../<run>-incomplete/` or `../<run>-restart<k>/` or
`../<run>-continue<k>/`.

**What it changes.** Before the first continuation folder of a run that
has a run folder is put in place, the folder `<run>` is renamed
`<run>-incomplete`; no file in it is changed. The continuation folder is
written under a temporary name, `.<run>-continue<N>.part.<pid>`, and
renamed once whole. Nothing is overwritten.

```text
status  space  run  continuation folder  restart file  loops added  reason
```

`status` is `NEW`, `NOT_CONTINUABLE`, `SKIP`, `ERROR`, or, in the dry
run, `DRY`. The dry run writes and renames nothing under the root.

## Step 2: `submit.sh`

For each run with a folder `<run>-incomplete`, it submits the newest
part folder, the last continuation or else the last restart, when that
folder has no job yet: `production.sh`, on one node, with the folder as
the job's working folder, the folder's name as the job's, and the output
`slurm-<jobid>.out`.

**Cores and memory** are those of the run's size class
(`1-simulate`'s `resources.sh`).

**The time** is estimated from the job whose restart file the folder
reads, the one that stopped or, for a continuation, the one that
finished:

1. the speed is the mean of the timesteps per second on the
   `Performance` lines of that job's `log.lammps`, without the first
   line;
2. the steps to run are (`nloop` − 1) × `loop_steps` + `last_loop_steps`
   for a restart and `nloop` × `loop_steps` for a continuation, from
   the folder's `input.lmp`;
3. the time is the steps to run over the speed, times a margin, 1.30
   unless `--margin FACTOR` gives another, in whole minutes, a part of a
   minute counted as one.

The estimate is used when it is below the size class's time. Otherwise,
and when the log has fewer than two `Performance` lines, the time is the
size class's. The last column of the report says which: `estimate` or
`size class`.

**Once per part.** After a submission the part folder holds `jobs.tsv`,
as a run folder does. A folder with a `jobs.tsv` or a `slurm-*.out` is
listed as `SKIP`. A run without part folders has no line.

No account and no address is passed (`lab_sbatch` refuses both). With
`LAB_DRY_RUN=1` the `sbatch` commands go to stderr, and nothing is
submitted or written.

```text
status  run  part folder  job  cores  memory per core  time  time from
```

`status` is `SUBMITTED`, `SKIP`, `ERROR`, or `DRY`. When a run's
submission fails, the other runs are still submitted.

## Checking a restart or a continuation

`1-simulate`'s `check.sh` gives a restarted or continued run the status
of its newest part, by the same rule as a run folder, and names the part
in the reason. So a restart that ran to its end makes its run
`COMPLETE`, and one that stopped makes it `FAILED`, for `prepare.sh` to
take again. A continuation that ran to its end makes its run `COMPLETE`,
for `continue.sh` to take again when it is named. One that stopped makes
it `FAILED`, and `prepare.sh` lists it as `NOT_RESTARTABLE`: its loops
are not those of the stopped run's timeline.

## Step 3: `assemble.sh`

**Which runs.** It asks `1-simulate`'s `check.sh`, and takes the runs
that have a folder `<run>-incomplete` and whose status is `COMPLETE`:
the newest restart ran to its end. Every other run is listed as `SKIP`
with the reason, and left alone.

**Which part gives a loop.** The stopped run starts at loop 1. A restart
starts at loop m + 1, where m is `n_loops`, from the stopped run's
`input.lmp`, less the `nloop` of the restart's own `input.lmp`. Loop j
is taken from the newest part that starts at or before it: a later part
ran every loop from its own first one again, so the loop that was
interrupted, and any after it, is dropped from the part that stopped.

**What `<run>/` holds.** Only the files below; no input, restart file,
or SLURM output.

| File                                   | Is                                                                       |
| -------------------------------------- | ------------------------------------------------------------------------ |
| a segment, `<whole>.j<NN>.<rest>`      | a hard link to the dump of loop j in the part that gives it              |
| a dump with no `.j<k>.` in its name    | the dumps of the parts that give a loop, merged, oldest first            |
| `<run>.all.data`                       | a hard link to the newest part's                                         |
| `<run>.incomplete.log`, `<run>.restart<N>.log` | a hard link to each part's `log.lammps`                          |
| `assembled.tsv`                        | the record: one line per file and part it comes from                     |

- **Names.** A restart's dumps hold `.restart` before `.lammpstrj`, and
  its segments are numbered from 1: `<whole>.j<k>.<rest>.restart.lammpstrj.gz`
  of a restart that starts at loop m + 1 is the whole's segment m + k.
  `NN` is padded with zeros to the width of `n_loops`, as LAMMPS pads a
  loop variable, whatever the width of the restart's own numbers. A dump
  of a restart folder without `.restart` in its name is not read.
- **The merge** is `lab_merge_dumps` (`pipeline/lib/README.md`), the rule
  of `3-extract`'s `merge.sh`: the frames up to and including the first
  timestep of the next part, then that part's frames after its first.
  When one part gives every loop, its dump is linked, not merged. A
  compressed dump is not merged: it is an error for its run.
- **Logs.** No log is written, merged, or changed, and `<run>/` holds
  no `log.lammps`: `3-extract` copies each part's log to `logs/` under
  its name here, and no `<run>.log`. A part that gives no loop gives its
  log and nothing else.
- **A hard link** is a second name for the same file: it takes no room,
  and needs the parts and `<run>/` in one file system, which they are.
  A link is not a copy: changing the file under one name changes it
  under the other.

**How it writes.** The folder is made under a temporary name,
`.<run>.part.<pid>`, and renamed once whole. A run folder that exists is
never changed: when it holds this assembly's record and files it is
`KEPT`, and otherwise it is an `ERROR`. A run is an `ERROR`, with no
folder made, when a part does not hold the dump of a loop it gives, a
part's `input.lmp` does not give its loops, or a merge fails. A job that
is killed can leave its temporary folder behind; it is no run folder,
and no stage reads it.

**The parts stay.** `assemble.sh` changes and removes nothing in a part
folder. `check.sh` gives an assembled run as `COMPLETE`, from the
record, with or without the parts beside it.

```text
status  space  run  files  parts  reason
```

`status` is `NEW`, `KEPT`, `SKIP`, `ERROR`, or, in the dry run, `DRY`;
`files` counts the files of `<run>/` without the record. The dry run
writes nothing under the root. `submit.sh --assemble` submits the job
with the same `--run` patterns, prints its id, and with `LAB_DRY_RUN=1`
only prints the `sbatch` command on stderr. The job's output is
`assemble-<jobid>.out`, in the folder it is submitted from.

## What it never does

- It changes no file of a stopped or finished run or of a restart,
  copies no restart file or dump, and deletes nothing but its own
  temporary folder of a part or a run folder it could not finish making.
- It continues no run that is not named, and none that `check.sh` does
  not give as complete.
- It restarts no run whose job SLURM does not report as ended, and
  cancels nothing.
- It writes no log, and changes none: each part keeps its own
  `log.lammps`.
- It overwrites no run folder, and assembles no run whose newest part
  did not run to its end.
- It changes no input: a part's `input.lmp` is the variant's
  `restart.lmp` or `continue.lmp`, whole, under its header.

## Tests

`pipeline/tests/test_restart.sh`, on a made-up study of three runs:

- `prepare.sh`: the restart folder, byte for byte, and the rename; the
  choice of the restart file; the runs it leaves; the accounting; the
  dry run; a second and a third restart; the timeline it needs; the
  refusals; that it leaves a continuation that stopped;
- `continue.sh`: the continuation folder, byte for byte, and the rename;
  the runs it leaves; the dry run; a second continuation, and one of a
  restarted run; the loop length it needs; the refusals;
- `1-simulate` on a restarted run: `check.sh` on the newest part, and on
  part folders it cannot read; `generate.sh` and `submit.sh`; `check.sh`
  on a continued run;
- `assemble.sh`: the run folder, its links, its merged dump, and its
  record, byte for byte, with the parts unchanged; two restarts; a part
  that gives no loop; the padding; the runs it leaves, a continued run
  among them; the dry run; the errors; no overwrite; the refusals;
- the other stages on an assembled run: `check.sh`, with and without
  the parts; `generate.sh`, both `submit.sh`, `prepare.sh`, and
  `continue.sh`; `3-extract`'s `extract.sh`;
- `submit.sh`: the job, its resources, and the record; the estimate, its
  margin, and its cap; the forms of a time limit; the stopped job it
  reads; a failed `sbatch`; the refusals; `--assemble`; a
  continuation's job, its time, and its record.
