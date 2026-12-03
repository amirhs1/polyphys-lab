"""Check that the repository's notebooks hold code and text only.

A notebook is a JSON file that keeps more than its cells' sources. This
check fails on what should not be committed:

- a code cell's outputs, which can hold data values, file paths, and
  figures;
- a code cell's execution count, which changes on every run;
- a cell's attachments: images pasted into a Markdown cell and stored in
  the notebook, which no one reviews as an image;
- notebook metadata other than ``kernelspec`` and ``language_info``, and a
  ``kernelspec`` other than the generic Python 3 one: an editor writes the
  local environment's name into ``kernelspec`` and its own state under
  keys such as ``widgets`` and ``vscode``;
- a file that is not valid notebook JSON.

Usage, from the repository root::

    python tools/check_notebooks.py [--fix] [PATH ...]

Without a path, it checks every ``*.ipynb`` under the repository, skipping
hidden folders such as ``.ipynb_checkpoints``; a path may be a notebook or
a folder. It prints one line per finding and exits 0 with none, 1 with
any, and 2 on a usage error. ``--fix`` clears the outputs and execution
counts and resets the metadata, in place, writing the JSON as nbformat
does. It never changes a cell's source and never removes an attachment,
which it only reports.
"""
import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]

KERNELSPEC = {"name": "python3", "display_name": "Python 3 (ipykernel)",
              "language": "python"}
"""The only ``kernelspec`` a committed notebook may carry."""

METADATA_KEYS = ("kernelspec", "language_info")
"""The only keys of a committed notebook's metadata."""


def find_notebooks(paths: list[Path]) -> list[Path]:
    """Return the notebooks in `paths`, sorted, walking each folder and
    skipping its hidden folders; a file is taken as it is."""
    found = set()
    for path in paths:
        if path.is_file():
            found.add(path)
            continue
        for folder, subfolders, files in os.walk(path):
            subfolders[:] = [name for name in subfolders
                             if not name.startswith(".")]
            found.update(Path(folder) / name for name in files
                         if name.endswith(".ipynb"))
    return sorted(found)


def findings(notebook: dict[str, Any]) -> list[str]:
    """Return what `notebook` holds that should not be committed, one
    line each, naming each cell by its number from 1."""
    lines = []
    for number, cell in enumerate(notebook["cells"], start=1):
        if cell.get("cell_type") == "code":
            if cell.get("outputs"):
                lines.append(f"cell {number}: has outputs")
            if cell.get("execution_count") is not None:
                lines.append(f"cell {number}: has an execution count")
        if cell.get("attachments"):
            lines.append(f"cell {number}: has attachments, which --fix "
                         f"does not remove")
    metadata = notebook.get("metadata", {})
    extra = sorted(set(metadata) - set(METADATA_KEYS))
    if extra:
        lines.append(f"metadata has {', '.join(extra)}")
    if metadata.get("kernelspec", KERNELSPEC) != KERNELSPEC:
        lines.append("metadata: the kernelspec is not the generic Python 3 "
                     "one")
    return lines


def fix(notebook: dict[str, Any]) -> None:
    """Clear `notebook`'s outputs and execution counts and reset its
    metadata to the allowed keys, in place; sources and attachments stay
    as they are."""
    for cell in notebook["cells"]:
        if cell.get("cell_type") == "code":
            cell["outputs"] = []
            cell["execution_count"] = None
    metadata = notebook.get("metadata", {})
    notebook["metadata"] = {"kernelspec": dict(KERNELSPEC)}
    if "language_info" in metadata:
        notebook["metadata"]["language_info"] = metadata["language_info"]


def check(path: Path, *, repair: bool = False) -> list[str]:
    """Check one notebook, fixing it first when `repair` is true, and
    return its findings, each prefixed with its path."""
    try:
        notebook = json.loads(path.read_text(encoding="utf-8"))
        if not (isinstance(notebook, dict)
                and isinstance(notebook.get("cells"), list)):
            raise ValueError("no list of cells")
    except (ValueError, UnicodeDecodeError) as error:
        return [f"{path}: not valid notebook JSON ({error})"]
    if repair:
        fix(notebook)
        path.write_text(json.dumps(notebook, indent=1, sort_keys=True,
                                   ensure_ascii=False) + "\n",
                        encoding="utf-8")
    return [f"{path}: {line}" for line in findings(notebook)]


def main(argv: list[str]) -> int:
    """Check the notebooks that `argv` names, or the repository's; print
    the findings and return the exit code."""
    parser = argparse.ArgumentParser(
        description="Fail on notebook outputs, execution counts, "
                    "attachments, and editor metadata.")
    parser.add_argument("--fix", action="store_true",
                        help="clear outputs and counts and reset the "
                             "metadata, in place")
    parser.add_argument("paths", nargs="*", type=Path,
                        help="notebooks or folders; the repository by "
                             "default")
    args = parser.parse_args(argv)
    missing = [str(path) for path in args.paths if not path.exists()]
    if missing:
        parser.error(f"no such path: {', '.join(missing)}")
    lines = [line for path in find_notebooks(args.paths or [ROOT])
             for line in check(path, repair=args.fix)]
    for line in lines:
        print(line)
    return 1 if lines else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
