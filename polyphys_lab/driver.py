"""
The study drivers: from a study's LAMMPS dumps to its ``allInOne`` table.

A study's ``driver.py`` binds this module to the study's specs in a
:class:`Study` and calls :func:`main`; nothing here names a study. The
command, ``python -m polyphys_lab.<study>.driver``, has one subcommand per
task of the pipeline stages ``4-probe`` and ``5-reduce``::

    probe --dump <file> --topology <file> --whole <name> --group <group>
          --out-root <dir> [--drop-last-frame]
    reduce-space --probe-dir <dir>
    all-in-one --out-root <dir> --space <space> [--space <space> ...]

Each subcommand runs in its own process and reads only the files that the
step before it wrote, under one output root laid out in the phases of
PolyPhys's ``lineage.md``::

    <root>/probes/<space>-<group>-probe/<name>/<name>-<group>-<property>.npy
    <root>/analysis/<space>-<group>-{wholeSim,ens,ensAvg}/
    <root>/allInOne/allInOne-<project>-<group>-equilProps-whole.csv

``<name>`` is the name of a whole, or of a segment for a group whose
lineage is the segment, with the study's topology suffix, such as
``.ring``.

The exit status is 0 on success, 2 on a usage error (:mod:`argparse`'s),
and non-zero on any other failure. No exception is caught to be printed or
dropped, so a failure's traceback reaches stderr. Messages go through
:mod:`logging`.
"""
import argparse
import json
import logging
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable, Sequence

import MDAnalysis as mda
import numpy as np
import numpy.typing as npt
import pandas as pd
import polyphys
from polyphys.analyze.pipeline import (
    DensityKernel,
    LocalDensities,
    all_in_one_wholes,
    reduce_space,
)
from polyphys.manage.parser import ParserBase
from polyphys.probe import (
    ChainSize,
    PairDistances,
    SpatialHistograms,
    write_stamps,
)
from polyphys.probe.core import UNIVERSE_KWARGS
from polyphys.spec import AnalysisTable, ProbeSpec, ProjectSpec

logger = logging.getLogger(__name__)

# The suffixes of a compressed dump, which the driver refuses.
_COMPRESSED = ('.gz', '.bz2')

# The keys of make_universe's fixed arguments that read the data file; the
# others read the dump.
_TOPOLOGY_KEYS = ('topology_format', 'atom_style')


class TopologyCheckError(RuntimeError):
    """A data file failed one of the checks run before a dump is probed."""


@dataclass(frozen=True)
class Study:
    """
    A study as the driver reads it: its specs and the bonds of its chain.

    Parameters
    ----------
    spec : polyphys.spec.ProjectSpec
        The study's ``SPEC``.
    probe : polyphys.spec.ProbeSpec
        The study's ``PROBE``.
    analysis : tuple of polyphys.spec.AnalysisTable
        The study's ``ANALYSIS``, one table per particle group.
    chain_bonds : callable
        The number of bonds among the atoms of the chain,
        ``probe.selections[probe.chain]``, from a whole's parser: the
        number of monomers for a ring, one fewer for a linear chain.
    """

    spec: ProjectSpec
    probe: ProbeSpec
    analysis: tuple[AnalysisTable, ...]
    chain_bonds: Callable[[ParserBase], int]

    @property
    def groups(self) -> tuple[str, ...]:
        """The particle groups of the analysis tables, in their order."""
        return tuple(table.group for table in self.analysis)

    def table(self, group: str) -> AnalysisTable:
        """
        The analysis table of a particle group.

        Parameters
        ----------
        group : str
            The particle group.

        Returns
        -------
        polyphys.spec.AnalysisTable
            The one table of `group`.

        Raises
        ------
        ValueError
            If the study has no table of `group`, or more than one.
        """
        tables = [table for table in self.analysis if table.group == group]
        if len(tables) != 1:
            raise ValueError(
                f"The study {self.spec.name} has {len(tables)} analysis "
                f"tables of the group {group!r}, not one; its groups are "
                f"{list(self.groups)}.")
        return tables[0]


