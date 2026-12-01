"""
The lab's house style and its figure functions.

:func:`use_style` applies one of two presets, ``'talk'`` and ``'paper'``.
:func:`line_grid` draws a grid of line plots from a table with one row per
point, with an error band per line; :func:`dist_grid` does the same for
distributions and profiles. :func:`save` writes a figure as a PDF.
:data:`LABELS` maps the shared column names to axis labels.

The module needs seaborn, which the ``figures`` extra installs:
``python -m pip install -e '.[figures]'`` from the repository root.
"""
import os
import shutil
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType
from typing import Any, Literal, cast

import matplotlib as mpl
import numpy as np
import pandas as pd
from matplotlib import font_manager
from matplotlib.figure import Figure
from matplotlib.typing import RcKeyType
from polyphys.manage.types import Pathish
from polyphys.viz.colors import truncate_colormap
from polyphys.viz.helpers import band_under_lines, move_legend_to_axes

try:
    import seaborn as sns
except ImportError as error:
    raise ImportError(
        "polyphys_lab.figures needs seaborn; install the figures extra "
        "with python -m pip install -e '.[figures]' from the repository "
        "root.") from error

__all__ = ["LABELS", "use_style", "line_grid", "dist_grid", "save"]

LABELS: Mapping[str, str] = MappingProxyType({
    "phi_bulk_c": r"$\phi_c$",
    "phi_bulk_c_round": r"$\phi_c$",
    "dcrowd": r"$a_c/a_m$",
    "dcyl": r"$D/a_m$",
    "time": r"$\hat{t}$",
    "t_index": r"$\hat{t}=t/\delta t$",
    "bin_center": r"$r$",
    "genomic_distance": r"$\Delta n$",
    "gyrMon": r"$R_g$",
    "asphericityMon": r"$\Delta$",
    "shapeMon": r"$S$",
    "transSizeMon": r"$R_{\perp}$",
    "fsdMon": r"$L$",
})
"""The axis labels of the column names that every study shares, in
mathtext; a study adds its own attributes when it uses them."""

PALETTE = "flare"
"""The theme palette, and the palette a hue is sampled from."""

SHAREY = "row"
"""How the panels share their y axes: within each row."""

ALPHA = 0.8
"""The opacity of the lines."""

TEX_FONTS: Mapping[str, tuple[str, str]] = MappingProxyType({
    "serif": ("serif", "serif"),
    "sans-serif": ("sans-serif", "sans-serif"),
    "cursive": ("cursive", "cursive"),
    "monospace": ("monospace", "monospace"),
    "times": ("Times", "serif"),
    "palatino": ("Palatino", "serif"),
    "bookman": ("Bookman", "serif"),
    "new century schoolbook": ("New Century Schoolbook", "serif"),
    "charter": ("Charter", "serif"),
    "computer modern roman": ("Computer Modern Roman", "serif"),
    "helvetica": ("Helvetica", "sans-serif"),
    "avant garde": ("Avant Garde", "sans-serif"),
    "computer modern sans serif": ("Computer Modern Sans Serif",
                                   "sans-serif"),
    "zapf chancery": ("Zapf Chancery", "cursive"),
    "courier": ("Courier", "monospace"),
    "computer modern typewriter": ("Computer Modern Typewriter",
                                   "monospace"),
})
"""The fonts matplotlib can use under ``text.usetex``, by lowercase name:
each font's spelling and its family. The four families come first. The
list is that of ``TexManager._font_preambles`` and ``_font_types`` in
``matplotlib/texmanager.py`` (matplotlib 3.11.2); any other name falls
back to Computer Modern with only a log line."""

FONT_FAMILIES = ("serif", "sans-serif", "cursive", "fantasy", "monospace")
"""The generic font families matplotlib knows without ``text.usetex``."""

COLORMAPS = {
    "rocket_r_cmap_cut": ("rocket_r", 0.05, 1.0, 256),
    "flare_cmap_cut": ("flare", 0.1, 1.0, 1000),
}
"""The truncated colormaps :func:`use_style` registers: name, seaborn
colormap, the kept range of its domain, and the number of colors."""


