# notebooks

`template.ipynb` is where a study's figure notebook starts: the study's
notebook is a copy of it in `projects/<study>/notebooks/`, with `STUDY` set
to the study's package name. Its six code cells apply the house style, name
the study and its folders, read and average the tables, select the rows,
draw one figure, and save it, with the functions of `polyphys_lab.tables`
and `polyphys_lab.figures`. A notebook that belongs to one study is in that
study's `notebooks/` folder.

Notebooks read processed data from outside the repository; no data file
is committed.

## Running a notebook

- A notebook needs the `figures` extra, which installs seaborn:
  `python -m pip install -e '.[figures]'` from the repository root. The
  `dev` extra includes it.
- `POLYPHYS_LAB_DATA` names the folder that holds one output root per
  study, each named after the study's parser class, such as
  `TransFociCub/`. A figure is saved in the `viz/` folder of its study's
  root.
- `use_style()` typesets the text with LaTeX; on a machine without it,
  call `use_style(usetex=False)`.

## Committing a notebook

A notebook is committed with no output, no execution count, no
attachment, and no editor metadata: outputs can hold data values, file
paths, and figures, and an editor writes the local environment's name into
the metadata. Check every notebook before a commit:

```bash
python tools/check_notebooks.py
```

`python tools/check_notebooks.py --fix` clears the outputs and execution
counts and resets the metadata, in place. It never changes a cell's source
and never removes an attachment, which it only reports. The tests run the
same check, so CI fails on a notebook that does not pass it.