def refuse_git_working_tree(root: Path) -> None:
    """
    Refuse an output root inside a git working tree.

    The stamps and the ``allInOne`` table are CSV files, which a
    repository's ``.gitignore`` may not ignore, so an output root inside a
    working tree could put data into a commit.

    Parameters
    ----------
    root : pathlib.Path
        The output root; it need not exist.

    Raises
    ------
    ValueError
        If `root`, or one of the folders above it, holds ``.git``: the
        folder of a repository, or the file of a linked worktree.
    """
    resolved = Path(root).resolve()
    for folder in (resolved, *resolved.parents):
        if (folder / '.git').exists():
            raise ValueError(
                f"The output root {str(root)!r} is inside the git working "
                f"tree at {str(folder)!r}; give a root outside it.")


def _refuse_compressed(dump: Path) -> None:
    """Raise ``ValueError`` if `dump` is a compressed file, by its name."""
    if dump.name.endswith(_COMPRESSED):
        raise ValueError(
            f"The dump {dump.name!r} is compressed; the driver reads a plain "
            "dump only. Decompress it in the extraction stage, "
            "pipeline/3-extract, before probing it.")


def _first_frame_ids(dump: Path) -> npt.NDArray[np.int64]:
    """
    The atom IDs of a LAMMPS dump's first frame, read from its text: the
    ``id`` column of the ``NUMBER OF ATOMS`` rows after ``ITEM: ATOMS``.
    """
    with open(dump, encoding='utf-8') as stream:
        n_atoms: int | None = None
        line = stream.readline()
        while line and not line.startswith('ITEM: ATOMS'):
            if line.startswith('ITEM: NUMBER OF ATOMS'):
                n_atoms = int(stream.readline())
            line = stream.readline()
        if not line or n_atoms is None:
            raise ValueError(
                f"The dump {dump.name!r} has no first frame with the items "
                "'NUMBER OF ATOMS' and 'ATOMS'.")
        columns = line.split()[2:]
        if 'id' not in columns:
            raise ValueError(
                f"The atoms of the dump {dump.name!r} have no 'id' column: "
                f"{columns}.")
        rows = [stream.readline().split() for _ in range(n_atoms)]
    if any(len(row) != len(columns) for row in rows):
        raise ValueError(
            f"The first frame of the dump {dump.name!r} has fewer than its "
            f"{n_atoms} atoms, or a row without {len(columns)} values.")
    position = columns.index('id')
    return np.array([int(row[position]) for row in rows], dtype=np.int64)


def open_trajectory(
    study: Study,
    info: ParserBase,
    topology: Path,
    dump: Path,
) -> Any:
    """
    Open a dump with a data file reduced to the dump's atoms, after three
    checks of the data file.

    A polymer dump holds only the polymer's atoms, while the data file
    that LAMMPS's ``write_data`` writes at the end of a run holds every
    atom. So the data file is reduced, in memory, to the atoms whose IDs
    the dump's first frame holds, with the bonds among them, and the dump
    is read onto them. An ``all`` dump keeps every atom.

    Parameters
    ----------
    study : Study
        The study.
    info : polyphys.manage.parser.ParserBase
        The parser of the whole or segment, which names it in a message.
    topology : pathlib.Path
        The LAMMPS data file.
    dump : pathlib.Path
        The plain LAMMPS dump.

    Returns
    -------
    MDAnalysis.core.universe.Universe
        The reduced topology with the dump's frames, at the first frame.

    Raises
    ------
    TopologyCheckError
        If a check fails, naming the artifact and the check: (1) an atom ID
        of the dump's first frame is not in the data file; (2) the data
        file, or its reduction with the dump, does not open; (3) the bonds
        among the chain's atoms do not number ``study.chain_bonds(info)``.
    ValueError
        If the dump's first frame cannot be read.

    Notes
    -----
    The data file and the dump are read with the fixed arguments of
    :func:`polyphys.probe.make_universe`,
    :data:`polyphys.probe.core.UNIVERSE_KWARGS`. The reduction is
    :func:`MDAnalysis.core.universe.Merge` of the kept atoms, which keeps
    the bonds whose atoms are all kept; the kept atoms are in ID order,
    the order in which MDAnalysis's dump reader sorts a frame's atoms.
    """
    name = info.name
    ids = _first_frame_ids(dump)
    topology_kwargs = {key: value for key, value in UNIVERSE_KWARGS.items()
                       if key in _TOPOLOGY_KEYS}
    dump_kwargs = {key: value for key, value in UNIVERSE_KWARGS.items()
                   if key not in _TOPOLOGY_KEYS}
    try:
        full = mda.Universe(os.fspath(topology), **topology_kwargs)
    except Exception as error:
        raise TopologyCheckError(
            f"{name}: check 2 (opening) failed: the data file "
            f"{topology.name!r} does not open.") from error
    missing = np.setdiff1d(ids, full.atoms.ids)
    if missing.size:
        raise TopologyCheckError(
            f"{name}: check 1 (atom IDs) failed: {missing.size} atom IDs of "
            f"the dump {dump.name!r} are not in the data file "
            f"{topology.name!r}, such as {missing[:5].tolist()}.")
    kept = full.atoms[np.isin(full.atoms.ids, ids)]
    kept = kept[np.argsort(kept.ids, kind='stable')]
    try:
        universe = mda.Merge(kept)
        universe.load_new(os.fspath(dump), **dump_kwargs)
    except Exception as error:
        raise TopologyCheckError(
            f"{name}: check 2 (opening) failed: the data file "
            f"{topology.name!r}, reduced to the {kept.n_atoms} atoms of the "
            f"dump {dump.name!r}, does not open with it.") from error
    chain = universe.select_atoms(study.probe.selections[study.probe.chain])
    bonds = getattr(universe, 'bonds', None)
    pairs = (np.empty((0, 2), dtype=np.int64) if bonds is None
             else np.asarray(bonds.indices).reshape(-1, 2))
    n_bonds = int(np.isin(pairs, chain.indices).all(axis=1).sum())
    expected = study.chain_bonds(info)
    if n_bonds != expected:
        raise TopologyCheckError(
            f"{name}: check 3 (bonds) failed: the data file "
            f"{topology.name!r} gives {n_bonds} bonds among the "
            f"{chain.n_atoms} atoms of the chain, not {expected}.")
    return universe


