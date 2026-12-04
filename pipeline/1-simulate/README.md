# 1-simulate

Makes a variant's run folders from its inputs and its sweep, submits each
run with the resources of its size class, and says which runs completed.
It writes `simsAll/<space>-simsAll/<run>/`, the folders that
`pipeline/README.md`, "Where a study's data sits", describes, under a
study's root.

Not run on a cluster yet: the scripts are tested on a made-up study, with
stubs in place of `sbatch`, `srun`, `module`, `sacct`, and the study's
parser (`pipeline/tests/test_simulate.sh`). On a workstation, with a
LAMMPS newer than the runs' own, three generated run folders of the
studies ran to their end with shortened run lengths.

## Files

| File            | Does                                                                 |
| --------------- | -------------------------------------------------------------------- |
| `generate.sh`   | on a login node: makes the run folders                                |
| `submit.sh`     | on a login node: submits each run's jobs                              |
| `minimize.sh`   | a job, in a run folder: LAMMPS on `minimize_initial_config.lmp`       |
| `production.sh` | a job, in a run folder: LAMMPS on `input.lmp`                         |
| `check.sh`      | on a login node: one line per run, with its status; `2-restart` calls it |
| `sweep.sh`      | prints a variant's runs; the three scripts above the jobs read it     |
| `header.sh`     | prints the header of a run's copy of an input; `2-restart` calls it  |
| `resources.sh`  | prints the resources of a run's size class; `2-restart` calls it     |

The job scripts carry no `#SBATCH` line: `submit.sh` passes each job's
tasks, memory, and time from the variant's `study.conf`.

## Running it

On the cluster, from any folder, with the lab cloned at `LAB_DIR`:

```bash
bash "${LAB_DIR}/pipeline/1-simulate/generate.sh" STUDY VARIANT --root ROOT --dry-run
bash "${LAB_DIR}/pipeline/1-simulate/generate.sh" STUDY VARIANT --root ROOT
LAB_DRY_RUN=1 bash "${LAB_DIR}/pipeline/1-simulate/submit.sh" STUDY VARIANT --root ROOT
bash "${LAB_DIR}/pipeline/1-simulate/submit.sh" STUDY VARIANT --root ROOT --run 'GLOB'
bash "${LAB_DIR}/pipeline/1-simulate/check.sh" STUDY VARIANT --root ROOT --sacct
```

- `ROOT` is the study's root, a folder that exists. `generate.sh` makes
  `simsAll/` in it, and refuses a root inside a git working tree.
- `--run GLOB`, repeatable, limits a script to the runs whose name matches
  a pattern, such as `--run '*ens1.ring'`; by default it takes every run
  of the variant. A sweep of several hundred runs is submitted in
  batches this way, within the scheduler's limit on queued jobs.
- `generate.sh` needs the Python environment of `LAB_PYTHON_ENV`
  (`config/cluster.conf`), for the study's parser. The other scripts need
  no Python.

Each script prints one tab-separated line per run on stdout, and its
messages on stderr. It exits 0 when every run is done, 1 when one failed,
and 2 when it refused to start.

## The runs: `sweep.sh`

A variant's runs are the rows of `SWEEP` in its `study.conf`, each
repeated for the replicates of its `ens` range, `first-last`.

- **Columns.** The comment line that opens `SWEEP` names its columns. A
  row with another number of values is refused.
- **Names.** A run's name is the one the study's `runs/manifest.csv`
  gives it, column `run_name`: the manifest's rows of the variant, in
  their order, are the expanded sweep. The stage builds no name itself.
  It refuses a manifest with another number of rows for the variant, or
  with a row whose `ens` is not the replicate or whose `seed` is not
  `seed_group` plus the replicate.

## Step 1: `generate.sh`

For each run it makes `simsAll/<space>-simsAll/<run>/` with:

| File                          | Is                                                              |
| ----------------------------- | --------------------------------------------------------------- |
| `input.lmp`                   | the variant's `production.lmp` under the run's header           |
| `minimize_initial_config.lmp` | the variant's `minimize.lmp`, where it has one, under the header |
| the file `START_DATA` names   | a copy from the study's `lammps/start/`                         |
| `restarts/`                   | an empty folder                                                 |

