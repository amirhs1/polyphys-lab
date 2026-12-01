"""Tests of ``tools/check_notebooks.py`` and of the repository's notebooks.

The made-up notebooks are written in ``tmp_path``. The check of the
repository's own notebooks, and of the names the template imports, are
consistency checks between files of the repository, with no reference
value.
"""
import ast
import importlib
import importlib.util
import json
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "notebooks" / "template.ipynb"

_spec = importlib.util.spec_from_file_location(
    "check_notebooks", ROOT / "tools" / "check_notebooks.py")
assert _spec is not None and _spec.loader is not None
checker: Any = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(checker)


def _notebook(**metadata: Any) -> dict[str, Any]:
    """A clean notebook of one Markdown and one code cell, with the given
    metadata over the generic kernelspec."""
    return {
        "cells": [
            {"cell_type": "markdown", "id": "a", "metadata": {},
             "source": ["# Title"]},
            {"cell_type": "code", "execution_count": None, "id": "b",
             "metadata": {}, "outputs": [], "source": ["x = 1\n", "x"]},
        ],
        "metadata": {"kernelspec": dict(checker.KERNELSPEC),
                     "language_info": {"name": "python"}, **metadata},
        "nbformat": 4,
        "nbformat_minor": 5,
    }


@pytest.fixture
def write(tmp_path: Path) -> Callable[[dict[str, Any]], Path]:
    """Return a function that writes a notebook to ``tmp_path`` and
    returns its path."""
    def write_notebook(notebook: dict[str, Any]) -> Path:
        path = tmp_path / "made_up.ipynb"
        path.write_text(json.dumps(notebook, indent=1), encoding="utf-8")
        return path
    return write_notebook


def test_repository_notebooks_pass_the_check() -> None:
    """Every notebook in the repository has no output, execution count,
    attachment, or editor metadata."""
    paths = checker.find_notebooks([ROOT])

    assert TEMPLATE in paths
    assert [line for path in paths for line in checker.check(path)] == []


def test_check_names_a_cell_with_outputs(
        write: Callable[[dict[str, Any]], Path],
        capsys: pytest.CaptureFixture[str]) -> None:
    """A notebook with an output fails, naming the file and the cell."""
    notebook = _notebook()
    notebook["cells"][1]["outputs"] = [
        {"output_type": "stream", "name": "stdout", "text": ["1\n"]}]
    path = write(notebook)

    assert checker.main([str(path)]) == 1
    assert f"{path}: cell 2: has outputs" in capsys.readouterr().out


def test_check_names_an_execution_count(
        write: Callable[[dict[str, Any]], Path],
        capsys: pytest.CaptureFixture[str]) -> None:
    """A notebook with an execution count fails, naming the cell."""
    notebook = _notebook()
    notebook["cells"][1]["execution_count"] = 3
    path = write(notebook)

    assert checker.main([str(path)]) == 1
    assert "cell 2: has an execution count" in capsys.readouterr().out


def test_check_refuses_editor_metadata(
        write: Callable[[dict[str, Any]], Path],
        capsys: pytest.CaptureFixture[str]) -> None:
    """A kernelspec that names an environment, and an editor's metadata,
    fail."""
    path = write(_notebook(
        kernelspec={"name": "lab-env", "display_name": "Python (lab-env)",
                    "language": "python"},
        vscode={"interpreter": {"hash": "0"}}))

    assert checker.main([str(path)]) == 1
    out = capsys.readouterr().out
    assert "metadata has vscode" in out
    assert "kernelspec is not the generic Python 3 one" in out


def test_fix_reports_and_keeps_an_attachment(
        write: Callable[[dict[str, Any]], Path],
        capsys: pytest.CaptureFixture[str]) -> None:
    """A notebook with an attachment fails, and --fix keeps the
    attachment."""
    notebook = _notebook()
    attachment = {"pasted.png": {"image/png": "iVBORw0KGgo="}}
    notebook["cells"][0]["attachments"] = attachment
    path = write(notebook)

    assert checker.main(["--fix", str(path)]) == 1
    assert "cell 1: has attachments" in capsys.readouterr().out
    kept = json.loads(path.read_text(encoding="utf-8"))
    assert kept["cells"][0]["attachments"] == attachment


def test_check_names_a_file_that_is_not_json(
        tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    """A notebook that is not JSON fails with its path."""
    path = tmp_path / "broken.ipynb"
    path.write_text("{not json", encoding="utf-8")

    assert checker.main([str(path)]) == 1
    assert f"{path}: not valid notebook JSON" in capsys.readouterr().out


def test_fix_cleans_a_notebook_and_keeps_its_sources(
        write: Callable[[dict[str, Any]], Path]) -> None:
    """--fix makes a failing notebook pass, writes it as nbformat does,
    and leaves every cell's source unchanged."""
    notebook = _notebook(widgets={"state": {}})
    notebook["cells"][1].update(execution_count=1, outputs=[
        {"output_type": "execute_result", "execution_count": 1,
         "data": {"text/plain": ["1"]}, "metadata": {}}])
    path = write(notebook)
    sources = [cell["source"] for cell in notebook["cells"]]

    assert checker.main(["--fix", str(path)]) == 0
    assert checker.main([str(path)]) == 0
    text = path.read_text(encoding="utf-8")
    fixed = json.loads(text)
    assert [cell["source"] for cell in fixed["cells"]] == sources
    assert set(fixed["metadata"]) == {"kernelspec", "language_info"}
    assert text == json.dumps(fixed, indent=1, sort_keys=True,
                              ensure_ascii=False) + "\n"


def test_check_skips_hidden_folders(
        tmp_path: Path, write: Callable[[dict[str, Any]], Path]) -> None:
    """A folder is walked without its hidden folders, such as
    .ipynb_checkpoints."""
    notebook = _notebook()
    notebook["cells"][1]["execution_count"] = 1
    hidden = tmp_path / ".ipynb_checkpoints"
    hidden.mkdir()
    (hidden / "copy.ipynb").write_text(json.dumps(notebook),
                                       encoding="utf-8")
    clean = write(_notebook())

    assert checker.find_notebooks([tmp_path]) == [clean]
    assert checker.main([str(tmp_path)]) == 0


def test_check_exits_2_on_a_missing_path(tmp_path: Path) -> None:
    """A path that does not exist is a usage error, exit code 2."""
    with pytest.raises(SystemExit) as stopped:
        checker.main([str(tmp_path / "missing.ipynb")])

    assert stopped.value.code == 2


def test_template_imports_names_that_exist() -> None:
    """The template's code cells compile, and every polyphys_lab name they
    import exists."""
    notebook = json.loads(TEMPLATE.read_text(encoding="utf-8"))
    sources = ["".join(cell["source"]) for cell in notebook["cells"]
               if cell["cell_type"] == "code"]

    assert len(sources) == 6
    imported = []
    for number, source in enumerate(sources, start=1):
        tree = ast.parse(source, filename=f"template cell {number}")
        compile(tree, f"template cell {number}", "exec")
        imported += [(node.module, alias.name) for node in ast.walk(tree)
                     if isinstance(node, ast.ImportFrom) and node.module
                     and node.module.startswith("polyphys_lab")
                     for alias in node.names]
    assert imported
    for module, name in imported:
        assert hasattr(importlib.import_module(module), name), (module,
                                                                name)
