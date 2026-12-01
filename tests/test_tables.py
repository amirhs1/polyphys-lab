"""Tests of :mod:`polyphys_lab.tables` on made-up TransFociCub tables.

Every table is written in ``tmp_path`` with TransFociCub's spec and names
in its grammar. Expected values are worked out by hand from the made-up
inputs. The test of ``read_space_tables`` over real directories is a
consistency check against PolyPhys's reader and has no reference value.
"""
import math
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pandas as pd
import pytest

from polyphys_lab import tables
from polyphys_lab.trans_foci_cub.spec import SPEC

ENSEMBLE_LONG = ("al5nl5ml125ns400ac{ac}nc{nc}l30dt0.005bdump2000"
                 "adump5000")


def _wholes(rows: list[tuple[str, int, float, float]]) -> pd.DataFrame:
    """A per-whole table with one row per ``(space, nc, gyrMon-mean,
    shapeMon-mean)``: the wholes of one ensemble share a space and an
    ``nc``, and get the seeds 1, 2, ... in their order."""
    records = []
    seeds: dict[tuple[str, int], int] = {}
    for space, nc, gyr, shape in rows:
        ac = int(space[-1])
        seed = seeds[(space, nc)] = seeds.get((space, nc), 0) + 1
        ensemble_long = ENSEMBLE_LONG.format(ac=ac, nc=nc)
        records.append({
            "whole": f"{ensemble_long}ens{seed}.ring",
            "space": space,
            "ensemble_long": ensemble_long,
            "ensemble": f"{space}nc{nc}",
            "nmon_small": 400,
            "nmon_large": 5,
            "dmon_large": 5.0,
            "dcrowd": float(ac),
            "phi_bulk_c": nc / 1e6,
            "gyrMon-mean": gyr,
            "gyrMon-var": 0.5,
            "gyrMon-sem": 0.01,
            "shapeMon-mean": shape,
            "shapeMon-var": 0.25,
            "shapeMon-sem": 0.02,
            "phi_bulk_c_round": round(nc / 1e6, 2),
        })
    return pd.DataFrame(records)


@pytest.fixture
def three_wholes() -> pd.DataFrame:
    """One ensemble of three wholes, ``gyrMon-mean`` 1, 2, and 3."""
    return _wholes([("ns400nl5al5ac1", 100000, 1.0, 0.1),
                    ("ns400nl5al5ac1", 100000, 2.0, 0.2),
                    ("ns400nl5al5ac1", 100000, 3.0, 0.3)])


@pytest.fixture
def make_space(tmp_path: Path) -> Callable[[str, list[float]], Path]:
    """Return a function that writes one ``gyrTMon`` ensAvg file in the
    ensAvg directory of a space, with the given ``gyrTMon-mean`` series."""
    def make(space: str, values: list[float]) -> Path:
        folder = tmp_path / "analysis" / f"{space}-bug-ensAvg"
        folder.mkdir(parents=True)
        name = ENSEMBLE_LONG.format(ac=int(space[-1]), nc=100000)
        pd.DataFrame({"gyrTMon-mean": values}).to_csv(
            folder / f"{name}-bug-gyrTMon-ensAvg.csv", index=False)
        return folder
    return make


@pytest.fixture
def reads(monkeypatch: pytest.MonkeyPatch) -> list[Path]:
    """The directories the time-series reader is asked to read, in order;
    the reader itself still runs."""
    calls: list[Path] = []
    reader = tables._READERS["tseries"]

    def spy(folder: Path, *args: Any, **kwargs: Any) -> pd.DataFrame:
        calls.append(folder)
        return reader(folder, *args, **kwargs)

    monkeypatch.setitem(tables._READERS, "tseries", spy)
    return calls


# read_wholes


def test_read_wholes_returns_the_table_unchanged(
        tmp_path: Path, three_wholes: pd.DataFrame) -> None:
    """The per-whole table at the lab path is returned as the CSV holds
    it."""
    folder = tmp_path / "allInOne"
    folder.mkdir()
    three_wholes.to_csv(
        folder / "allInOne-TransFociCub-bug-equilProps-whole.csv",
        index=False)

    pd.testing.assert_frame_equal(tables.read_wholes(tmp_path, SPEC),
                                  three_wholes)


def test_read_wholes_names_a_missing_table(tmp_path: Path) -> None:
    """A missing per-whole table raises FileNotFoundError naming its
    path."""
    with pytest.raises(FileNotFoundError,
                       match="allInOne-TransFociCub-bug-equilProps"):
        tables.read_wholes(tmp_path, SPEC)


# ensemble_mean


