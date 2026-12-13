"""
Tests of the study drivers: :mod:`polyphys_lab.driver` and the
``driver.py`` of each study that has one.

Tier A builds a synthetic TransFociCub whole in a temporary folder. Tier B
runs a study's driver end to end on its real wholes in
``tests/data/probe/`` (``tests/probe/conftest.py``, "Real frames"): their
polymer dumps, decompressed into a temporary folder as the extraction
stage leaves them, each opened with its own data file where the
repository holds one, and otherwise with the data file of the
crowder-free whole of its family and replicate, the driver's fallback.
The tier B polymer dumps hold 50 frames, so the test's copy of the
polymer table caps the ACF lags at 49: PolyPhys rejects a lag beyond a
series.

The expected values are a series' mean and ``ddof = 1`` variance computed
with NumPy from the files the probe wrote, the rounding of a volume
fraction to a multiple of the spec's divisor, the layout of PolyPhys's
phases, and the error contracts. The comparison with
``all_in_one_wholes``, the repeated run, and the command run in its own
process are consistency checks, with no reference value.
"""
import dataclasses
import gzip
import importlib
import json
import re
import shutil
import subprocess
import sys
import warnings
from pathlib import Path
from types import ModuleType
from typing import Any

import numpy as np
import pandas as pd
import pytest

pytest.importorskip("MDAnalysis")

# The dumps carry no time step, and a 50-frame series is too short for a
# plateau of its blocked error; the -sem test records the second warning
# itself.
pytestmark = [
    pytest.mark.filterwarnings(
        "ignore:Reader has no dt information:UserWarning"),
    pytest.mark.filterwarnings("ignore:No plateau found:RuntimeWarning"),
]

DATA = Path(__file__).resolve().parents[1] / "data" / "probe"


def _shared() -> ModuleType:
    """The shared module, :mod:`polyphys_lab.driver`."""
    return importlib.import_module("polyphys_lab.driver")


def _output(prop: str) -> str:
    """A time-series property's name in the table: without its last T."""
    head, _, tail = prop.rpartition("T")
    return head + tail


def _cap_autocorrelation_lags(table: Any, n_frames: int) -> Any:
    """The table with each ``Autocorrelation`` hook's lags capped at
    ``n_frames - 1``; the spec itself is unchanged."""
    from polyphys.analyze.pipeline import Autocorrelation

    return dataclasses.replace(table, properties=tuple(
        dataclasses.replace(prop, post_hook=Autocorrelation(
            min(prop.post_hook.nlags, n_frames - 1)))
        if isinstance(prop.post_hook, Autocorrelation) else prop
        for prop in table.properties))


# Tier A: a synthetic TransFociCub whole


@pytest.fixture
def foci_cub() -> ModuleType:
    """The TransFociCub driver, whose parser names the synthetic whole."""
    return importlib.import_module("polyphys_lab.trans_foci_cub.driver")


def _synthetic_topology(folder: Path) -> tuple[str, Path]:
    """A synthetic TransFociCub whole in a cube of side 10: a ring of one
    large and four small monomers, bonded in a ring, and two crowders.
    Returns the whole's name and its data file."""
    from polyphys.simulate.core import Box
    from polyphys.simulate.data import DataFile, write_data

    whole = "al2nl1ml8ns4ac1nc2l5dt0.005bdump2000adump5000ens1"
    data = DataFile(
        atom_style="bond", box=Box(lo=np.zeros(3), hi=np.full(3, 10.0)),
        ids=np.arange(1, 8), types=np.array([2, 1, 1, 1, 1, 3, 3]),
        positions=_synthetic_positions(0), n_atom_types=3,
        masses=np.array([1.0, 8.0, 1.0]),
        mol_ids=np.array([1, 1, 1, 1, 1, 0, 0]),
        bonds=np.array([[1, 1, 2], [1, 2, 3], [1, 3, 4], [1, 4, 5],
                        [1, 5, 1]]),
        n_bond_types=1)
    return whole, write_data(data, folder / f"{whole}.ring.all.data")