A run whose `relax_steps` is `shared` reads a chain that is already
relaxed: its folder gets the file `RELAXED_DATA` names in place of the
start file, and no `minimize_initial_config.lmp`.

**The space** is the one the study's parser gives the run's name, as a
whole of the group of the study's spec.

**The header** is one LAMMPS `variable` line per column of the run's
row, in the columns' order, above the unchanged input. `header.sh`
prints it, for one run and one input of the variant:

- The variable has the column's name, with three exceptions: `m_big` is
  written as `mass2`, `ens` as `i` with the run's replicate, and
  `seed_group` as `randseed` with `seed_group` plus the replicate.
- A name that the input itself defines as an `index` variable is written
  as an `index` variable. LAMMPS skips an `index` definition of a name
  that exists, so the row's value replaces the input's default, and a
  value given with `-var` on the command line replaces both.
- Any other value is written as an `equal` variable when it is a number,
  and as a `string` variable when it is a word, such as `bin`. A value
  that is neither is an error for its run.

These three behaviors of LAMMPS (an `index` definition of an existing
name is skipped; an `equal` variable is redefined by a later `equal`
line; an `index` variable is not redefined as `equal`) were seen on a
workstation with a LAMMPS newer than the runs' own, not read from its
documentation.

**It never overwrites.** A run folder is written under a temporary name,
`.<run>.part.<pid>`, and renamed once whole. A folder that exists is
left as it is: when it holds the files above with the same bytes, the run
is `EXISTS`, whatever else a job has added to it; when one differs, the
run is an `ERROR`.

```text
status  space  run
```

`status` is `NEW`, `EXISTS`, `RESTARTED`, `ERROR`, or, in the dry run,
`DRY`. The dry run writes nothing under the root. A run is `RESTARTED`
when `2-restart` took it over: it has part folders, `<run>-incomplete`
and `<run>-restart<N>` or `<run>-continue<N>`, and no run folder, or
the run folder that `2-restart` put together from them, with the record
`assembled.tsv`. None is made, and that one is left as it is.

## Step 2: `submit.sh`

For each run folder it submits, with the folder as the job's working
folder:

1. `minimize.sh`, where the folder holds `minimize_initial_config.lmp`:
   one task, with the memory and time of `MINIMIZE_RESOURCES`; its
   output is `minimize-<jobid>.out`.
2. `production.sh`, on one node, with the tasks, memory per core, and
   time of the run's size class; its output is `slurm-<jobid>.out`.
   After a minimize job it carries `--dependency=afterok:<jobid>` and
   `--kill-on-invalid-dep=yes`: it starts only when the minimization
   succeeded, and is cancelled when it failed.

**The size class.** `resources.sh` prints its cores, memory per core,
and time for one run. A run's number of particles is the sum of the
columns that `PARTICLE_COLUMNS` names. A run whose name has a zero after
`CROWD_KEYWORD` takes `NOCROWD_RESOURCES`; any other run takes the first
row of `RESOURCES` whose `max_particles` is not below its number. A run
larger than every row is an error.

**Once per run.** After a submission the run folder holds `jobs.tsv`,
one line per job: `minimize` or `production`, the job id, and the time.
A folder with a `jobs.tsv`, a `slurm-*.out`, or a `minimize-*.out` is
listed as `SKIP` and not submitted again: a run that stopped is
`2-restart`'s. So is a run that `2-restart` took over, with or without
the run folder put together from its parts.

No account and no address is passed (`lab_sbatch` refuses both). With
`LAB_DRY_RUN=1` the `sbatch` commands go to stderr, and nothing is
submitted or written.

```text
status  run  minimize job  production job  cores  memory per core  time
```

`status` is `SUBMITTED`, `SKIP`, `ERROR`, or `DRY`. When a run's
submission fails, the other runs are still submitted.

## The jobs