def test_ensemble_mean_averages_the_wholes(
        three_wholes: pd.DataFrame) -> None:
    """Three wholes with gyrMon-mean 1, 2, 3 give the mean 2, the standard
    error 1/sqrt(3) (sample standard deviation 1), and n_wholes 3."""
    result = tables.ensemble_mean(three_wholes, SPEC, ["gyrMon"])

    assert len(result) == 1
    assert result.loc[0, "gyrMon-mean"] == pytest.approx(2.0, rel=1e-12)
    assert result.loc[0, "gyrMon-sem"] == pytest.approx(1 / math.sqrt(3),
                                                        rel=1e-12)
    assert result.loc[0, "n_wholes"] == 3


def test_ensemble_mean_gives_one_row_per_ensemble() -> None:
    """Two ensembles give two rows, in the order of their first rows, each
    with its own attributes and phi_bulk_c_round."""
    wholes = _wholes([("ns400nl5al5ac2", 300000, 1.0, 0.1),
                      ("ns400nl5al5ac1", 100000, 2.0, 0.2),
                      ("ns400nl5al5ac2", 300000, 3.0, 0.3)])

    result = tables.ensemble_mean(wholes, SPEC, ["gyrMon", "shapeMon"])

    assert result["ensemble"].tolist() == ["ns400nl5al5ac2nc300000",
                                           "ns400nl5al5ac1nc100000"]
    assert result["dcrowd"].tolist() == [2.0, 1.0]
    assert result["phi_bulk_c_round"].tolist() == [0.3, 0.1]
    assert result["gyrMon-mean"].tolist() == pytest.approx([2.0, 2.0])
    assert list(result.columns) == [
        *SPEC.physical_attrs, "phi_bulk_c_round", "gyrMon-mean",
        "gyrMon-sem", "shapeMon-mean", "shapeMon-sem", "n_wholes"]


def test_ensemble_mean_refuses_an_attribute_that_varies(
        three_wholes: pd.DataFrame) -> None:
    """An attribute that takes two values within an ensemble raises,
    naming the attribute and the ensemble's ensemble_long."""
    three_wholes.loc[2, "dcrowd"] = 2.0

    with pytest.raises(ValueError,
                       match="dcrowd.*al5nl5ml125ns400ac1nc100000l30"):
        tables.ensemble_mean(three_wholes, SPEC, ["gyrMon"])


def test_ensemble_mean_of_one_whole_has_no_error() -> None:
    """An ensemble of one whole has n_wholes 1 and a NaN standard error,
    not 0."""
    wholes = _wholes([("ns400nl5al5ac1", 100000, 1.5, 0.1)])

    result = tables.ensemble_mean(wholes, SPEC, ["gyrMon"])

    assert result.loc[0, "n_wholes"] == 1
    assert result["gyrMon-sem"].isna().tolist() == [True]


def test_ensemble_mean_names_a_nan_whole(
        three_wholes: pd.DataFrame) -> None:
    """A NaN mean raises, naming the whole, instead of being skipped."""
    three_wholes.loc[1, "gyrMon-mean"] = float("nan")

    with pytest.raises(ValueError, match=r"gyrMon-mean.*ens2\.ring"):
        tables.ensemble_mean(three_wholes, SPEC, ["gyrMon"])


def test_ensemble_mean_refuses_a_nan_ensemble(
        three_wholes: pd.DataFrame) -> None:
    """A NaN ensemble_long raises instead of dropping its row."""
    three_wholes["ensemble_long"] = three_wholes["ensemble_long"].astype(
        object)
    three_wholes.loc[0, "ensemble_long"] = None

    with pytest.raises(ValueError, match="ensemble_long is NaN"):
        tables.ensemble_mean(three_wholes, SPEC, ["gyrMon"])


@pytest.mark.parametrize("column", ["gyrMon-mean", "ensemble_long"])
def test_ensemble_mean_names_a_missing_column(
        three_wholes: pd.DataFrame, column: str) -> None:
    """A missing mean or ensemble_long column raises KeyError naming it."""
    with pytest.raises(KeyError, match=column):
        tables.ensemble_mean(three_wholes.drop(columns=column), SPEC,
                             ["gyrMon"])


# long_form