def _analyses(
    study: Study,
    universe: Any,
    info: ParserBase,
    group: str,
) -> list[tuple[str, Any]]:
    """
    The probe analyses of a group, by name, built from the study's probe
    spec: for the polymer group, ``spec.group``, :class:`ChainSize`, and
    :class:`PairDistances` when the spec has a pair species; for any other
    group of the analysis tables, which holds every atom,
    :class:`SpatialHistograms`.
    """
    probe = study.probe
    if group != study.spec.group:
        return [('SpatialHistograms',
                 SpatialHistograms.from_spec(universe, probe, info))]
    if probe.binders is not None:
        raise ValueError(
            f"The probe spec of {study.spec.name} counts binders, which the "
            "driver does not probe.")
    analyses: list[tuple[str, Any]] = [
        ('ChainSize', ChainSize.from_spec(universe, probe))]
    if probe.pair_species is not None:
        analyses.append(('PairDistances',
                         PairDistances.from_spec(universe, probe, info)))
    return analyses


def probe_whole(
    study: Study,
    dump: str | os.PathLike[str],
    topology: str | os.PathLike[str],
    whole: str,
    group: str,
    out_root: str | os.PathLike[str],
    *,
    drop_last_frame: bool = False,
) -> list[Path]:
    """
    Probe one whole of one group, or one segment of a group whose lineage
    is the segment, and save its observables and stamps.

    Parameters
    ----------
    study : Study
        The study.
    dump : path-like
        The plain LAMMPS dump of the whole or segment.
    topology : path-like
        The LAMMPS data file that opens it, such as the whole's
        ``<whole>.ring.all.data``; :func:`open_trajectory` reduces it to
        the dump's atoms.
    whole : str
        The name of the whole, or of the segment, without the study's
        topology suffix.
    group : str
        The particle group, one of ``study.groups``.
    out_root : path-like
        The output root; it is made if needed.
    drop_last_frame : bool, default False
        Leave out the dump's last frame. Consecutive segments share one
        frame, the last of one and the first of the next, so the 4-probe
        stage passes it for every segment of a whole but the one with the
        highest ``j``. Only for a group whose lineage is the segment.

    Returns
    -------
    list of pathlib.Path
        The files written: each analysis's, then the stamps, then the
        provenance record.

    Raises
    ------
    ValueError
        If `dump` is compressed; if `drop_last_frame` is given for a group
        whose lineage is the whole; if `out_root` is inside a git working
        tree; if no frame is left to probe; or as the parser and the
        analyses raise.
    TopologyCheckError
        As :func:`open_trajectory`.

    Notes
    -----
    Every analysis runs before any file is written. The files go to
    ``<out_root>/probes/<space>-<group>-probe/<name>/``, with ``<name>``
    the parser's name: one ``<name>-<group>-<property>.npy`` per
    property, as each analysis's ``save`` names them; the stamps,
    ``<name>-<group>-stamps.csv``, with the number of frames probed; and
    ``<name>-<group>-provenance.json``, which records the dump's and the
    data file's names, the frames in the dump and those probed, the
    ``drop_last_frame`` flag, the analyses, and the PolyPhys version.
    A dump is never read compressed: MDAnalysis reads a gzipped dump by
    seeking from its start for each frame.
    """
    dump, topology, root = Path(dump), Path(topology), Path(out_root)
    _refuse_compressed(dump)
    table = study.table(group)
    if drop_last_frame and table.lineage != 'segment':
        raise ValueError(
            f"drop_last_frame is for a segment; the lineage of the group "
            f"{group!r} is {table.lineage!r}.")
    refuse_git_working_tree(root)
    info = study.spec.parser(f"{whole}.{study.spec.topology}", table.lineage,
                             group)
    universe = open_trajectory(study, info, topology, dump)
    frames_in_dump = int(universe.trajectory.n_frames)
    n_frames = frames_in_dump - 1 if drop_last_frame else frames_in_dump
    if n_frames < 1:
        raise ValueError(
            f"{info.name}: the dump {dump.name!r} has {frames_in_dump} "
            "frames, which leaves none to probe.")
    analyses = _analyses(study, universe, info, group)
    for label, analysis in analyses:
        logger.info("%s: running %s on %d of the %d frames of %s.",
                    info.name, label, n_frames, frames_in_dump, dump.name)
        analysis.run(stop=n_frames)

    space = str(getattr(info, 'space'))
    folder = root / 'probes' / f"{space}-{group}-probe" / info.name
    folder.mkdir(parents=True, exist_ok=True)
    name = f"{info.name}-{group}"
    written: list[Path] = []
    for _, analysis in analyses:
        written.extend(analysis.save(folder, name))
    written.append(write_stamps(info, n_frames, folder))
    record = {
        'analyses': [label for label, _ in analyses],
        'drop_last_frame': drop_last_frame,
        'dump': dump.name,
        'frames_in_dump': frames_in_dump,
        'frames_probed': n_frames,
        'polyphys_version': polyphys.__version__,
        'topology': topology.name,
    }
    provenance = folder / f"{name}-provenance.json"
    provenance.write_text(json.dumps(record, indent=2, sort_keys=True) + '\n',
                          encoding='utf-8')
    written.append(provenance)
    logger.info("%s: wrote %d files to %s.", info.name, len(written), folder)
    return written