Each job starts with the lab's begin block and ends with `Program
finished with exit code N at: <date>`, where N is LAMMPS's own exit
code, or 2 when the job refused to start. Each loads the variant's
`MODULES`, and only those, after `module --force purge`, and lists them.

| Job             | Runs                                                                              | LAMMPS's output                      |
| --------------- | --------------------------------------------------------------------------------- | ------------------------------------ |
| `minimize.sh`   | `srun --label --ntasks=1 lmp -in minimize_initial_config.lmp -log log.minimize_initial_config` | `minimize_initial_config-output.txt` |
| `production.sh` | `srun --label lmp -in input.lmp -log log.lammps`                                  | `output.txt`                         |

With `--label`, each line of the output starts with the number of the
task that wrote it. The job's errors are kept in `minimize.stderr` or
`production.stderr`, and after a failure the job's output holds the
lines of the log and of that file that say why.

## Step 3: `check.sh`

It reads the run folders and changes nothing.

```text
status  space  run  production job  reason
```

| Status          | Means                                                                                     |
| --------------- | ----------------------------------------------------------------------------------------- |
| `COMPLETE`      | the job line of `slurm-<jobid>.out` gives exit code 0, **and** `log.lammps` ends with LAMMPS's `Total wall time:` line; or the run folder holds an assembly record |
| `FAILED`        | a job line with another code; code 0 without that end of the log; a minimize job whose job line gives another code; or, with `--sacct`, a job with no job line that SLURM ended |
| `UNFINISHED`    | submitted, with no job line yet: the job is pending or running, or it ended without one    |
| `NOT_SUBMITTED` | the run has no folder, or its folder has no record of a submission                        |
| `AMBIGUOUS`     | more than one `slurm-*.out` in the folder, more than one folder of the run under `simsAll/`, or part folders that cannot be read |
| `LEGACY`        | a job line without the lab's begin block, whose code says nothing                         |

- A run that `2-restart` took over has no run folder, and has the
  status of its newest part: its last continuation,
  `<run>-continue<N>`, else its last restart, `<run>-restart<N>`, else
  `<run>-incomplete`; the reason ends with the part's name. Part folders
  that are not one first part, its restarts, and its continuations, each
  numbered from 1, or that sit beside a run folder without an assembly
  record, are `AMBIGUOUS`.
- A run folder that `2-restart`'s `assemble.sh` put together holds the
  record `assembled.tsv`. Such a run is `COMPLETE`, with the reason
  `assembled from <n> parts`, whether the parts are still beside it or
  not: `assemble.sh` makes the folder only once the newest part ran to
  its end. An `assembled.tsv` that is not a record makes the run
  `AMBIGUOUS`.
- A run is never counted as complete because a file is missing or
  cannot be read: every run of the variant has a line, and each case
  that is not `COMPLETE` gives its reason.
- A job that a node failure or a kill ends writes no job line. With
  `--sacct`, such a job, and a job with a failed job line, is looked up
  in SLURM's accounting by its id, from the name of its output: a state
  other than pending or running makes the run `FAILED`, and the state
  (such as `TIMEOUT`, `OUT_OF_MEMORY`, or `NODE_FAIL`) is in the reason.
  `lab_job_state JOBID` (`pipeline/lib/README.md`) prints the whole
  record.
- stderr ends with the number of runs of each status.
- It exits 0 when the report is written, whatever the statuses, and 2
  when it refused to start.

## What it never does

- It overwrites, edits, or deletes no file of a run folder; it deletes
  only its own temporary folder of a run it could not finish making.
- It resubmits nothing, cancels nothing, and moves no run folder.
- It changes no input: a run's `input.lmp` is the variant's
  `production.lmp`, whole, under the header.

## Tests

`pipeline/tests/test_simulate.sh`, on a made-up study of three runs:

- `sweep.sh`: the expansion; a manifest that differs; a malformed table;
- `generate.sh`: the run folder and its header, byte for byte; the
  `index` rule; the shared relaxed chain; no overwrite; the dry run;
  `--run`; the refusals; a value that is no number or word;
- `submit.sh`: the jobs, their order, their resources, and the record;
  a submitted run skipped; the dry run; a failed `sbatch`; the refusals;
- the job scripts: the modules, the LAMMPS command, and the exit code;
- `check.sh`: each status; the accounting; that it changes nothing.

`pipeline/tests/test_restart.sh` tests what the stage does with a run
that `2-restart` took over.