def _synthetic_positions(frame: int) -> np.ndarray:
    """The positions of the synthetic whole's seven atoms in a frame: the
    ring still, the first crowder moved by 0.3 along x per frame, so that
    each frame bins differently."""
    positions = np.array([
        [5.0, 5.0, 5.0], [6.0, 5.0, 5.0], [6.3, 6.0, 5.0], [5.5, 6.6, 5.0],
        [4.7, 6.0, 5.0], [3.0, 5.0, 5.0], [5.0, 3.0, 6.0]])
    positions[5, 0] += 0.3 * frame
    return positions


def _synthetic_dump(path: Path, frames: tuple[int, ...]) -> Path:
    """A plain dump of the synthetic whole's `frames`, at time step
    ``10 * frame``."""
    types = (2, 1, 1, 1, 1, 3, 3)
    text = []
    for frame in frames:
        rows = "".join(
            f"{atom} {kind} {x} {y} {z}\n" for atom, kind, (x, y, z)
            in zip(range(1, 8), types, _synthetic_positions(frame)))
        text.append(
            f"ITEM: TIMESTEP\n{10 * frame}\nITEM: NUMBER OF ATOMS\n7\n"
            "ITEM: BOX BOUNDS pp pp pp\n0 10\n0 10\n0 10\n"
            f"ITEM: ATOMS id type x y z\n{rows}")
    path.write_text("".join(text))
    return path


def _joined(driver: ModuleType, root: Path, prop: str) -> np.ndarray:
    """The one whole that PolyPhys's segment join builds from the segment
    files of `prop` under `root`, as ``reduce_space`` joins them."""
    from polyphys.manage import organizer

    paths = sorted(root.rglob(f"*-all-{prop}.npy"))
    (whole,) = organizer.whole_from_segments(
        prop, [(str(path),) for path in paths], driver.STUDY.spec.parser,
        "all", "tseries").values()
    return whole


def test_probe_joins_two_segments_with_their_shared_frame_once(
        foci_cub, tmp_path):
    """Two segments joined after the flag hold their shared frame once."""
    whole, topology = _synthetic_topology(tmp_path)
    first = _synthetic_dump(tmp_path / "j01.lammpstrj", (0, 1, 2))
    second = _synthetic_dump(tmp_path / "j02.lammpstrj", (2, 3, 4))
    single = _synthetic_dump(tmp_path / "single.lammpstrj", (0, 1, 2, 3, 4))
    segments, reference = tmp_path / "segments", tmp_path / "reference"
    foci_cub.probe_whole(first, topology, f"{whole}.j01", "all", segments,
                         drop_last_frame=True)
    foci_cub.probe_whole(second, topology, f"{whole}.j02", "all", segments)
    foci_cub.probe_whole(single, topology, f"{whole}.j01", "all", reference)

    joined = _joined(foci_cub, segments, "rHistTCrd")

    assert joined.shape[0] == 5
    np.testing.assert_array_equal(
        joined, _joined(foci_cub, reference, "rHistTCrd"))


def test_probe_records_drop_last_frame_in_its_provenance(foci_cub, tmp_path):
    """The provenance record gives the flag and the frames probed."""
    whole, topology = _synthetic_topology(tmp_path)
    dump = _synthetic_dump(tmp_path / "j01.lammpstrj", (0, 1, 2))

    written = foci_cub.probe_whole(dump, topology, f"{whole}.j01", "all",
                                   tmp_path / "root", drop_last_frame=True)

    (record,) = [path for path in written if path.suffix == ".json"]
    (stamps,) = [path for path in written if path.suffix == ".csv"]
    assert record.name == f"{whole}.j01.ring-all-provenance.json"
    content = json.loads(record.read_text())
    assert (content["drop_last_frame"], content["frames_in_dump"],
            content["frames_probed"]) == (True, 3, 2)
    assert content["dump"] == dump.name
    assert pd.read_csv(stamps).loc[0, "n_frames"] == 2