def _space_and_group(probe_dir: Path) -> tuple[str, str]:
    """The space and group of a probe folder ``<space>-<group>-probe``."""
    parts = probe_dir.name.split('-')
    if len(parts) != 3 or parts[2] != 'probe' or not all(parts[:2]):
        raise ValueError(
            f"The probe folder {probe_dir.name!r} is not named "
            "'<space>-<group>-probe'.")
    return parts[0], parts[1]


def _check_density(table: AnalysisTable, density: Any) -> None:
    """Raise ``ValueError`` if a property of `table` needs a density kernel
    and `density` is None, before any directory is made."""
    if density is not None:
        return
    needing = [prop.prop for prop in table.properties
               if isinstance(prop.post_hook, LocalDensities)]
    if needing:
        raise ValueError(
            f"The {table.group} table's properties {needing} add density "
            "profiles with LocalDensities, which needs a density kernel, "
            f"and none is given for the group {table.group!r}.")


def _check_probe_folder(
    study: Study,
    probe_dir: Path,
    space: str,
    table: AnalysisTable,
) -> None:
    """
    Raise unless every artifact folder in `probe_dir` belongs to `space`
    and holds a file of every property and edge property of `table`, and
    its stamps when the table reduces them.
    """
    folders = sorted(path for path in probe_dir.iterdir() if path.is_dir())
    if not folders:
        raise FileNotFoundError(
            f"The probe folder {str(probe_dir)!r} holds no whole or segment.")
    group = table.group
    needed = list(dict.fromkeys(
        [prop.prop for prop in table.properties]
        + [prop.edge_prop for prop in table.properties
           if prop.edge_prop is not None]))
    for folder in folders:
        info = study.spec.parser(folder.name, table.lineage, group)
        if getattr(info, 'space') != space:
            raise ValueError(
                f"The {table.lineage} {folder.name!r} in {probe_dir.name!r} "
                f"is of the space {getattr(info, 'space')!r}, not {space!r}.")
        missing = [prop for prop in needed if not (
            folder / f"{folder.name}-{group}-{prop}.npy").is_file()]
        if table.stamps and not (
                folder / f"{folder.name}-{group}-stamps.csv").is_file():
            missing.append('stamps')
        if missing:
            raise FileNotFoundError(
                f"The {table.lineage} {folder.name!r} in {probe_dir.name!r} "
                f"has no file of {missing}.")


