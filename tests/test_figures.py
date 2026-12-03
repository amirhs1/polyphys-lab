"""Tests of :mod:`polyphys_lab.figures` on made-up tables.

Every figure is drawn with the Agg backend and closed after its test, and
matplotlib's settings are restored. Every test runs with ``usetex=False``
but the last, which needs ``latex`` and is skipped without it. Expected
values are worked out by hand from the made-up tables, or are seaborn's
and matplotlib's own definitions of the settings a preset names; the test
of the usetex font list is a consistency check against the installed
matplotlib, with no reference value.
"""
import importlib
import shutil
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Any, cast

import matplotlib
import pandas as pd
import pytest

matplotlib.use("Agg")

import matplotlib.pyplot as plt  # noqa: E402
import seaborn as sns  # noqa: E402
from matplotlib.colors import to_hex  # noqa: E402
from matplotlib.texmanager import TexManager  # noqa: E402
from matplotlib.typing import RcKeyType  # noqa: E402

from polyphys_lab import figures  # noqa: E402

NO_MARKER = ("None", "", " ", None)


@pytest.fixture(autouse=True)
def clean_state(monkeypatch: pytest.MonkeyPatch) -> Iterator[None]:
    """Close every figure and restore matplotlib's settings and the last
    applied preset after each test."""
    monkeypatch.setitem(figures._applied, "preset",
                        figures._applied["preset"])
    yield
    plt.close("all")
    matplotlib.rcdefaults()


@pytest.fixture
def latex_found(monkeypatch: pytest.MonkeyPatch) -> None:
    """Make the lookup of ``latex`` on the PATH succeed, for a test that
    applies a style with usetex but draws no text."""
    monkeypatch.setattr(shutil, "which", lambda name: name)


@pytest.fixture
def two_lines() -> pd.DataFrame:
    """Two hue groups over x = 1, 2, 3 whose errors differ: ``a`` at y = 1
    with errors 0.1, 0.2, 0.3, and ``b`` at y = 2 with errors 0.5. The
    rows of ``b`` come first."""
    return pd.DataFrame({
        "x": [1, 2, 3, 1, 2, 3],
        "y": [2.0, 2.0, 2.0, 1.0, 1.0, 1.0],
        "err": [0.5, 0.5, 0.5, 0.1, 0.2, 0.3],
        "h": ["b", "b", "b", "a", "a", "a"],
    })


def _data_lines(ax: Any) -> list[Any]:
    """The lines of `ax` that hold points: seaborn also draws its legend
    entries as empty lines."""
    return [line for line in ax.lines if len(line.get_xdata()) > 0]


# use_style


def test_use_style_talk_sets_its_preset() -> None:
    """use_style('talk') sets seaborn's 'talk' context at font_scale 2,
    the 'ticks' style, the 'flare' palette, and the preset's own
    settings."""
    figures.use_style("talk", usetex=False)

    params = matplotlib.rcParams
    for key, value in sns.plotting_context("talk", font_scale=2).items():
        assert params[cast(RcKeyType, key)] == value, key
    own = {"axes.facecolor", "axes.grid", "font.family"}
    for key, value in sns.axes_style("ticks").items():
        if key not in own:
            assert params[cast(RcKeyType, key)] == value, key
    colors = matplotlib.rcParams["axes.prop_cycle"].by_key()["color"]
    assert [to_hex(color) for color in colors] == sns.color_palette(
        "flare").as_hex()
    assert matplotlib.rcParams["text.usetex"] is False
    assert matplotlib.rcParams["mathtext.default"] == "regular"
    assert matplotlib.rcParams["font.family"] == ["serif"]
    assert matplotlib.rcParams["axes.facecolor"] == "aliceblue"
    assert matplotlib.rcParams["axes.grid"] is True
    assert matplotlib.rcParams["axes.grid.axis"] == "both"


def test_use_style_does_not_depend_on_what_came_before() -> None:
    """use_style('paper') after a 'talk' call with its own font and
    settings gives the same settings as 'paper' alone, and a second call
    changes nothing."""
    figures.use_style("paper", usetex=False)
    alone = dict(matplotlib.rcParams)

    figures.use_style("talk", usetex=False, font="sans-serif",
                      rc={"axes.titlelocation": "left"})
    figures.use_style("paper", usetex=False)
    figures.use_style("paper", usetex=False)

    assert dict(matplotlib.rcParams) == alone
    assert matplotlib.rcParams["axes.facecolor"] == "white"
    assert matplotlib.rcParams["axes.grid"] is False