@dataclass(frozen=True)
class _Preset:
    """The values of one style preset."""

    context: Literal["talk", "paper"]
    font_scale: float
    facecolor: str
    grid: bool
    height: float
    aspect: float


PRESETS: Mapping[str, _Preset] = MappingProxyType({
    "talk": _Preset(context="talk", font_scale=2.0, facecolor="aliceblue",
                    grid=True, height=4.0, aspect=1.618),
    "paper": _Preset(context="paper", font_scale=1.2, facecolor="white",
                     grid=False, height=2.25, aspect=1.0),
})
"""The style presets by name."""

_applied = {"preset": "talk"}


def use_style(context: str = "talk", *, usetex: bool = True,
              font: str = "serif",
              rc: Mapping[str, Any] | None = None) -> None:
    """
    Apply a style preset, then a font, then any other settings.

    It first restores matplotlib's defaults and then calls
    :func:`seaborn.set_theme`, so the result does not depend on what was
    applied before, and a second call changes nothing. Every preset has
    seaborn's ``'ticks'`` style, the ``'flare'`` palette, and
    ``mathtext.default: 'regular'``:

    ==================  ===============  ===========
    Setting             ``'talk'``       ``'paper'``
    ==================  ===============  ===========
    seaborn context     ``'talk'``       ``'paper'``
    ``font_scale``      2                1.2
    ``axes.facecolor``  ``'aliceblue'``  ``'white'``
    ``axes.grid``       ``True``         ``False``
    grid ``height``     4                2.25
    grid ``aspect``     1.618            1
    ==================  ===============  ===========

    The grid size is the default of :func:`line_grid` and
    :func:`dist_grid`. It also registers two truncated colormaps,
    ``'rocket_r_cmap_cut'`` (``rocket_r`` over ``[0.05, 1]``) and
    ``'flare_cmap_cut'`` (``flare`` over ``[0.1, 1]``, 1,000 colors).

    Parameters
    ----------
    context : {'talk', 'paper'}, default 'talk'
        The preset.
    usetex : bool, default True
        Typeset the text with LaTeX, which must be on the ``PATH``.
    font : str, default 'serif'
        A font family or a font. With `usetex`, one of the 16 names of
        :data:`TEX_FONTS`, in any case: a family, or a font, which sets
        its family and comes first in that family's list (``'Times'``
        gives ``font.family: 'serif'`` and ``font.serif`` starting with
        ``'Times'``). Without `usetex`, a family or any font matplotlib
        finds on the machine.
    rc : mapping, optional
        Matplotlib settings applied last, such as ``{'xtick.direction':
        'in'}``.

    Raises
    ------
    ValueError
        If `context` names no preset, or if matplotlib cannot use `font`,
        which it would otherwise replace with only a log line: under
        `usetex`, the message lists the 16 names.
    RuntimeError
        If `usetex` is true and there is no ``latex`` on the ``PATH``.
    KeyError
        If `rc` has a key that is not a matplotlib setting, such as
        ``'font_family'``; matplotlib raises it.

    Notes
    -----
    It never passes settings through :func:`seaborn.plotting_context`,
    which keeps only its own keys and drops the rest without a word.
    """
    if context not in PRESETS:
        raise ValueError(
            f"context must be one of {sorted(PRESETS)}, got {context!r}")
    preset = PRESETS[context]
    if usetex and shutil.which("latex") is None:
        raise RuntimeError(
            "usetex=True needs LaTeX, and there is no latex on the PATH; "
            "install a TeX distribution or pass usetex=False")
    family, first = _resolve_font(font, usetex)
    mpl.rcdefaults()
    sns.set_theme(
        context=preset.context, style="ticks", palette=PALETTE,
        font=family, font_scale=preset.font_scale,
        rc={"text.usetex": usetex, "mathtext.default": "regular",
            "axes.facecolor": preset.facecolor, "axes.grid": preset.grid,
            "axes.grid.axis": "both"})
    if first is not None:
        key = cast(RcKeyType, f"font.{family}")
        mpl.rcParams[key] = [first, *(name for name in mpl.rcParams[key]
                                      if name.lower() != first.lower())]
    for setting, value in (rc or {}).items():
        mpl.rcParams[cast(RcKeyType, setting)] = value
    for name, (base, lower, upper, n) in COLORMAPS.items():
        cmap = truncate_colormap(sns.color_palette(base, as_cmap=True),
                                 lower, upper, n=n)
        if name in mpl.colormaps:
            mpl.colormaps.unregister(name)
        mpl.colormaps.register(cmap, name=name)
    _applied["preset"] = context