def test_probe_refuses_drop_last_frame_for_a_whole_lineage_group(
        foci_cub, tmp_path):
    """drop_last_frame is refused for a group of whole lineage."""
    whole, topology = _synthetic_topology(tmp_path)
    dump = _synthetic_dump(tmp_path / "bug.lammpstrj", (0, 1, 2))

    with pytest.raises(ValueError, match="drop_last_frame.*'whole'"):
        foci_cub.probe_whole(dump, topology, whole, "bug", tmp_path / "root",
                             drop_last_frame=True)
    assert not (tmp_path / "root").exists()


def test_reduce_space_refuses_density_hooks_without_a_kernel(
        foci_cub, tmp_path):
    """A LocalDensities hook without a kernel is refused before writing."""
    whole, topology = _synthetic_topology(tmp_path)
    dump = _synthetic_dump(tmp_path / "j01.lammpstrj", (0, 1, 2))
    root = tmp_path / "root"
    foci_cub.probe_whole(dump, topology, f"{whole}.j01", "all", root)
    (probe_dir,) = (root / "probes").iterdir()

    with pytest.raises(ValueError, match="LocalDensities.*density kernel"):
        foci_cub.reduce_space_dir(probe_dir)
    assert not (root / "analysis").exists()


# Tier B: a study's real wholes, end to end


@dataclasses.dataclass(frozen=True)
class TierB:
    """One end-to-end run of a study's driver on its tier B wholes."""

    driver: ModuleType
    dumps: dict[str, Path]
    root: Path
    space: str
    wholes: list[str]
    table: pd.DataFrame
    caught: list[warnings.WarningMessage]

    @property
    def spec(self) -> Any:
        """The study's ``SPEC``."""
        return self.driver.STUDY.spec

    def probe_dir(self, root: Path | None = None) -> Path:
        """The probe folder of the space under `root`, this run's by
        default."""
        return ((self.root if root is None else root) / "probes"
                / f"{self.space}-{self.spec.group}-probe")

    def ens_dir(self, root: Path | None = None) -> Path:
        """The ``ens`` directory of the space under `root`."""
        return ((self.root if root is None else root) / "analysis"
                / f"{self.space}-{self.spec.group}-ens")

    def table_file(self, root: Path | None = None) -> Path:
        """The ``allInOne`` table under `root`."""
        return ((self.root if root is None else root) / "allInOne"
                / f"allInOne-{self.spec.name}-{self.spec.group}"
                  "-equilProps-whole.csv")

    def copy_phase(self, phase: str, root: Path) -> None:
        """Copy one phase directory of this run under `root`."""
        shutil.copytree(self.root / phase, root / phase)


def _parse(spec: Any, whole: str) -> Any:
    """The parser of a whole, named without its topology suffix."""
    return spec.parser(f"{whole}.{spec.topology}", "whole", spec.group)


def _data_file(spec: Any, whole: str) -> Path:
    """The tier B data file of a whole, which may not exist."""
    return DATA / whole / f"{whole}.{spec.topology}.all.data.gz"


def _topology(spec: Any, whole: str, wholes: list[str]) -> Path:
    """The data file that opens a whole's polymer dump: its own when the
    repository holds it, else that of the crowder-free whole of the same
    space and replicate."""
    if _data_file(spec, whole).exists():
        return _data_file(spec, whole)
    info = _parse(spec, whole)
    (match,) = [
        other for other in wholes if _data_file(spec, other).exists()
        and getattr(_parse(spec, other), "ncrowd") == 0
        and getattr(_parse(spec, other), "space") == info.space
        and _parse(spec, other).ensemble_id == info.ensemble_id]
    return _data_file(spec, match)