def test_use_style_registers_the_truncated_colormaps() -> None:
    """The two truncated colormaps run from rocket_r at 0.05 and flare at
    0.1 to each map's own end."""
    figures.use_style(usetex=False)

    rocket = sns.color_palette("rocket_r", as_cmap=True)
    flare = sns.color_palette("flare", as_cmap=True)
    rocket_cut = matplotlib.colormaps["rocket_r_cmap_cut"]
    flare_cut = matplotlib.colormaps["flare_cmap_cut"]
    # Each end is one sampled color, so the match is exact up to float
    # rounding.
    assert rocket_cut(0.0) == pytest.approx(rocket(0.05), abs=1e-12)
    assert rocket_cut(1.0) == pytest.approx(rocket(1.0), abs=1e-12)
    assert flare_cut(0.0) == pytest.approx(flare(0.1), abs=1e-12)
    assert flare_cut(1.0) == pytest.approx(flare(1.0), abs=1e-12)


def test_use_style_needs_latex_for_usetex(
        monkeypatch: pytest.MonkeyPatch) -> None:
    """usetex=True without latex on the PATH raises RuntimeError naming
    usetex=False."""
    monkeypatch.setattr(shutil, "which", lambda name: None)

    with pytest.raises(RuntimeError, match="usetex=False"):
        figures.use_style(usetex=True)


def test_use_style_refuses_an_unknown_preset() -> None:
    """An unknown context raises ValueError naming the presets."""
    with pytest.raises(ValueError, match="'paper', 'talk'"):
        figures.use_style("poster", usetex=False)


@pytest.mark.usefixtures("latex_found")
def test_use_style_takes_a_latex_font() -> None:
    """Under usetex, 'Times' in any case sets the serif family with Times
    first, and 'Times New Roman' raises ValueError listing the 16
    names."""
    figures.use_style(usetex=True, font="times")

    assert matplotlib.rcParams["font.family"] == ["serif"]
    assert matplotlib.rcParams["font.serif"][0] == "Times"
    with pytest.raises(ValueError, match="Palatino.*Zapf Chancery"):
        figures.use_style(usetex=True, font="Times New Roman")


def test_use_style_refuses_a_missing_font() -> None:
    """Without usetex, a font matplotlib cannot find raises ValueError
    naming it, instead of falling back to DejaVu Sans."""
    with pytest.raises(ValueError, match="No Such Font Xyz"):
        figures.use_style(usetex=False, font="No Such Font Xyz")


def test_use_style_applies_rc_last() -> None:
    """A setting in rc wins over the preset's, and an unknown key raises
    KeyError."""
    figures.use_style(usetex=False, rc={"axes.facecolor": "red"})

    assert matplotlib.rcParams["axes.facecolor"] == "red"
    with pytest.raises(KeyError, match="font_family"):
        figures.use_style(usetex=False, rc={"font_family": "serif"})


def test_tex_fonts_are_matplotlibs() -> None:
    """The 16 usetex fonts and their families are those matplotlib's
    TexManager maps to LaTeX packages."""
    preambles = getattr(TexManager, "_font_preambles")
    types = getattr(TexManager, "_font_types")
    assert set(figures.TEX_FONTS) == set(preambles)
    for key, (name, family) in figures.TEX_FONTS.items():
        assert name.lower() == key
        assert types.get(key, key) == family


@pytest.mark.skipif(shutil.which("latex") is None, reason="needs latex")
def test_use_style_embeds_the_latex_font(tmp_path: Path) -> None:
    """With latex, a figure saved under font='Times' embeds Times
    (NimbusRomNo9L), not Computer Modern."""
    figures.use_style(usetex=True, font="Times")
    fig = plt.figure()
    fig.text(0.5, 0.5, r"Radius $R_g$")

    path = figures.save(fig, "times", tmp_path)

    assert b"NimbusRomNo9L" in path.read_bytes()