def _resolve_font(font: str, usetex: bool) -> tuple[str, str | None]:
    """Return the ``font.family`` value for `font` and, for a font that is
    not a family under `usetex`, the name to put first in its family's
    list."""
    if usetex:
        if font.lower() not in TEX_FONTS:
            names = ", ".join(name for name, _ in TEX_FONTS.values())
            raise ValueError(
                f"with usetex=True, matplotlib can use only these fonts, in "
                f"any case: {names}; got {font!r}")
        name, family = TEX_FONTS[font.lower()]
        return family, None if name == family else name
    if font.lower() in FONT_FAMILIES:
        return font.lower(), None
    try:
        font_manager.findfont(font_manager.FontProperties(family=[font]),
                              fallback_to_default=False)
    except ValueError:
        raise ValueError(
            f"matplotlib finds no font {font!r} on this machine") from None
    return font, None


def line_grid(data: pd.DataFrame, x: str, y: str, *, hue: str | None = None,
              col: str | None = None, row: str | None = None,
              style: str | None = None, error: str | None = None,
              labels: Mapping[str, str] | None = None,
              legend_in: str | None = None,
              **relplot_kwargs: Any) -> sns.FacetGrid:
    """
    Draw a grid of line plots, one line per group, with error bands.

    It calls :func:`seaborn.relplot` with ``kind='line'`` once, with
    seaborn's own error and aggregation off (``errorbar=None``,
    ``estimator=None``): every line goes through its rows' values. So
    `data` must have one row per point; a table of wholes goes through
    :func:`polyphys_lab.tables.ensemble_mean` first.

    Parameters
    ----------
    data : pandas.DataFrame
        One row per point.
    x, y : str
        The columns of the axes.
    hue, col, row, style : str, optional
        The columns that set each line's color, the grid's columns and
        rows, and each line's markers or dashes.
    error : str, optional
        The column of each point's error, a half-width: one standard error
        as the lab's tables give it. Each line gets a band from ``y -
        error`` to ``y + error`` at its own points, in its color, drawn
        from its own group of rows; a NaN error leaves a gap. Without it,
        no band is drawn.
    labels : mapping, optional
        Labels merged over :data:`LABELS`. The axis labels, every legend
        text and title that equals a key, and the facet titles, ``<label>
        = <value>``, use the merged map; a column without a label keeps
        its name. When `y` is ``'value'`` and `row` is ``'property'``,
        each row's y label is its property's label.
    legend_in : str, optional
        A legend location, such as ``'upper left'``: the legend moves into
        the top-left panel there. Otherwise it stays where seaborn puts
        it.
    **relplot_kwargs
        Passed to :func:`seaborn.relplot`, over these defaults: the
        ``height`` and ``aspect`` of the preset :func:`use_style` last
        applied (``'talk'`` if none), ``facet_kws`` with ``sharex=True``,
        ``sharey='row'``, and ``legend_out=True``, ``alpha=0.8``,
        ``legend='full'``, the ``'flare'`` palette sampled at the number of
        hue levels, and, with `style`, ``markers=True`` and
        ``dashes=False``.

    Returns
    -------
    seaborn.FacetGrid
        The grid; nothing is saved or closed.

    Raises
    ------
    TypeError
        If ``errorbar`` or ``estimator`` is passed: the error comes from
        `error`.
    KeyError
        If `error` is not a column of `data`.
    ValueError
        If two rows share `x` and every given grouping column (`hue`,
        `col`, `row`, `style`, and ``size`` or ``units`` when passed),
        naming those columns; or if `legend_in` is given and the grid has
        no legend.

    Notes
    -----
    Time and memory are :math:`O(n_\\mathrm{rows})` beyond seaborn's own
    drawing; pairing each line with its rows is :math:`O(n_\\mathrm{lines}
    \\, n_\\mathrm{groups}\\, n_\\mathrm{points})` per panel.
    """
    return _grid(data, x, y, hue=hue, col=col, row=row, style=style,
                 error=error, labels=labels, legend_in=legend_in,
                 markers=True, dashes=False, relplot_kwargs=relplot_kwargs)


