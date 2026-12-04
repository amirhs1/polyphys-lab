# pipeline

The general stages that take a study from LAMMPS inputs to its `allInOne`
tables. Stage numbers are execution order.

| Stage         | Does                                                            |
| ------------- | --------------------------------------------------------------- |
| `1-simulate/` | generates a sweep, submits it, checks completion                |
| `2-restart/`  | restarts incomplete runs, and puts a run's parts together       |
| `3-extract/`  | extracts logs and trajectories, merges a restart's segments     |
| `4-probe/`    | one job: per-frame observables for a study                      |
| `5-reduce/`   | two jobs: from probes to the `allInOne` tables                  |
| `6-archive/`  | compresses, archives, and moves data                            |

`lib/` holds the shell functions the stages share, and `tests/` their
tests. No study name appears under `pipeline/`: a stage takes the study and
the variant as arguments and reads
`projects/<study>/lammps/<variant>/study.conf`.

Each stage's `README.md` is its runbook.

## Where a study's data sits

Every stage reads and writes under one folder per study, its root. The
root is named for the study as its PolyPhys parser names it, in
UpperCamelCase, and a stage takes it as `--root DIR`. Inside it there is
one folder per phase, with PolyPhys's phase names (its `lineage.md`,
"Phases"), and no folder per variant: a study's variants share the root,
and the study's `runs/manifest.csv` says which run belongs to which.

```text
<root>/
├── simsAll/<space>-simsAll/<run>/                   1-simulate: one run folder per run; 2-restart: a restarted run's parts, and its run folder put together from them
├── logs/<space>-logs/                               3-extract: a copy of the runs' LAMMPS logs
├── trjs/<space>-trjs/<run>/                         3-extract: the run's dumps, decompressed, and its end-of-run data file
├── probes/<space>-<group>-probe/<name>/             4-probe: one folder per probed whole or segment
├── analysis/<space>-<group>-{wholeSim,ens,ensAvg}/  5-reduce, analysis job; PolyPhys makes these
└── allInOne/                                        5-reduce, allInOne job: the study's tables
```

### Names

- `<space>`, `<whole>`, and `<group>` are PolyPhys's lineage names and
  particle groups (`lineage.md`). `<run>` is a whole's name with the
  study's topology suffix, `<whole>.<topology>`, such as `<whole>.ring`:
  the name of its run folder.
- A folder's name holds the space, the phase, and, inside `probes` and
  `analysis`, the group and the stage, and nothing else. A round, a
  replicate batch, a status, or a cluster goes in a record beside the
  data, never in a folder's name. The parts of a restarted run in
  `simsAll` are the one exception: `<run>-incomplete`, the run's first
  part, `<run>-restart<N>`, its restarts, and `<run>-continue<N>`, its
  continuations.
- A restart or a continuation is the next segment of the same whole, not
  a new run: its dumps continue the whole's `j` numbering.

### A run's files at each phase

- **`simsAll`**: `<space>-simsAll/<run>/` holds its inputs, logs, SLURM
  output, restart files, data files, and dumps, the segmented ones
  gzipped. In an archived study the run folder is one tar, `<run>.tar` or
  `<run>.tar.gz`, in the same `<space>-simsAll/`. A run that `2-restart`
  restarted or continued has, in place of its run folder, the part
  folders `<run>-incomplete`, `<run>-restart<N>`, and
  `<run>-continue<N>`. Once the last restart of a run that has no
  continuation ran to the end, `2-restart` puts them together into
  `<run>/`, beside them: hard links to the parts' segmented dumps, under
  the whole's `j` numbers, to the data file, and to each part's log, as
  `<run>.incomplete.log` and `<run>.restart<N>.log`; the merged dump of
  each other group; and the record `assembled.tsv`. An older archive
  also holds a restarted or continued run's parts as more tars beside
  it: `<run>_incomplete`, `<run>_res`, `<run>_res2nd`, and `<run>_cont`.
- **`logs`**: `<space>-logs/` holds a copy of its LAMMPS log,
  `log.lammps` as `<run>.log`, and, for a run of more than one job (a
  restart or a continuation), a copy of each job's log under the name
  its run folder gives it, such as `<run>.incomplete.log` or
  `<run>.restart.log`. A run that `2-restart` put together has no
  `<run>.log`, only its parts' logs. `3-extract` copies them from the
  run folder or the run tar, which keeps its own.
- **`trjs`**: `<space>-trjs/<run>/` holds one dump per segment of a
  segmented group, `<whole>.j<NN>.<topology>.<group>.lammpstrj`, with
  `NN` counting on across restarts and continuations; one dump of each
  other group, `<run>.<group>.lammpstrj`; and the end-of-run data file,
  `<run>.all.data`. No file here is compressed, and a restart's overlap
  is already merged.
- **`probes`**: `<space>-<group>-probe/<name>/`, where `<name>` is
  `<run>` for a group probed as a whole, and `<whole>.j<NN>.<topology>`
  for a group probed by segment.
- **`analysis`**: the `<space>-<group>-<stage>/` folders that PolyPhys's
  `reduce_space` makes and names.
- **`allInOne`**: one row per whole in each of the study's tables.

`4-probe` reads a run only from `trjs/`, never from `simsAll/` or from a
tar. A stage writes only into the phase folders it is named for above,
and changes nothing in an earlier phase. PolyPhys requires a probe
folder's parent to be named `probes`, and puts the `analysis` folders
beside it.

### Where the root lives

A study's data moves twice, and keeps this layout each time:

1. **While the study runs**, its root is on scratch storage
   (`SCRATCH_DIR` in `config/cluster.conf`), from `simsAll` to
   `allInOne`.
2. **When every phase up to `allInOne` is done**, the runs of `simsAll`
   are archived, one tar per run, and moved to the allocation's project
   storage (`PROJECT_DIR`) or to tape storage.
3. **When the article is published**, every phase of the root is
   archived and moved there for good.

`6-archive` does the archiving and the moves; the maintainer runs every
`tar` and `rsync` of it. A finished run's dumps are gzipped as LAMMPS
writes them, and its other files are compressed only when they are
archived.