# line_grid and dist_grid


def test_line_grid_draws_one_line_per_hue_in_each_panel() -> None:
    """Two col and three row values give a 3 x 2 grid with one line per
    hue level in each panel."""
    data = pd.DataFrame([
        {"x": x, "y": float(x + r), "h": h, "c": c, "r": r}
        for c in (1, 2) for r in (1, 2, 3) for h in ("a", "b")
        for x in (0, 1)])

    grid = figures.line_grid(data, "x", "y", hue="h", col="c", row="r")

    assert grid.axes.shape == (3, 2)
    assert [len(_data_lines(ax)) for ax in grid.axes.flat] == [2] * 6


def test_line_grid_bands_follow_their_own_rows(
        two_lines: pd.DataFrame) -> None:
    """Each line's band spans its own group's y - error to y + error, in
    the line's color."""
    expected = {1.0: ([0.9, 0.8, 0.7], [1.1, 1.2, 1.3]),
                2.0: ([1.5, 1.5, 1.5], [2.5, 2.5, 2.5])}

    grid = figures.line_grid(two_lines, "x", "y", hue="h", error="err")

    ax = grid.axes.flat[0]
    lines = _data_lines(ax)
    assert len(ax.collections) == len(lines) == 2
    for line, band in zip(lines, ax.collections):
        lower, upper = expected[float(line.get_ydata()[0])]
        vertices = band.get_paths()[0].vertices
        for x, low, high in zip((1.0, 2.0, 3.0), lower, upper):
            at_x = vertices[vertices[:, 0] == x, 1]
            assert at_x.min() == pytest.approx(low, abs=1e-12)
            assert at_x.max() == pytest.approx(high, abs=1e-12)
        assert to_hex(band.get_facecolor()[0]) == to_hex(line.get_color())


def test_line_grid_draws_no_band_without_error(
        two_lines: pd.DataFrame) -> None:
    """Without error, no band is drawn."""
    grid = figures.line_grid(two_lines, "x", "y", hue="h")

    assert [len(ax.collections) for ax in grid.axes.flat] == [0]


def test_line_grid_refuses_two_rows_at_one_point(
        two_lines: pd.DataFrame) -> None:
    """Two rows that share x and hue raise ValueError naming the
    columns."""
    data = pd.concat([two_lines, two_lines.iloc[[0]]])

    with pytest.raises(ValueError, match="x, h"):
        figures.line_grid(data, "x", "y", hue="h")


def test_line_grid_refuses_seaborns_error(
        two_lines: pd.DataFrame) -> None:
    """Passing errorbar raises TypeError pointing to error=."""
    with pytest.raises(TypeError, match="error="):
        figures.line_grid(two_lines, "x", "y", hue="h", errorbar="se")


def test_line_grid_names_a_missing_error_column(
        two_lines: pd.DataFrame) -> None:
    """An error column that is not in the table raises KeyError naming
    it."""
    with pytest.raises(KeyError, match="sem"):
        figures.line_grid(two_lines, "x", "y", hue="h", error="sem")


def test_line_grid_labels_from_the_merged_map() -> None:
    """The axis labels, the legend title, and the facet titles come from
    LABELS and the labels given; an unlabeled column keeps its name."""
    data = pd.DataFrame({
        "phi_bulk_c_round": [0.1, 0.2, 0.1, 0.2],
        "value": [1.0, 2.0, 3.0, 4.0],
        "space": ["ns400nl5al5ac1"] * 4,
        "nc": [1, 1, 2, 2],
    })

    grid = figures.line_grid(data, "phi_bulk_c_round", "value",
                             hue="space", col="nc",
                             labels={"value": "V", "space": "Space"})

    assert grid.axes[0, 0].get_xlabel() == r"$\phi_c$"
    assert grid.axes[0, 0].get_ylabel() == "V"
    assert grid.axes[0, 0].get_title() == "nc = 1"
    assert grid.legend is not None
    assert grid.legend.get_title().get_text() == "Space"


