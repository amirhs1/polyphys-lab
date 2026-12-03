"""
Read a study's processed tables and reshape them for its figures.

Every function takes one study's output root, the folder that holds its
``analysis/`` and ``allInOne/`` phases, and the study's
:class:`~polyphys.spec.ProjectSpec`. The functions read and reshape; none
writes a file, and none prints a row of data.

A property ``p`` of a table has the measure columns ``p-mean``, ``p-var``,
and ``p-sem``, as PolyPhys writes them. Every other column describes the
row: a whole's or an ensemble's name, its attributes, and
``phi_bulk_c_round``, the rounded bulk volume fraction of crowders.
"""
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

import numpy as np
import pandas as pd
from polyphys.analyze.pipeline import (
    space_hists_from_spec,
    space_tseries_from_spec,
)
from polyphys.manage.types import Pathish
from polyphys.spec import ProjectSpec

__all__ = ["read_wholes", "ensemble_mean", "read_space_tables",
           "long_form"]

MEASURE_SUFFIXES = ("-mean", "-var", "-sem")
"""The suffixes of a property's measure columns."""

LONG_COLUMNS = ("property", "value", "error")
"""The columns that :func:`long_form` adds."""

_READERS: dict[str, Callable[..., pd.DataFrame]] = {
    "tseries": space_tseries_from_spec,
    "hist": space_hists_from_spec,
}


def read_wholes(root: Pathish, spec: ProjectSpec, *,
                group: str | None = None) -> pd.DataFrame:
    """
    Read a study's per-whole table of equilibrium properties.

    The table is
    ``<root>/allInOne/allInOne-<spec.name>-<group>-equilProps-whole.csv``:
    one row per whole, with the whole's attributes, then ``p-mean``,
    ``p-var``, and ``p-sem`` per property ``p``, then
    ``phi_bulk_c_round``. ``p-mean`` is the time average of ``p`` over the
    whole's equilibrated frames and ``p-sem`` its blocked standard error,
    in the units the probe wrote them in.

    Parameters
    ----------
    root : path-like
        The study's output root.
    spec : ~polyphys.spec.ProjectSpec
        The study's spec; ``spec.name`` names the file.
    group : str, optional
        The particle group of the table; the default is `spec.group`.

    Returns
    -------
    pandas.DataFrame
        The table as the CSV holds it: no column is renamed, added, or
        dropped.

    Raises
    ------
    FileNotFoundError
        If the table does not exist; the message names its path.

    Notes
    -----
    Time and memory are :math:`O(n_\\mathrm{rows}\\, n_\\mathrm{cols})`.
    """
    group = spec.group if group is None else group
    path = (Path(root) / "allInOne"
            / f"allInOne-{spec.name}-{group}-equilProps-whole.csv")
    if not path.is_file():
        raise FileNotFoundError(f"no per-whole table at {path}")
    return pd.read_csv(path)