def _run_tier_b(
    driver: ModuleType, root: Path, dumps: dict[str, Path],
) -> tuple[str, pd.DataFrame, list[warnings.WarningMessage]]:
    """Probe each tier B whole with the command, reduce the space with the
    capped table, and build the table into `root`; return the space, the
    table, and the warnings that building it gave."""
    spec = driver.STUDY.spec
    wholes = sorted(dumps)
    for whole in wholes:
        assert driver.main([
            "probe", "--dump", str(dumps[whole]),
            "--topology", str(_topology(spec, whole, wholes)),
            "--whole", whole, "--group", spec.group,
            "--out-root", str(root)]) == 0
    (space,) = {getattr(_parse(spec, whole), "space") for whole in wholes}
    (table,) = [table for table in driver.STUDY.analysis
                if table.group == spec.group]
    driver.reduce_space_dir(
        root / "probes" / f"{space}-{spec.group}-probe",
        table=_cap_autocorrelation_lags(table, 50))
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        built = driver.all_in_one(root, [space])
    return space, built, caught


@pytest.fixture(scope="module", params=["trans_foci_cub"])
def tier_b(request, tmp_path_factory) -> TierB:
    """One end-to-end run of each study's driver on its tier B wholes, the
    folders of ``tests/data/probe/`` that its whole glob matches."""
    driver = importlib.import_module(f"polyphys_lab.{request.param}.driver")
    spec = driver.STUDY.spec
    folder = tmp_path_factory.mktemp(f"{request.param}-dumps")
    dumps = {}
    for source in sorted(DATA.glob(spec.hierarchy)):
        packed = (source / f"{source.name}.{spec.topology}.{spec.group}"
                           ".last50.lammpstrj.gz")
        dumps[source.name] = folder / f"{source.name}.lammpstrj"
        with gzip.open(packed, "rb") as stream, \
                open(dumps[source.name], "wb") as plain:
            shutil.copyfileobj(stream, plain)
    root = tmp_path_factory.mktemp(f"{request.param}-root")
    space, table, caught = _run_tier_b(driver, root, dumps)
    return TierB(driver, dumps, root, space, sorted(dumps), table, caught)


def test_all_in_one_has_one_row_per_whole(tier_b):
    """The table has one row per tier B whole, under the whole's name."""
    assert sorted(tier_b.table["whole"]) == tier_b.wholes


def test_all_in_one_columns_are_the_stamps_then_the_equilibrium_columns(
        tier_b):
    """The stamps' columns come first, then the statistics, then phi."""
    stamps = pd.read_csv(tier_b.ens_dir()
                         / f"{tier_b.space}-{tier_b.spec.group}"
                           "-stamps-whole.csv")
    measured = [f"{_output(prop)}-{measure}"
                for prop in tier_b.spec.tseries_properties
                for measure in ("mean", "var", "sem")]

    assert list(tier_b.table.columns) == [
        *stamps.columns, *measured, "phi_bulk_c_round"]


def test_all_in_one_rows_carry_their_wholes_space_and_ensembles(tier_b):
    """Each row's space and ensembles are those its whole's name gives."""
    for row in tier_b.table.to_dict("records"):
        info = _parse(tier_b.spec, row["whole"])
        assert (row["space"], row["ensemble_long"], row["ensemble"]) == (
            info.space, info.ensemble_long, info.ensemble)


def _probed_series(tier_b: TierB, whole: str, prop: str) -> np.ndarray:
    """A whole's series of `prop`, as the probe wrote it."""
    name = f"{whole}.{tier_b.spec.topology}"
    return np.load(tier_b.probe_dir() / name
                   / f"{name}-{tier_b.spec.group}-{prop}.npy")