def test_line_grid_labels_each_property_row() -> None:
    """With row='property' and y='value', each row's y label is its
    property's label."""
    data = pd.DataFrame({
        "x": [1, 2, 1, 2],
        "value": [1.0, 2.0, 3.0, 4.0],
        "property": ["gyrMon", "gyrMon", "shapeMon", "shapeMon"],
    })

    grid = figures.line_grid(data, "x", "value", row="property")

    labels = [ax.get_ylabel() for ax in grid.axes[:, 0]]
    assert labels == [r"$R_g$", r"$S$"]


def test_line_grid_moves_the_legend_into_the_first_panel(
        two_lines: pd.DataFrame) -> None:
    """legend_in leaves no figure legend and puts one in the top-left
    panel; without a legend, it raises."""
    grid = figures.line_grid(two_lines, "x", "y", hue="h",
                             legend_in="upper left")

    assert grid.figure.legends == []
    assert grid.axes.flat[0].get_legend() is not None
    with pytest.raises(ValueError, match="no legend"):
        figures.line_grid(two_lines, "x", "y", hue="h", legend=False,
                          legend_in="upper left")


def test_line_grid_height_follows_the_preset() -> None:
    """After use_style('paper'), a grid of three rows is three times the
    preset's 2.25 high."""
    figures.use_style("paper", usetex=False)
    data = pd.DataFrame({"x": [1, 2] * 3, "y": [1.0] * 6,
                         "r": [1, 1, 2, 2, 3, 3]})

    grid = figures.line_grid(data, "x", "y", row="r")

    assert grid.figure.get_size_inches()[1] == pytest.approx(3 * 2.25)


def test_grids_tell_styles_apart_their_own_way() -> None:
    """With style, line_grid draws markers on solid lines, and dist_grid
    draws dashes with no markers."""
    data = pd.DataFrame({"x": [1, 2, 1, 2], "y": [1.0, 2.0, 3.0, 4.0],
                         "s": ["p", "p", "q", "q"]})

    lines = _data_lines(
        figures.line_grid(data, "x", "y", style="s").axes.flat[0])
    dists = _data_lines(
        figures.dist_grid(data, "x", "y", style="s").axes.flat[0])

    assert all(line.get_marker() not in NO_MARKER for line in lines)
    assert {line.get_linestyle() for line in lines} == {"-"}
    assert all(line.get_marker() in NO_MARKER for line in dists)
    assert "--" in {line.get_linestyle() for line in dists}


# save


def test_save_writes_a_pdf(tmp_path: Path) -> None:
    """save writes a PDF at <folder>/<name>.pdf and returns that path."""
    fig = plt.figure()

    path = figures.save(fig, "chain-size", tmp_path)

    assert path == tmp_path / "chain-size.pdf"
    assert path.read_bytes().startswith(b"%PDF")


@pytest.mark.parametrize("name, folder, error", [
    pytest.param("chain", "missing", FileNotFoundError, id="no-folder"),
    pytest.param("viz/chain", ".", ValueError, id="separator"),
    pytest.param("chain.pdf", ".", ValueError, id="suffix"),
])
def test_save_refuses_a_bad_target(tmp_path: Path, name: str, folder: str,
                                   error: type[Exception]) -> None:
    """save refuses a missing folder, and a name with a separator or a
    suffix."""
    with pytest.raises(error):
        figures.save(plt.figure(), name, tmp_path / folder)


# The module and its labels


def test_figures_needs_seaborn_and_tables_does_not(
        monkeypatch: pytest.MonkeyPatch) -> None:
    """Without seaborn, importing polyphys_lab.figures raises ImportError
    naming the figures extra, and polyphys_lab.tables still imports."""
    monkeypatch.setitem(sys.modules, "seaborn", None)
    monkeypatch.delitem(sys.modules, "polyphys_lab.figures")
    monkeypatch.delitem(sys.modules, "polyphys_lab.tables",
                        raising=False)

    with pytest.raises(ImportError, match=r"\[figures\]"):
        importlib.import_module("polyphys_lab.figures")
    importlib.import_module("polyphys_lab.tables")


@pytest.mark.parametrize("key", sorted(figures.LABELS))
def test_labels_render_with_mathtext(key: str) -> None:
    """Every label of LABELS renders with mathtext."""
    fig = plt.figure()
    fig.text(0.5, 0.5, figures.LABELS[key])

    fig.canvas.draw()