def dist_grid(data: pd.DataFrame, x: str, y: str, *, hue: str | None = None,
              col: str | None = None, row: str | None = None,
              style: str | None = None, error: str | None = None,
              labels: Mapping[str, str] | None = None,
              legend_in: str | None = None,
              **relplot_kwargs: Any) -> sns.FacetGrid:
    """
    Draw a grid of distributions or profiles, as :func:`line_grid` does.

    It takes the same arguments and has the same defaults, except one:
    with `style`, the lines are told apart by their dashes, with no
    markers (``markers=False``, ``dashes=True``).

    Returns
    -------
    seaborn.FacetGrid
        The grid; nothing is saved or closed.
    """
    return _grid(data, x, y, hue=hue, col=col, row=row, style=style,
                 error=error, labels=labels, legend_in=legend_in,
                 markers=False, dashes=True, relplot_kwargs=relplot_kwargs)


def _grid(data: pd.DataFrame, x: str, y: str, *, hue: str | None,
          col: str | None, row: str | None, style: str | None,
          error: str | None, labels: Mapping[str, str] | None,
          legend_in: str | None, markers: bool, dashes: bool,
          relplot_kwargs: Mapping[str, Any]) -> sns.FacetGrid:
    """Draw the grid of :func:`line_grid` and :func:`dist_grid`, whose
    defaults for `style` differ."""
    kwargs = dict(relplot_kwargs)
    for name in ("errorbar", "estimator"):
        if name in kwargs:
            raise TypeError(
                f"line_grid draws no seaborn {name}; the error band comes "
                f"from error=<column>")
    if error is not None and error not in data.columns:
        raise KeyError(f"the table has no error column {error!r}")
    semantic = [column for column in (hue, kwargs.get("size"), style,
                                      kwargs.get("units"))
                if isinstance(column, str)]
    keys = list(dict.fromkeys(
        [x, *semantic, *(c for c in (col, row) if c is not None)]))
    if data.duplicated(subset=keys).any():
        raise ValueError(
            f"two rows share the same {', '.join(keys)}, which seaborn "
            f"would average or zigzag; draw one row per point, such as "
            f"ensemble_mean's")
    preset = PRESETS[_applied["preset"]]
    kwargs.setdefault("height", preset.height)
    kwargs.setdefault("aspect", preset.aspect)
    kwargs["facet_kws"] = {"sharex": True, "sharey": SHAREY,
                           "legend_out": True,
                           **(kwargs.get("facet_kws") or {})}
    kwargs.setdefault("alpha", ALPHA)
    kwargs.setdefault("legend", "full")
    if hue is not None and "palette" not in kwargs:
        n_levels = (len(kwargs["hue_order"]) if "hue_order" in kwargs
                    else data[hue].nunique())
        kwargs["palette"] = sns.color_palette(PALETTE, n_colors=n_levels)
    if style is not None:
        kwargs.setdefault("markers", markers)
        kwargs.setdefault("dashes", dashes)
    grid = sns.relplot(data=data, x=x, y=y, hue=hue, col=col, row=row,
                       style=style, kind="line", errorbar=None,
                       estimator=None, **kwargs)
    if error is not None:
        _draw_bands(grid, x, y, error, semantic)
    _label(grid, x, y, row, col, {**LABELS, **(labels or {})})
    if legend_in is not None:
        if grid.legend is None:
            raise ValueError("legend_in was given, but the grid has no "
                             "legend")
        move_legend_to_axes(grid.legend, [grid.axes.flat[0]], [legend_in])
    return grid