@pytest.mark.parametrize("measure, reduce", [
    pytest.param("mean", np.mean, id="mean"),
    pytest.param("var", lambda series: np.var(series, ddof=1), id="var"),
])
def test_all_in_one_mean_and_var_are_those_of_the_probed_series(
        tier_b, measure, reduce):
    """-mean and -var are the mean and ddof=1 variance of the probed series."""
    for row in tier_b.table.to_dict("records"):
        for prop in tier_b.spec.tseries_properties:
            # The series pass through a CSV of float64 values; the
            # tolerance is the one the tier C tests use for such values.
            np.testing.assert_allclose(
                row[f"{_output(prop)}-{measure}"],
                reduce(_probed_series(tier_b, row["whole"], prop)),
                rtol=1e-10, atol=1e-12)


def test_all_in_one_sem_is_non_negative_or_nan_with_a_warning(tier_b):
    """Each -sem is non-negative, or NaN with a short-series warning."""
    sems = tier_b.table[[column for column in tier_b.table.columns
                         if column.endswith("-sem")]].to_numpy(dtype=float)

    assert np.all(np.isnan(sems) | (sems >= 0))
    if np.isnan(sems).any():
        assert any(issubclass(caught.category, RuntimeWarning)
                   for caught in tier_b.caught)


def test_all_in_one_rounds_phi_bulk_c_to_a_multiple_of_the_divisor(tier_b):
    """phi_bulk_c_round is a multiple of the divisor within half a step."""
    step = tier_b.spec.divisor
    rounded = tier_b.table["phi_bulk_c_round"].to_numpy(dtype=float)
    phi = tier_b.table[tier_b.spec.crowder_attr].to_numpy(dtype=float)

    np.testing.assert_allclose(rounded / step, np.round(rounded / step),
                               rtol=0, atol=1e-9)
    assert np.all(np.abs(rounded - phi) <= step / 2 + 1e-12)


def test_driver_writes_each_phase_where_the_layout_says(tier_b):
    """Each phase goes where the layout says, and nothing else is written."""
    group, topology = tier_b.spec.group, tier_b.spec.topology
    probe_dir = tier_b.probe_dir()

    assert sorted(path.name for path in tier_b.root.iterdir()) == [
        "allInOne", "analysis", "probes"]
    assert [path.name for path in (tier_b.root / "probes").iterdir()] == [
        probe_dir.name]
    assert sorted(path.name for path in probe_dir.iterdir()) == [
        f"{whole}.{topology}" for whole in tier_b.wholes]
    for whole in tier_b.wholes:
        name = f"{whole}.{topology}"
        for item in (*tier_b.spec.tseries_properties, "stamps"):
            suffix = "csv" if item == "stamps" else "npy"
            assert (probe_dir / name / f"{name}-{group}-{item}.{suffix}"
                    ).is_file()
    assert sorted(path.name for path in (tier_b.root / "analysis").iterdir()
                  ) == [f"{tier_b.space}-{group}-ens",
                        f"{tier_b.space}-{group}-ensAvg"]
    assert sorted(path.name for path in (tier_b.root / "allInOne").iterdir()
                  ) == [tier_b.table_file().name, "allInOne-provenance.json"]


def test_all_in_one_csv_reads_back_as_the_returned_table(tier_b):
    """The saved table reads back equal to the table returned."""
    saved = pd.read_csv(tier_b.table_file())

    pd.testing.assert_frame_equal(saved, tier_b.table, check_dtype=False,
                                  rtol=1e-12, atol=0)


def test_all_in_one_writes_its_provenance_record(tier_b):
    """allInOne/ holds a record of the PolyPhys version that built it."""
    import polyphys

    record = tier_b.root / "allInOne" / "allInOne-provenance.json"

    assert json.loads(record.read_text()) == {
        "polyphys_version": polyphys.__version__}


def test_all_in_one_equals_all_in_one_wholes_on_the_same_ens_directories(
        tier_b):
    """Without a correction, the table is all_in_one_wholes's."""
    from polyphys.analyze.pipeline import all_in_one_wholes

    expected = all_in_one_wholes([tier_b.ens_dir()], tier_b.spec)

    pd.testing.assert_frame_equal(tier_b.table, expected)