def test_long_form_stacks_the_properties(
        three_wholes: pd.DataFrame) -> None:
    """Two properties over three rows give six rows whose value and error
    are the source cells, the first property's rows first, with every
    measure column dropped."""
    result = tables.long_form(three_wholes, ["shapeMon", "gyrMon"])

    assert result["property"].tolist() == ["shapeMon"] * 3 + ["gyrMon"] * 3
    assert result["value"].tolist() == [0.1, 0.2, 0.3, 1.0, 2.0, 3.0]
    assert result["error"].tolist() == [0.02] * 3 + [0.01] * 3
    assert result["whole"].tolist() == three_wholes["whole"].tolist() * 2
    assert not [column for column in result.columns
                if column.endswith(("-mean", "-var", "-sem"))]


def test_long_form_names_a_missing_error(
        three_wholes: pd.DataFrame) -> None:
    """A missing -sem column raises KeyError naming it."""
    with pytest.raises(KeyError, match="gyrMon-sem"):
        tables.long_form(three_wholes.drop(columns="gyrMon-sem"),
                         ["gyrMon"])


def test_long_form_refuses_to_overwrite_a_column(
        three_wholes: pd.DataFrame) -> None:
    """A table that already has a value column raises instead of losing
    it, and an empty list of properties raises."""
    with pytest.raises(ValueError, match="value"):
        tables.long_form(three_wholes.assign(value=1.0), ["gyrMon"])
    with pytest.raises(ValueError, match="properties is empty"):
        tables.long_form(three_wholes, [])


# read_space_tables


def test_read_space_tables_stacks_the_spaces_in_order(
        tmp_path: Path,
        make_space: Callable[[str, list[float]], Path]) -> None:
    """Two spaces' ensAvg directories give both spaces' rows, in the order
    the spaces are named, each with its space."""
    make_space("ns400nl5al5ac1", [1.0, 2.0])
    make_space("ns400nl5al5ac2", [3.0, 4.0])

    result = tables.read_space_tables(
        tmp_path, SPEC, "gyrTMon", ["ns400nl5al5ac2", "ns400nl5al5ac1"])

    assert result["space"].tolist() == ["ns400nl5al5ac2"] * 2 + [
        "ns400nl5al5ac1"] * 2
    assert result["gyrTMon-mean"].tolist() == [3.0, 4.0, 1.0, 2.0]
    assert result.index.tolist() == [0, 1, 2, 3]


def test_read_space_tables_names_a_missing_space_before_reading(
        tmp_path: Path, make_space: Callable[[str, list[float]], Path],
        reads: list[Path]) -> None:
    """A missing ensAvg directory raises FileNotFoundError naming it, and
    no directory is read."""
    make_space("ns400nl5al5ac1", [1.0])

    with pytest.raises(FileNotFoundError, match="ns400nl5al5ac9-bug-ensAvg"):
        tables.read_space_tables(tmp_path, SPEC, "gyrTMon",
                                 ["ns400nl5al5ac1", "ns400nl5al5ac9"])
    assert reads == []


@pytest.mark.parametrize("spaces, message", [
    pytest.param([], "spaces is empty", id="empty"),
    pytest.param(["ns400nl5al5ac1", "ns400nl5al5ac1"], "more than once",
                 id="twice"),
])
def test_read_space_tables_refuses_bad_spaces_before_reading(
        tmp_path: Path, make_space: Callable[[str, list[float]], Path],
        reads: list[Path], spaces: list[str], message: str) -> None:
    """An empty list of spaces, or a space named twice, raises ValueError
    before any directory is read."""
    make_space("ns400nl5al5ac1", [1.0])

    with pytest.raises(ValueError, match=message):
        tables.read_space_tables(tmp_path, SPEC, "gyrTMon", spaces)
    assert reads == []


def test_read_space_tables_reads_only_the_named_spaces(
        tmp_path: Path, make_space: Callable[[str, list[float]], Path],
        reads: list[Path]) -> None:
    """A space folder that is not named, such as one left from an earlier
    run, is not read."""
    named = make_space("ns400nl5al5ac1", [1.0])
    make_space("ns400nl5al5ac2", [2.0])

    result = tables.read_space_tables(tmp_path, SPEC, "gyrTMon",
                                      ["ns400nl5al5ac1"])

    assert reads == [named]
    assert result["space"].unique().tolist() == ["ns400nl5al5ac1"]


def test_read_space_tables_refuses_a_bad_request(tmp_path: Path) -> None:
    """A kind other than the two readers' raises ValueError, and a single
    string of spaces raises TypeError."""
    with pytest.raises(ValueError, match="kind must be one of"):
        tables.read_space_tables(tmp_path, SPEC, "gyrTMon",
                                 ["ns400nl5al5ac1"], kind="space")
    with pytest.raises(TypeError, match="sequence of space names"):
        tables.read_space_tables(tmp_path, SPEC, "gyrTMon",
                                 "ns400nl5al5ac1")