def reduce_space_dir(
    study: Study,
    probe_dir: str | os.PathLike[str],
    *,
    table: AnalysisTable | None = None,
    density: DensityKernel | None = None,
) -> None:
    """
    Reduce one probe folder, so one space and one group, to its
    ``analysis`` directories.

    Parameters
    ----------
    study : Study
        The study.
    probe_dir : path-like
        The probe folder, ``<root>/probes/<space>-<group>-probe``.
    table : polyphys.spec.AnalysisTable, optional
        The table to reduce with; by default the study's table of the
        folder's group. A test passes a copy with shorter lags.
    density : polyphys.analyze.pipeline.DensityKernel, optional
        The kernel of a :class:`~polyphys.analyze.pipeline.LocalDensities`
        hook; a table with such a hook and no kernel is refused.

    Raises
    ------
    FileNotFoundError
        If `probe_dir` does not exist or holds no artifact folder, or an
        artifact folder lacks a property's file or its stamps; the message
        names the artifact and the properties.
    ValueError
        If `probe_dir` is not ``<space>-<group>-probe`` in a ``probes``
        folder outside a git working tree; if `table` is of another group;
        if an artifact folder is of another space; if a property needs a
        density kernel that is not given; or as
        :func:`~polyphys.analyze.pipeline.reduce_space` raises.

    Notes
    -----
    Every check runs before :func:`~polyphys.analyze.pipeline.reduce_space`
    makes a directory. It is called once and writes only this space's
    ``<root>/analysis/<space>-<group>-{wholeSim,ens,ensAvg}``.
    """
    probe_dir = Path(probe_dir)
    if not probe_dir.is_dir():
        raise FileNotFoundError(f"No probe folder {str(probe_dir)!r}.")
    if probe_dir.parent.name != 'probes':
        raise ValueError(
            f"The probe folder {str(probe_dir)!r} is not in a 'probes' "
            "folder.")
    refuse_git_working_tree(probe_dir.parent.parent)
    space, group = _space_and_group(probe_dir)
    if table is None:
        table = study.table(group)
    elif table.group != group:
        raise ValueError(
            f"The table is of the group {table.group!r}, and the probe "
            f"folder {probe_dir.name!r} of {group!r}.")
    _check_density(table, density)
    _check_probe_folder(study, probe_dir, space, table)
    logger.info("Reducing the %s group of the space %s.", group, space)
    reduce_space(probe_dir, study.spec, table, density=density)


def all_in_one(
    study: Study,
    out_root: str | os.PathLike[str],
    spaces: Iterable[str],
) -> pd.DataFrame:
    """
    Build and save the study's ``allInOne`` table of one row per whole
    from the ``ens`` directories of the spaces given.

    Parameters
    ----------
    study : Study
        The study.
    out_root : path-like
        The output root that ``reduce-space`` wrote into.
    spaces : iterable of str
        The spaces, by name, in the order of the table's rows.

    Returns
    -------
    pandas.DataFrame
        The table, as :func:`~polyphys.analyze.pipeline.all_in_one_wholes`
        returns it for the polymer group, ``study.spec.group``.

    Raises
    ------
    FileNotFoundError
        If a space has no ``ens`` directory of the polymer group, naming
        the spaces; nothing is written then.
    ValueError
        If no space is given, or one is given twice; if a name is not a
        space of the study; if `out_root` is inside a git working tree; or
        as :func:`~polyphys.analyze.pipeline.all_in_one_wholes` raises.

    Notes
    -----
    The spaces are taken by name, not found by a glob of ``analysis/``, so
    a space that an earlier run left there adds no rows. No probe folder
    is read. The table, with its provenance record, goes to
    ``<out_root>/allInOne/``; no estimator is changed and no correction is
    applied.
    """
    root = Path(out_root)
    names = list(spaces)
    if not names:
        raise ValueError("No space is given.")
    repeated = sorted({space for space in names if names.count(space) > 1})
    if repeated:
        raise ValueError(f"Spaces given more than once: {repeated}.")
    refuse_git_working_tree(root)
    group = study.spec.group
    for space in names:
        if getattr(study.spec.parser(space, 'space', group), 'space') \
                != space:
            raise ValueError(f"{space!r} is not a space name of "
                             f"{study.spec.name}.")
    ens_dirs = [root / 'analysis' / f"{space}-{group}-ens" for space in names]
    missing = [space for space, ens in zip(names, ens_dirs)
               if not ens.is_dir()]
    if missing:
        raise FileNotFoundError(
            f"The spaces {missing} have no '{group}' ens directory under "
            f"{str(root / 'analysis')!r}; reduce their probe folders first.")
    save_to = root / 'allInOne'
    save_to.mkdir(parents=True, exist_ok=True)
    logger.info("Building the allInOne table of %d spaces.", len(names))
    table = all_in_one_wholes(ens_dirs, study.spec, save_to=save_to)
    logger.info("Wrote the allInOne table of %d wholes to %s.", len(table),
                save_to)
    return table