def test_driver_gives_equal_tables_in_two_fresh_roots(tier_b, tmp_path):
    """A second run into a fresh root gives an equal table."""
    _, table, _ = _run_tier_b(tier_b.driver, tmp_path / "root", tier_b.dumps)

    pd.testing.assert_frame_equal(table, tier_b.table)


def _command(driver: ModuleType, *args: Any,
             cwd: Path) -> subprocess.CompletedProcess[str]:
    """Run a study's driver as a command in its own process."""
    return subprocess.run(
        [sys.executable, "-m", driver.__name__, *map(str, args)],
        cwd=cwd, capture_output=True, text=True, check=False)


def test_all_in_one_command_needs_only_the_files_reduce_space_wrote(
        tier_b, tmp_path):
    """all-in-one in its own process needs only the analysis phase."""
    tier_b.copy_phase("analysis", tmp_path)

    result = _command(tier_b.driver, "all-in-one", "--out-root", tmp_path,
                      "--space", tier_b.space, cwd=tmp_path)

    assert result.returncode == 0, result.stderr
    pd.testing.assert_frame_equal(
        pd.read_csv(tier_b.table_file(tmp_path)), tier_b.table,
        check_dtype=False, rtol=1e-12, atol=0)


def test_command_exits_non_zero_with_the_traceback_of_a_failure(
        tier_b, tmp_path):
    """A failing subcommand exits non-zero with its traceback on stderr."""
    tier_b.copy_phase("probes", tmp_path)
    prop = tier_b.spec.tseries_properties[0]
    name = f"{tier_b.wholes[0]}.{tier_b.spec.topology}"
    (tier_b.probe_dir(tmp_path) / name
     / f"{name}-{tier_b.spec.group}-{prop}.npy").unlink()

    result = _command(tier_b.driver, "reduce-space", "--probe-dir",
                      tier_b.probe_dir(tmp_path), cwd=tmp_path)

    assert result.returncode != 0
    assert "Traceback" in result.stderr
    assert "FileNotFoundError" in result.stderr and prop in result.stderr


@pytest.mark.parametrize("argv", [
    pytest.param([], id="no-command"),
    pytest.param(["probe"], id="probe-without-arguments"),
    pytest.param(["reduce-space"], id="reduce-space-without-a-folder"),
    pytest.param(["all-in-one", "--out-root", "root"],
                 id="all-in-one-without-a-space"),
    pytest.param(["probe", "--dump", "d", "--topology", "t", "--whole", "w",
                  "--group", "nogroup", "--out-root", "root"],
                 id="probe-of-an-unknown-group"),
])
def test_main_exits_2_on_a_usage_error(tier_b, argv):
    """A usage error exits with status 2."""
    with pytest.raises(SystemExit) as exit_info:
        tier_b.driver.main(argv)

    assert exit_info.value.code == 2


def test_reduce_space_names_a_whole_missing_a_property_before_writing(
        tier_b, tmp_path):
    """A whole without a property's file is named before any writing."""
    tier_b.copy_phase("probes", tmp_path)
    prop = tier_b.spec.tseries_properties[0]
    name = f"{tier_b.wholes[0]}.{tier_b.spec.topology}"
    (tier_b.probe_dir(tmp_path) / name
     / f"{name}-{tier_b.spec.group}-{prop}.npy").unlink()

    with pytest.raises(FileNotFoundError,
                       match=rf"{re.escape(name)}.*{prop}"):
        tier_b.driver.reduce_space_dir(tier_b.probe_dir(tmp_path))
    assert not (tmp_path / "analysis").exists()


def test_reduce_space_names_a_space_without_a_probe_folder(tier_b, tmp_path):
    """reduce-space names a space's missing probe folder."""
    probe_dir = tier_b.probe_dir(tmp_path)

    with pytest.raises(FileNotFoundError, match=re.escape(probe_dir.name)):
        tier_b.driver.reduce_space_dir(probe_dir)