def ensemble_mean(table: pd.DataFrame, spec: ProjectSpec,
                  properties: Sequence[str]) -> pd.DataFrame:
    """
    Average a per-whole table over the wholes of each ensemble.

    The rows are grouped by ``ensemble_long``, one output row per
    ensemble, in the order of each ensemble's first row. For each property
    ``p``, with :math:`n` wholes whose time averages are :math:`y_i`:

    - ``p-mean`` is their mean, :math:`\\bar{y}`;
    - ``p-sem`` is their standard error,
      :math:`s / \\sqrt{n}`, with the sample standard deviation
      :math:`s = \\sqrt{\\sum_i (y_i - \\bar{y})^2 / (n - 1)}`
      (NIST/SEMATECH e-Handbook of Statistical Methods, sections 1.3.5.2
      and 1.3.5.6). It is NaN for an ensemble of one whole.

    ``p-sem`` is the spread between the ensemble's wholes, which treats
    them as independent replicates: they differ only in their seed. It is
    not the wholes' blocked standard error, the ``p-sem`` of the input,
    which is dropped.

    Parameters
    ----------
    table : pandas.DataFrame
        A per-whole table, such as :func:`read_wholes` returns.
    spec : ~polyphys.spec.ProjectSpec
        The study's spec; the columns of `spec.physical_attrs` are carried
        along.
    properties : sequence of str
        The properties to average, such as ``['gyrMon']``.

    Returns
    -------
    pandas.DataFrame
        One row per ensemble, with a fresh index: the columns of
        `spec.physical_attrs` and ``phi_bulk_c_round``, then ``p-mean`` and
        ``p-sem`` per property in the order of `properties`, then
        ``n_wholes``, the number of wholes averaged. Every other column of
        `table` is dropped.

    Raises
    ------
    KeyError
        If ``ensemble_long``, a carried column, or a ``p-mean`` column is
        missing; the message names it.
    ValueError
        If an ``ensemble_long`` is NaN, which would drop its row, if a
        carried column takes more than one value within an ensemble,
        naming the column and the ensemble, or if a ``p-mean`` is NaN,
        naming the whole and the column. No row is skipped.

    Notes
    -----
    Time is :math:`O(n_\\mathrm{rows}\\, (n_\\mathrm{props} +
    n_\\mathrm{attrs}))` and memory :math:`O(n_\\mathrm{rows})` per column
    read.
    """
    carried = list(dict.fromkeys(
        [*spec.physical_attrs, "phi_bulk_c_round"]))
    means = [f"{prop}-mean" for prop in properties]
    for column in ["ensemble_long", *carried, *means]:
        if column not in table.columns:
            raise KeyError(f"the table has no column {column!r}")
    if table["ensemble_long"].isna().any():
        raise ValueError(
            "ensemble_long is NaN in some rows; no row is skipped, so "
            "remove or fix them first")
    for column in means:
        missing = table[column].isna()
        if missing.any():
            row = table.loc[missing].iloc[0]
            whole = row["whole"] if "whole" in table.columns else row.name
            raise ValueError(
                f"{column} is NaN for the whole {whole!r}; no whole is "
                f"skipped, so remove or fix it first")
    groups = table.groupby("ensemble_long", sort=False)
    for column in carried:
        varying = groups[column].nunique(dropna=False) > 1
        if varying.any():
            raise ValueError(
                f"{column} takes more than one value within the ensemble "
                f"{varying[varying].index[0]!r}")
    result = groups[carried].first().reset_index(drop=True)
    for prop, column in zip(properties, means):
        result[column] = groups[column].mean().to_numpy()
        result[f"{prop}-sem"] = (groups[column].std(ddof=1).to_numpy()
                                 / np.sqrt(groups.size().to_numpy()))
    result["n_wholes"] = groups.size().to_numpy()
    return result