def _draw_bands(grid: sns.FacetGrid, x: str, y: str, error: str,
                semantic: list[str]) -> None:
    """Shade a band of ``y +/- error`` under each line of each panel, from
    the rows the line was drawn through.

    Each line is matched to the group of its panel's rows, by `semantic`,
    whose ``(x, y)`` points it went through, so a band never depends on
    the order seaborn drew the lines in.
    """
    for (i, j, _), facet in grid.facet_data():
        ax = grid.facet_axis(i, j)
        groups = ([group for _, group in facet.groupby(
            semantic, sort=False, dropna=False)] if semantic else [facet])
        points = [group.dropna(subset=[x, y]).sort_values(
            [x, y], kind="mergesort") for group in groups]
        used: set[int] = set()
        bands = []
        for line in ax.lines:
            line_x = np.asarray(line.get_xdata(), dtype=float)
            line_y = np.asarray(line.get_ydata(), dtype=float)
            if line_x.size == 0:
                # Seaborn draws its legend entries as empty lines.
                bands.append((line_x, line_x))
                continue
            match = next(
                (k for k, group in enumerate(points) if k not in used
                 and np.array_equal(group[x].to_numpy(float), line_x)
                 and np.array_equal(group[y].to_numpy(float), line_y)),
                None)
            if match is None:
                raise RuntimeError(
                    f"a line of the panel {ax.get_title()!r} matches no "
                    f"group of rows, so its band cannot be drawn")
            used.add(match)
            values = points[match][y].to_numpy(float)
            half = points[match][error].to_numpy(float)
            bands.append((values - half, values + half))
        while bands and bands[-1][0].size == 0:
            bands.pop()
        band_under_lines(ax, bands)


def _label(grid: sns.FacetGrid, x: str, y: str, row: str | None,
           col: str | None, labels: Mapping[str, str]) -> None:
    """Set the axis labels, the facet titles, and the legend's texts from
    `labels`."""
    def label(name: str) -> str:
        return labels.get(name, name)

    def template(name: str, key: str) -> str:
        escaped = label(name).replace("{", "{{").replace("}", "}}")
        return f"{escaped} = {{{key}}}"

    grid.set_axis_labels(label(x), label(y))
    if row == "property" and y == "value":
        for i, name in enumerate(grid.row_names):
            grid.axes[i, 0].set_ylabel(label(str(name)))
    if row is not None or col is not None:
        grid.set_titles(
            row_template=template(row, "row_name") if row else None,
            col_template=template(col, "col_name") if col else None)
    legend = grid.legend
    if legend is not None:
        for text in [*legend.get_texts(), legend.get_title()]:
            text.set_text(label(text.get_text()))


def save(grid_or_fig: sns.FacetGrid | Figure, name: str,
         folder: Pathish) -> Path:
    """
    Write a figure to ``<folder>/<name>.pdf``.

    The figure is cut to its drawn content (``bbox_inches='tight'``); a
    file of that name is overwritten. Neither the grid nor the figure is
    closed.

    Parameters
    ----------
    grid_or_fig : seaborn.FacetGrid or matplotlib.figure.Figure
        The figure to write.
    name : str
        The file's name, without a folder or a suffix.
    folder : path-like
        An existing folder.

    Returns
    -------
    pathlib.Path
        The path written.

    Raises
    ------
    FileNotFoundError
        If `folder` does not exist.
    ValueError
        If `name` is empty, holds a path separator, or has a suffix, such
        as ``'.pdf'`` or the ``'.5'`` of ``'phi0.5'``.
    """
    folder = Path(folder)
    if not folder.is_dir():
        raise FileNotFoundError(f"no folder {folder}")
    separators = {"/", "\\", os.sep, *([os.altsep] if os.altsep else [])}
    if (name in ("", ".", "..") or any(sep in name for sep in separators)
            or Path(name).suffix):
        raise ValueError(
            f"name must be a file name without a folder or a suffix, got "
            f"{name!r}")
    figure = (grid_or_fig.figure if isinstance(grid_or_fig, sns.FacetGrid)
              else grid_or_fig)
    path = folder / f"{name}.pdf"
    figure.savefig(path, bbox_inches="tight")
    return path
