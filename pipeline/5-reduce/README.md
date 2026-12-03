# 5-reduce

Two jobs that reduce a study's probes to its `allInOne` tables, by
calling the study's driver: `analysis.sh` reduces each probe folder to
its `analysis` folders, and `all_in_one.sh` then gathers the spaces into
the study's tables. It reads `probes/` and writes `analysis/` and
`allInOne/`, the folders that `pipeline/README.md`, "Where a study's
data sits", describes, under a study's root.

Not run on a cluster yet, and not run with a driver yet: the stage is
tested with a stub in the driver's place, on made-up `probes/` trees
only (`pipeline/tests/test_reduce.sh`).

## Files

| File            | Does                                                                     |
| --------------- | ------------------------------------------------------------------------ |
| `submit.sh`     | submits `analysis.sh`, then `all_in_one.sh` once it has succeeded         |
| `analysis.sh`   | step 1, a job: one GNU parallel task per probe folder                     |
| `all_in_one.sh` | step 2, a job: one call that gathers every space into the `allInOne` tables |

| Job             | Requests                               |
| --------------- | -------------------------------------- |
| `analysis.sh`   | 1 task, 8 CPUs, 4G per CPU, 2 hours    |
| `all_in_one.sh` | 1 task, 1 CPU, 4G, 2 hours             |

These are a starting point, not measured. Where a scheduler charges a
core and 4 GB as one core equivalent, neither job is charged for memory
beyond its cores. After the first runs, compare each job's peak
memory with its request, `MaxRSS` and `ReqMem` in
`lab_job_state JOBID` (`pipeline/lib/common.sh`), and change the
requests to match.

Each job starts with the lab's begin block and ends with `Program
finished with exit code N at: <date>`: 0 when every folder or the
tables are done, 1 when a folder or the driver failed, 2 when the job
refused to start (a usage error, a missing setting, or a guard).

## Running it

On the cluster, from any folder, with the lab cloned at `LAB_DIR`:

```bash
bash "${LAB_DIR}/pipeline/5-reduce/analysis.sh" STUDY VARIANT --root ROOT --group bug --dry-run
bash "${LAB_DIR}/pipeline/5-reduce/all_in_one.sh" STUDY VARIANT --root ROOT --dry-run
bash "${LAB_DIR}/pipeline/5-reduce/submit.sh" STUDY VARIANT --root ROOT --group bug
```

- `ROOT` is the study's root, the folder that holds `probes/`. A root
  inside a git working tree is refused.
- `--group GROUP`, repeatable, limits step 1 to those groups; by
  default it reduces every probe folder.
- `--space SPACE`, repeatable, limits both steps to those spaces; a
  space with no probe folder is refused.
- `--only analysis` or `--only allInOne` submits one step. After a
  change that touches only the tables, `--only allInOne` rebuilds them
  without reducing a space again.
- `LAB_DRY_RUN=1 bash submit.sh ...` prints the two `sbatch` commands and
  submits nothing.
- The dry run of step 1 lists every probe folder it would reduce. The
  dry run of step 2 lists every space it would gather, and whether its
  `ens` folder exists yet. Neither calls the driver or writes anything.

**Only the `bug` group reduces for now.** The driver refuses the `all`
group's table until a density kernel for its local densities is chosen,
and a refused folder fails step 1, which keeps step 2 from starting.
Pass `--group bug` until then.

## Step 1: `analysis.sh`

**A task** is each folder `probes/<space>-<group>-probe/`, within the
filters. Any other folder in `probes/` is not reduced, and the job's
log counts them. The call of a task:

```text
python -m polyphys_lab.<study>.driver reduce-space --probe-dir <root>/probes/<space>-<group>-probe
```

The driver checks the folder and writes
`analysis/<space>-<group>-{wholeSim,ens,ensAvg}/`; its standard output
and error go to the job's standard error.

**A failed folder** does not stop the others. The job ends with code 1,
and SLURM then cancels step 2, which waits on it with
`--dependency=afterok` and `--kill-on-invalid-dep=yes`.

**Submitting the same command again** resumes the job: GNU parallel's
joblog, `analysis/reduce-<checksum>.joblog`, named for the list of
folders, skips the folders done and reduces a failed one again from its
start. A space is reduced in one call, so no space resumes from its
middle; the driver reuses the space's folders and writes each of its
files again.

**What it prints:** one line per folder on stdout, appended to
`analysis/reduce-index.tsv`, tab-separated:

```text
status  space  group  probe_folder
```

`status` is `OK` or `ERROR`.

## Step 2: `all_in_one.sh`

It reads the polymer group from the study's spec,
`polyphys_lab.<study>.spec`. The spaces are those given with `--space`,
else every space that has a probe folder of that group, the folders
step 1 reduces. They are passed to the driver by name:

```text
python -m polyphys_lab.<study>.driver all-in-one --out-root <root> --space <space> ...
```

The driver refuses a space whose `analysis/<space>-<group>-ens/` is
missing, and writes the tables in `allInOne/`. Today it builds one
table, `allInOne-<Study>-<group>-equilProps-whole.csv`; the stage calls
it once whatever tables it builds.

## What it needs

- `config/cluster.conf`. Its `LAB_PYTHON_MODULES`, when set, are loaded
  first, in their order; then its `LAB_PYTHON_ENV`, when set, is
  activated; otherwise the Python that is active is used. The
  environment has `polyphys_lab` installed.
- The study's driver, `polyphys_lab.<study>.driver`, and, for step 2,
  its spec, `polyphys_lab.<study>.spec`.
- GNU parallel, for step 1.

## What it never does

- It writes nothing outside `analysis/` and `allInOne/`, and changes
  nothing under `probes/`.
- It applies no data correction: the tables are what the driver builds.
- It deletes nothing.

## Tests

`pipeline/tests/test_reduce.sh`, on made-up `probes/` trees, with GNU
parallel replaced by a stub that runs the tasks one after another and
Python by a stub that prints a group for the spec and logs the driver's
calls:

- the call of each step, and which folders and spaces they take;
- the filters, a failed folder, and the joblog;
- the refusals and the dry runs, and what each step writes;
- `submit.sh`: the dependency, the kill flag, the shared `--space` list,
  `--only`, and its dry run.
