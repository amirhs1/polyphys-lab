"""
The driver of the *TransFociCub* study: from its LAMMPS dumps to its
``allInOne`` table of one row per whole.

It binds :mod:`polyphys_lab.driver` to the study's ``SPEC``, ``PROBE``, and
``ANALYSIS``, and runs as ``python -m polyphys_lab.trans_foci_cub.driver``
with the subcommands ``probe``, ``reduce-space``, and ``all-in-one``, which
that module describes.
"""
import os
import sys
from pathlib import Path
from typing import Iterable, Sequence

import pandas as pd
from polyphys.spec import AnalysisTable

from polyphys_lab import driver

from .spec import ANALYSIS, PROBE, SPEC, _n_monomers

# A ring has as many bonds as monomers.
STUDY = driver.Study(spec=SPEC, probe=PROBE, analysis=ANALYSIS,
                     chain_bonds=_n_monomers)


def probe_whole(
    dump: str | os.PathLike[str],
    topology: str | os.PathLike[str],
    whole: str,
    group: str,
    out_root: str | os.PathLike[str],
    *,
    drop_last_frame: bool = False,
) -> list[Path]:
    """
    Probe one whole of the ``bug`` group, or one segment of the ``all``
    group, as :func:`polyphys_lab.driver.probe_whole` does.

    Parameters
    ----------
    dump : path-like
        The plain LAMMPS dump.
    topology : path-like
        The data file: the whole's ``<whole>.ring.all.data``, or that of
        the crowder-free whole of its family and replicate.
    whole : str
        The name of the whole or segment, without ``.ring``.
    group : {'bug', 'all'}
        The particle group.
    out_root : path-like
        The output root.
    drop_last_frame : bool, default False
        Leave out the dump's last frame, for every segment of an ``all``
        whole but the last.

    Returns
    -------
    list of pathlib.Path
        The files written.
    """
    return driver.probe_whole(STUDY, dump, topology, whole, group, out_root,
                              drop_last_frame=drop_last_frame)


def reduce_space_dir(
    probe_dir: str | os.PathLike[str],
    *,
    table: AnalysisTable | None = None,
) -> None:
    """
    Reduce one probe folder, as :func:`polyphys_lab.driver.reduce_space_dir`
    does.

    Parameters
    ----------
    probe_dir : path-like
        The folder ``<root>/probes/<space>-<group>-probe``.
    table : polyphys.spec.AnalysisTable, optional
        The table to reduce with; by default the study's table of the
        folder's group.
    """
    driver.reduce_space_dir(STUDY, probe_dir, table=table)


def all_in_one(
    out_root: str | os.PathLike[str],
    spaces: Iterable[str],
) -> pd.DataFrame:
    """
    Build and save the ``allInOne`` table of one row per whole, as
    :func:`polyphys_lab.driver.all_in_one` does.

    Parameters
    ----------
    out_root : path-like
        The output root.
    spaces : iterable of str
        The spaces, by name, in the order of the table's rows.

    Returns
    -------
    pandas.DataFrame
        The table, also saved as
        ``<out_root>/allInOne/allInOne-TransFociCub-bug-equilProps-whole.csv``.
    """
    return driver.all_in_one(STUDY, out_root, spaces)


def main(argv: Sequence[str] | None = None) -> int:
    """
    Run one subcommand of the driver, as :func:`polyphys_lab.driver.main`
    does.

    Parameters
    ----------
    argv : sequence of str, optional
        The arguments; by default the command line's.

    Returns
    -------
    int
        0 on success.
    """
    return driver.main(STUDY, argv, prog=f"python -m {__package__}.driver")


if __name__ == "__main__":
    sys.exit(main())