def build_parser(
    study: Study,
    prog: str | None = None,
) -> argparse.ArgumentParser:
    """
    The command line of a study's driver, with its three subcommands.

    Parameters
    ----------
    study : Study
        The study.
    prog : str, optional
        The program name in the usage line.

    Returns
    -------
    argparse.ArgumentParser
        The parser; its ``command`` is the subcommand.
    """
    parser = argparse.ArgumentParser(
        prog=prog,
        description=f"Take the {study.spec.name} study from its LAMMPS dumps "
                    "to its allInOne per-whole table.")
    commands = parser.add_subparsers(dest='command', required=True,
                                     metavar='command')
    probe = commands.add_parser(
        'probe', help="probe one whole or segment of one group",
        description="Probe one whole of one group, or one segment of a "
                    "group whose lineage is the segment.")
    probe.add_argument('--dump', type=Path, required=True,
                       help="the plain LAMMPS dump")
    probe.add_argument('--topology', type=Path, required=True,
                       help="the LAMMPS data file that opens the dump")
    probe.add_argument('--whole', required=True,
                       help="the name of the whole, or of the segment, "
                            "without the topology suffix")
    probe.add_argument('--group', required=True, choices=study.groups,
                       help="the particle group")
    probe.add_argument('--out-root', type=Path, required=True,
                       help="the output root")
    probe.add_argument('--drop-last-frame', action='store_true',
                       help="leave out the dump's last frame, for every "
                            "segment of a whole but the last")
    reduce = commands.add_parser(
        'reduce-space', help="reduce one probe folder",
        description="Reduce one probe folder, so one space and one group, "
                    "to its analysis directories.")
    reduce.add_argument('--probe-dir', type=Path, required=True,
                        help="the folder <root>/probes/<space>-<group>-probe")
    gather = commands.add_parser(
        'all-in-one', help="build the allInOne table",
        description="Build the allInOne per-whole table from the ens "
                    "directories of the spaces given.")
    gather.add_argument('--out-root', type=Path, required=True,
                        help="the output root")
    gather.add_argument('--space', action='append', required=True,
                        dest='spaces', help="a space, repeated for each")
    return parser


def main(
    study: Study,
    argv: Sequence[str] | None = None,
    *,
    prog: str | None = None,
) -> int:
    """
    Run one subcommand of a study's driver.

    Parameters
    ----------
    study : Study
        The study.
    argv : sequence of str, optional
        The arguments; by default the command line's.
    prog : str, optional
        The program name in the usage line.

    Returns
    -------
    int
        0, once the subcommand has succeeded. A usage error exits with 2,
        and any other failure raises.
    """
    args = build_parser(study, prog).parse_args(argv)
    logging.basicConfig(
        level=logging.INFO,
        format='%(asctime)s %(levelname)s %(name)s: %(message)s')
    if args.command == 'probe':
        probe_whole(study, args.dump, args.topology, args.whole, args.group,
                    args.out_root, drop_last_frame=args.drop_last_frame)
    elif args.command == 'reduce-space':
        reduce_space_dir(study, args.probe_dir)
    else:
        all_in_one(study, args.out_root, args.spaces)
    return 0
