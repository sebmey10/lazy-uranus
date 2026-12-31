"""ipywidgets as text: real tqdm bars and a sample of other widgets."""

import importlib.util
import json
import re

from harness import Engine, Notebook, text_of

MISSING = not all(importlib.util.find_spec(m) for m in ("ipywidgets", "tqdm")) and "no ipywidgets / tqdm"


def history(nb, i):
    """Everything the cell showed, in order, without repeats."""
    seen = [text_of(p["rendered"]) for p in nb.events("cell") if p["cell"] == nb.ids[i] and "rendered" in p]
    return [s for n, s in enumerate(seen) if n == 0 or s != seen[n - 1]]


def test_tqdm_auto():
    if MISSING:
        return MISSING
    code = "from tqdm.auto import tqdm\nimport time\nfor _ in tqdm(range(20), desc='epoch'): time.sleep(0.05)"
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        bars = [b for b in history(nb, 0) if "|" in b]
        assert bars[0].startswith("epoch:   0%|          | 0/20 ["), bars[0]
        assert len(bars) >= 4, f"it moves: {bars}"
        assert re.match(r"epoch: 100%\|██████████\| 20/20 \[00:\d\d<00:00, ", bars[-1]), bars[-1]
        assert bars[-1].endswith("it/s]") and "\n" not in bars[-1]
        data = nb.saved()["cells"][0]["outputs"][-1]["data"]
        assert "application/vnd.jupyter.widget-view+json" in data, "saved as Jupyter does"


def test_nested_bars_and_text_between():
    if MISSING:
        return MISSING
    code = """
from tqdm.notebook import tqdm, trange
import time
for epoch in trange(3, desc='train'):
    for _ in tqdm(range(5), desc='batch', leave=False): time.sleep(0.02)
    print('loss', epoch)
tqdm.write('written')
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        assert any("batch:" in s for s in history(nb, 0))
        lines = nb.output(0).splitlines()
        assert lines[0].startswith("train: 100%|██████████| 3/3 ["), lines
        assert lines[1:] == ["loss 0", "loss 1", "loss 2", "written"], lines


def test_a_bar_that_fails_or_has_no_total():
    if MISSING:
        return MISSING
    with Engine() as e:
        nb = Notebook(
            e,
            "from tqdm.notebook import tqdm\nfor i in tqdm(range(4)):\n    if i == 2: raise ValueError('stop')",
            "from tqdm.notebook import tqdm\nfor i in tqdm(iter(range(7))): pass",
        )
        nb.finish(0)
        assert nb.output(0).splitlines()[0].startswith(" 50%|█████     | 2/4 ["), nb.output(0)
        nb.finish(1)
        assert "7/? [" in nb.output(1), nb.output(1)


def test_a_sample_of_widgets():
    if MISSING:
        return MISSING
    code = """
import ipywidgets as w
from IPython.display import display
out = w.Output()
tabs = w.Tab([w.Label('first'), w.Label('second')], titles=['A', 'B'], selected_index=1)
box = w.VBox([w.HTML('<b>Settings</b>'), w.HBox([w.IntSlider(3, 0, 9, description='k'), w.Checkbox(True, description='shuffle')]),
              w.Dropdown(options=['sgd', 'adam'], value='adam', description='opt'), w.Button(description='Go'), tabs, out])
display(box)
with out:
    print('captured')
    display({'a': 1})
"""
    with Engine() as e:
        nb = Notebook(e, code, "box.children[2].value = 'sgd'\nout.clear_output()\nout.append_stdout('later')", "print('own')")
        nb.finish(0)
        assert nb.output(0).splitlines() == [
            "Settings", "k: 3  (0 … 9)  [x] shuffle", "opt: adam", "[ Go ]", "▾ B", "second", "captured", "{'a': 1}",
        ], nb.output(0)
        nb.finish(1, 2)
        nb.wait_output(0, "opt: sgd")
        nb.wait_output(0, "later")
        assert "captured" not in nb.output(0)
        assert nb.output(2) == "own"
        assert "captured" not in json.dumps(nb.saved()["cells"][0]["outputs"]), "it lives in the widget"


def test_interact():
    if MISSING:
        return MISSING
    code = "from ipywidgets import interact\ninteract(lambda x: x * 2, x=(0, 10));"
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        nb.wait_output(0, "x: 5  (0 … 10)\n10")
        nb.call("restart")
        nb.finish()
        nb.wait_output(0, "x: 5  (0 … 10)\n10")