def test_all_in_one_names_a_space_without_an_ens_directory(tier_b, tmp_path):
    """all-in-one names a space without an ens directory, writing nothing."""
    tier_b.copy_phase("analysis", tmp_path)
    shutil.rmtree(tier_b.ens_dir(tmp_path))

    with pytest.raises(FileNotFoundError, match=tier_b.space):
        tier_b.driver.all_in_one(tmp_path, [tier_b.space])
    assert not (tmp_path / "allInOne").exists()


def test_all_in_one_names_a_property_without_files(tier_b, tmp_path):
    """all-in-one names a time series whose ens files are missing."""
    tier_b.copy_phase("analysis", tmp_path)
    prop = tier_b.spec.tseries_properties[0]
    for path in tier_b.ens_dir(tmp_path).glob(
            f"*-{tier_b.spec.group}-{prop}.csv"):
        path.unlink()

    with pytest.raises(FileNotFoundError, match=prop):
        tier_b.driver.all_in_one(tmp_path, [tier_b.space])


def test_all_in_one_names_a_whole_in_the_stamps_but_not_in_a_property_file(
        tier_b, tmp_path):
    """all-in-one names a whole of the stamps missing from a series file."""
    tier_b.copy_phase("analysis", tmp_path)
    prop, whole = tier_b.spec.tseries_properties[0], tier_b.wholes[0]
    (path,) = [path for path in tier_b.ens_dir(tmp_path).glob(
        f"*-{tier_b.spec.group}-{prop}.csv")
        if whole in pd.read_csv(path).columns]
    pd.read_csv(path).drop(columns=whole).to_csv(path, index=False)

    with pytest.raises(ValueError, match=re.escape(whole)):
        tier_b.driver.all_in_one(tmp_path, [tier_b.space])


@pytest.mark.parametrize("suffix", [".gz", ".bz2"])
def test_probe_refuses_a_compressed_dump(tier_b, tmp_path, suffix):
    """A .gz or .bz2 dump is refused, naming the extraction stage."""
    whole = tier_b.wholes[0]
    dump = tmp_path / f"{whole}.lammpstrj{suffix}"
    dump.write_bytes(b"")

    with pytest.raises(ValueError, match="extraction stage.*3-extract"):
        tier_b.driver.probe_whole(
            dump, _topology(tier_b.spec, whole, tier_b.wholes), whole,
            tier_b.spec.group, tmp_path / "root")
    assert not (tmp_path / "root").exists()


@pytest.mark.parametrize("marker", ["folder", "file"])
def test_probe_refuses_an_output_root_inside_a_git_working_tree(
        tier_b, tmp_path, marker):
    """probe refuses a root under .git, a folder or a worktree's file."""
    repo = tmp_path / "repo"
    repo.mkdir()
    if marker == "folder":
        (repo / ".git").mkdir()
    else:
        (repo / ".git").write_text("gitdir: elsewhere\n")
    whole = tier_b.wholes[0]

    with pytest.raises(ValueError, match="git working tree"):
        tier_b.driver.probe_whole(
            tier_b.dumps[whole], _topology(tier_b.spec, whole, tier_b.wholes),
            whole, tier_b.spec.group, repo / "out")
    assert sorted(path.name for path in repo.iterdir()) == [".git"]


def test_reduce_space_refuses_a_root_inside_a_git_working_tree(
        tier_b, tmp_path):
    """reduce-space refuses a root inside a git working tree."""
    (tmp_path / ".git").mkdir()
    tier_b.copy_phase("probes", tmp_path)

    with pytest.raises(ValueError, match="git working tree"):
        tier_b.driver.reduce_space_dir(tier_b.probe_dir(tmp_path))
    assert not (tmp_path / "analysis").exists()