def read_space_tables(root: Pathish, spec: ProjectSpec, property_: str,
                      spaces: Sequence[str], *, group: str | None = None,
                      kind: str = "tseries",
                      **reader_kwargs: Any) -> pd.DataFrame:
    """
    Read one property's ensemble-averaged tables over the named spaces.

    For each space, in the order of `spaces`, PolyPhys's reader reads the
    directory ``<root>/analysis/<space>-<group>-ensAvg``: its
    :func:`~polyphys.analyze.pipeline.space_tseries_from_spec` for
    ``kind='tseries'``, or its
    :func:`~polyphys.analyze.pipeline.space_hists_from_spec` for
    ``kind='hist'``. The tables are stacked with a fresh index.

    Only the named spaces are read. A space folder left in ``analysis/``
    from an earlier run is never read, and no warning says so: plotting a
    subset of the spaces is normal use. A named space whose ``ensAvg``
    tables are older than its wholes, such as a run redone and not reduced
    again, is not detected.

    Parameters
    ----------
    root : path-like
        The study's output root.
    spec : ~polyphys.spec.ProjectSpec
        The study's spec.
    property_ : str
        The property, such as ``'gyrTMon'`` or ``'rHistMon'``.
    spaces : sequence of str
        The space names, such as ``['ns400nl5al5ac1']``; at least one, each
        once.
    group : str, optional
        The particle group of the tables; the default is `spec.group`.
    kind : {'tseries', 'hist'}, default 'tseries'
        Time series or histograms.
    **reader_kwargs
        Passed to the reader unchanged, such as ``bin_center`` or
        ``normalize`` for histograms.

    Returns
    -------
    pandas.DataFrame
        The readers' tables, stacked: each holds its files' columns, the
        columns of `spec.physical_attrs`, and ``phi_bulk_c_round``.

    Raises
    ------
    TypeError
        If `spaces` is a single string rather than a sequence of names.
    ValueError
        If `kind` is neither reader's, or if `spaces` is empty or names a
        space twice, which would read its rows twice; before any read.
    FileNotFoundError
        If a space's directory does not exist, naming each missing one,
        before any read.

    Notes
    -----
    Time and memory are those of the readers: :math:`O(n_\\mathrm{rows}\\,
    n_\\mathrm{cols})` for the rows and columns of the result.
    """
    if kind not in _READERS:
        raise ValueError(
            f"kind must be one of {sorted(_READERS)}, got {kind!r}")
    if isinstance(spaces, str):
        raise TypeError(
            f"spaces must be a sequence of space names, got the string "
            f"{spaces!r}")
    names = list(spaces)
    if not names:
        raise ValueError("spaces is empty; name at least one space")
    repeated = sorted({name for name in names if names.count(name) > 1})
    if repeated:
        raise ValueError(f"spaces names {repeated} more than once")
    group = spec.group if group is None else group
    folders = [Path(root) / "analysis" / f"{name}-{group}-ensAvg"
               for name in names]
    missing = [str(folder) for folder in folders if not folder.is_dir()]
    if missing:
        raise FileNotFoundError(
            f"no ensAvg directory at {', '.join(missing)}")
    reader = _READERS[kind]
    return pd.concat(
        [reader(folder, spec, property_, group=group, **reader_kwargs)
         for folder in folders],
        ignore_index=True)


def long_form(table: pd.DataFrame,
              properties: Sequence[str]) -> pd.DataFrame:
    """
    Stack the properties of a table into one value column.

    Each input row gives one output row per property, the rows of the
    first property first. Every column that does not end in ``-mean``,
    ``-var``, or ``-sem`` is kept as it is; the measure columns are
    replaced by three new ones:

    - ``property``: the property's name, ``p``;
    - ``value``: its ``p-mean``;
    - ``error``: its ``p-sem``, one standard error.

    It reads both a per-whole table and :func:`ensemble_mean`'s, whose
    ``p-sem`` differ in meaning: the blocked error of a whole's time
    average, and the spread between an ensemble's wholes.

    Parameters
    ----------
    table : pandas.DataFrame
        A table with ``p-mean`` and ``p-sem`` per property.
    properties : sequence of str
        The properties to keep, such as ``['gyrMon', 'shapeMon']``.

    Returns
    -------
    pandas.DataFrame
        ``len(table) * len(properties)`` rows, with a fresh index.

    Raises
    ------
    KeyError
        If a ``p-mean`` or ``p-sem`` column is missing; the message names
        it.
    ValueError
        If `properties` is empty, or if `table` already has a
        ``property``, ``value``, or ``error`` column, which the result
        would overwrite.

    Notes
    -----
    Time and memory are :math:`O(n_\\mathrm{rows}\\, n_\\mathrm{props}\\,
    n_\\mathrm{cols})`.
    """
    if not properties:
        raise ValueError("properties is empty; name at least one")
    for prop in properties:
        for suffix in ("-mean", "-sem"):
            if f"{prop}{suffix}" not in table.columns:
                raise KeyError(
                    f"the table has no column {prop + suffix!r}")
    taken = [column for column in LONG_COLUMNS if column in table.columns]
    if taken:
        raise ValueError(f"the table already has the columns {taken}")
    kept = [column for column in table.columns
            if not str(column).endswith(MEASURE_SUFFIXES)]
    frames = []
    for prop in properties:
        frame = table[kept].copy()
        frame["property"] = prop
        frame["value"] = table[f"{prop}-mean"].to_numpy()
        frame["error"] = table[f"{prop}-sem"].to_numpy()
        frames.append(frame)
    return pd.concat(frames, ignore_index=True)
