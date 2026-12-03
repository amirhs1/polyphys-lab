# 4-probe

One job that probes every dump of one group of a study, in parallel over
the dumps, by calling the study's driver once per dump. It reads
`trjs/` and writes `probes/`, the folders that `pipeline/README.md`,
"Where a study's data sits", describes, under a study's root.

Not run on a cluster yet, and not run with a driver yet: no study has a
driver, so the stage is tested with a stub in the driver's place, on
made-up `trjs/` trees only (`pipeline/tests/test_probe.sh`).

## Files

| File        | Does                                               |
| ----------- | -------------------------------------------------- |
| `submit.sh` | submits `probe.sh` for one group                   |
| `probe.sh`  | the job: one GNU parallel task per dump of a group |

The job requests 1 task, 32 CPUs, 3G per CPU, and 3 days. It starts with
the lab's begin block and ends with `Program finished with exit code N at:
<date>`: 0 when every dump is probed, 1 when a dump or a run failed, 2
when the stage refused to start (a usage error, a missing setting, or a
guard).

## Running it

On the cluster, from any folder, with the lab cloned at `LAB_DIR`:

```bash
bash "${LAB_DIR}/pipeline/4-probe/probe.sh" STUDY VARIANT --root ROOT --group GROUP --dry-run
bash "${LAB_DIR}/pipeline/4-probe/submit.sh" STUDY VARIANT --root ROOT --group GROUP
```

- `ROOT` is the study's root, the folder that holds `trjs/`. A root
  inside a git working tree is refused.
- `GROUP` is one group of the study's spec, such as `bug` or `all`; a
  study with two groups gets two jobs.
- `--space SPACE`, repeatable, limits the job to those spaces; by default
  it reads every `trjs/<space>-trjs/`.
- `LAB_DRY_RUN=1 bash submit.sh ...` prints the `sbatch` command and
  submits nothing.
- The dry run lists every dump with the name the driver takes and whether
  its last frame is dropped, and every run without a task. It calls no
  driver and writes nothing.

Submitting the same command again resumes the job: GNU parallel's joblog,
`probes/probe-<group>-<checksum>.joblog`, named for the list of dumps,
skips the dumps done and redoes the ones that failed.

## What it needs

- `config/cluster.conf`. Its `LAB_PYTHON_MODULES`, when set, are loaded
  first, in their order; then its `LAB_PYTHON_ENV`, when set, is
  activated; otherwise the Python that is active is used. The
  environment has `polyphys_lab` installed.
- The study's spec, `polyphys_lab.<study>.spec`, for its topology, and the
  study's driver, `polyphys_lab.<study>.driver`.
- GNU parallel.

## What is a task

**A run** is each folder `trjs/<space>-trjs/<run>/` whose name holds no
`_` and no `-`. Its dumps of the group are:

| Dump                                          | Tasks           | Name the driver takes |
| --------------------------------------------- | --------------- | --------------------- |
| `<run>.<group>.lammpstrj`                     | one             | `<whole>`             |
| `<whole>.j<N>[.<topology>].<group>.lammpstrj` | one per segment | `<whole>.j<N>`        |

`<whole>` is the run's name without the topology of the study's spec. The
stage reads the topology from the spec, once, and cuts a name only at
that word, so a study whose files carry no topology is probed under the
same names.

A run is an error, with no task, when a dump of the group is compressed,
when it has both a whole dump and segments, or when `<run>.all.data` is
missing. A run with no dump of the group is `NONE`. Any other file of the
group in a run's folder is not probed, and the job's log counts them.

**The call** of a task:

```text
python -m polyphys_lab.<study>.driver probe --dump <dump> --topology <data file>
    --whole <name> --group <group> --out-root <root> [--drop-last-frame]
```

- `--drop-last-frame` is passed for every segment of a run but the one
  with the highest `j`, in the order of `j` as a number: a segment ends on
  the frame that the next one starts with. It is never passed for a whole
  dump or for a run of one segment.
- `--topology` is the run's own `<run>.all.data`.
- The driver writes `probes/<space>-<group>-probe/<name>/` itself; its
  standard output and error go to the job's standard error.

## The crowder-free run's data file

When the driver ends with an error that says a check of the data file
failed, the task calls it once more with the data file of the
crowder-free run: the one other run in the same `trjs/<space>-trjs/`
whose crowder count is 0, whose replicate is the task's, and that has its
data file. Its other values, such as the box size, may differ.

The stage finds it with two lines of the variant's `study.conf`:

```bash
CROWD_KEYWORD="nc"       # the keyword of a run's name that counts the crowders
REPLICATE_KEYWORD="ens"  # the keyword that numbers the replicate
```

Without both lines, with no such run, or with more than one, there is no
second call: the task stays failed, and the job's error log says so. Any
other failure is not retried.

## What it prints

One line per task or per run without one on stdout, appended to
`probes/probe-index.tsv`, tab-separated:

```text
status  fallback  space  run  dump
```

`status` is `OK`, `ERROR`, or `NONE`. `fallback` is the crowder-free run
whose data file was used, or `-`. For a run without a task, the last
column says why.

## What it never does

- It writes nothing outside `probes/`, and changes nothing under `trjs/`.
- It decompresses, edits, or merges no dump, and writes no data file.
- It deletes nothing.

## Tests

`pipeline/tests/test_probe.sh`, on made-up `trjs/` trees, with GNU
parallel replaced by a stub that runs the tasks one after another and
Python by a stub that prints a topology and logs the driver's calls:

- the call for a whole dump and for segments, and which segments drop
  their last frame;
- names with and without the topology;
- the errors of a run;
- the second call after a failed check, and each case without one;
- the joblog, the refusals, the dry run, the space filter, the
  environment, and what the stage writes;
- `submit.sh` and its dry run.