def test_all_in_one_refuses_a_root_inside_a_git_working_tree(
        tier_b, tmp_path):
    """all-in-one refuses a root inside a git working tree."""
    (tmp_path / ".git").mkdir()
    tier_b.copy_phase("analysis", tmp_path)

    with pytest.raises(ValueError, match="git working tree"):
        tier_b.driver.all_in_one(tmp_path, [tier_b.space])
    assert not (tmp_path / "allInOne").exists()


# The topology of a polymer dump


def _uncrowded(tier_b: TierB) -> str:
    """The first tier B whole whose data file is in the repository."""
    return next(whole for whole in tier_b.wholes
                if _data_file(tier_b.spec, whole).exists())


def _with_crowders(data: Any) -> Any:
    """The data with three crowders added after the polymer."""
    n_atoms, added = len(data.ids), 3
    return dataclasses.replace(
        data,
        ids=np.concatenate([data.ids, n_atoms + np.arange(1, added + 1)]),
        types=np.concatenate([data.types, np.full(added, data.n_atom_types)]),
        positions=np.vstack([data.positions, np.zeros((added, 3))]),
        mol_ids=np.concatenate([data.mol_ids, np.zeros(added, dtype=int)]),
        image_flags=None if data.image_flags is None else np.vstack(
            [data.image_flags, np.zeros((added, 3), dtype=int)]),
        velocities=None)


def test_probe_reduces_a_data_file_to_the_atoms_of_the_dump(
        tier_b, tmp_path):
    """Extra atoms in the data file leave the probe files unchanged."""
    from polyphys.simulate.data import read_data, write_data

    whole = _uncrowded(tier_b)
    own = _data_file(tier_b.spec, whole)
    crowded = write_data(_with_crowders(read_data(own)),
                         tmp_path / "crowded.data")
    tier_b.driver.probe_whole(tier_b.dumps[whole], own, whole,
                              tier_b.spec.group, tmp_path / "own")

    tier_b.driver.probe_whole(tier_b.dumps[whole], crowded, whole,
                              tier_b.spec.group, tmp_path / "crowded")

    files = sorted((tmp_path / "own").rglob("*.npy"))
    assert files
    for path in files:
        np.testing.assert_array_equal(
            np.load(tmp_path / "crowded" / path.relative_to(tmp_path / "own")),
            np.load(path))


def _without_last_atom(data: Any) -> Any:
    """The data without its atom of the highest ID and that atom's bonds."""
    last = data.ids.max()
    kept = data.ids != last
    bonds = data.bonds[~np.isin(data.bonds[:, 1:], last).any(axis=1)]
    return dataclasses.replace(
        data, ids=data.ids[kept], types=data.types[kept],
        positions=data.positions[kept], mol_ids=data.mol_ids[kept],
        image_flags=None if data.image_flags is None
        else data.image_flags[kept],
        velocities=None, bonds=bonds)


def _without_a_bond(data: Any) -> Any:
    """The data without its first bond."""
    return dataclasses.replace(data, bonds=data.bonds[1:], velocities=None)


@pytest.mark.parametrize("check, broken", [
    pytest.param(1, _without_last_atom, id="1-a-dump-atom-not-in-the-data"),
    pytest.param(2, None, id="2-a-data-file-that-does-not-open"),
    pytest.param(3, _without_a_bond, id="3-a-ring-without-a-bond"),
])
def test_probe_names_the_whole_and_the_failed_topology_check(
        tier_b, tmp_path, check, broken):
    """A failed topology check is named with the whole, before writing."""
    from polyphys.simulate.data import read_data, write_data

    whole = _uncrowded(tier_b)
    path = tmp_path / "broken.data"
    if broken is None:
        path.write_text("not a LAMMPS data file\n")
    else:
        write_data(broken(read_data(_data_file(tier_b.spec, whole))), path)

    with pytest.raises(_shared().TopologyCheckError,
                       match=rf"{re.escape(whole)}.*check {check}"):
        tier_b.driver.probe_whole(tier_b.dumps[whole], path, whole,
                                  tier_b.spec.group, tmp_path / "root")
    assert not (tmp_path / "root").exists()
