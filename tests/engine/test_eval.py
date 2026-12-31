"""Questions about variables (`explore`): the panel and the table viewer."""

import importlib.util
import json
import sys
import tempfile
import time
from pathlib import Path

from harness import Engine, Notebook
from test_remote import MISSING as NO_SERVER, Server

HAS = {name: importlib.util.find_spec(name) is not None for name in ("numpy", "pandas", "torch", "polars")}


def missing(*names):
    return next((f"no {name}" for name in names if not HAS[name]), None)


def ask(nb, what, **args):
    return nb.call("explore", what=what, args=args)


def refused(nb, what, **args):
    try:
        ask(nb, what, **args)
    except RuntimeError as e:
        return str(e)
    raise AssertionError(f"{what} {args} was answered")


def variables(nb):
    return {v["name"]: v for v in ask(nb, "variables")["variables"]}


def cells(answer):
    return {c["name"]: c["cells"] for c in answer["columns"]}


def table(nb, name, rows=(0, 5), cols=(0, 9), **more):
    return ask(nb, "table", target={"name": name}, rows=rows, cols=cols, **more)


def test_plain_values():
    code = """
import os, collections
from pathlib import Path
def f(): pass
class A: pass
_hidden, lr, name, text = 1, 3e-4, "adam", "It was a bright cold day in April, and the clocks were striking."
losses, config, empty, big = [0.5, 0.25] * 500, {"lr": 1, "layers": 2}, [], 10 ** 5000
where, nothing, a = Path("/tmp/x"), None, A()
"""
    with Engine() as e:
        nb = Notebook(e, code)
        assert "isn't running" in refused(nb, "variables")
        nb.finish()
        seen = variables(nb)
        assert list(seen) == ["a", "nothing", "where", "big", "empty", "config", "losses", "text", "name", "lr"]
        info = {name: v["info"] for name, v in seen.items()}
        assert info["lr"] == "0.0003" and info["name"] == "'adam'" and info["nothing"] == "None"
        assert info["losses"] == "len 1,000  0.5, 0.25, 0.5, 0.25, …"
        assert info["config"] == "len 2  'lr', 'layers'" and info["empty"] == "len 0"
        assert info["text"].startswith("len 64  'It was a bright") and info["where"] == "/tmp/x"
        assert info["big"].startswith("about 2^")
        assert seen["a"]["type"] == "A" and info["a"] == ""


def test_nothing_is_left_behind():
    with Engine() as e:
        look = "print(sorted(n for n in globals() if 'uraynus' in n), len(In), sorted(Out), _i)"
        nb = Notebook(e, "x = 1\nx", "before = set(globals())", look, "print({n for n in set(globals()) - before if not n.startswith('_i')})")
        nb.finish(0, 1)
        events = len(nb.events("cell"))
        for _ in range(3):
            variables(nb)
        ask(nb, "details", name="x")
        assert len(nb.events("cell")) == events and nb.kernel() == "idle"
        nb.finish(2, 3)
        assert nb.output(2) == "[] 4 [1] before = set(globals())", nb.output(2)
        assert nb.output(3) == "{'before'}", nb.output(3)


def test_objects_that_misbehave():
    code = """
import time
class Trap:
    def __getattribute__(self, name):
        if name == "__dict__": return {}
        print("touched", name); time.sleep(5)
    def __repr__(self): time.sleep(5)
    def __len__(self): raise RuntimeError
    shape = property(lambda self: 1 / 0)
class Listy(list):
    def __len__(self): time.sleep(5)
    def __iter__(self): raise RuntimeError
class Liar:
    __class__ = property(lambda self: print("touched class"))
trap, listy, liar = Trap(), Listy([1, 2]), Liar()
many = list(range(5_000_000)); deep = {i: [i] for i in range(200_000)}
odd = "a\\nb\\x00\\ud800"
me = []; me.append(me)
"""
    with Engine() as e:
        nb = Notebook(e, code, "for i in range(5000): globals()[f'v{i}'] = [str(i)] * 900")
        nb.finish(0)
        events = len(nb.events("cell"))
        start = time.monotonic()
        seen = variables(nb)
        assert time.monotonic() - start < 1
        assert seen["trap"]["type"] == "Trap" and seen["listy"]["info"] == "len 2  1, 2" and "liar" in seen
        assert seen["many"]["info"].startswith("len 5,000,000  0, 1") and seen["me"]["info"] == "len 1  list"
        assert len(nb.events("cell")) == events, "an object was touched"
        assert "a" in ask(nb, "details", name="odd")["text"]
        nb.finish(1)
        start = time.monotonic()
        answer = ask(nb, "variables")
        assert time.monotonic() - start < 2
        assert answer["total"] > 5000 and len(answer["variables"]) == 2000


def test_the_newest_first():
    with Engine() as e:
        nb = Notebook(e, "a = 1; b = []; c = 3", "a = 2", "b.append(1)", "c = 3")
        nb.finish(0)
        assert list(variables(nb)) == ["c", "b", "a"]
        nb.finish(1)
        assert list(variables(nb)) == ["a", "c", "b"]
        nb.finish(2)
        assert list(variables(nb)) == ["b", "a", "c"]
        ask(nb, "delete", name="a")
        assert list(variables(nb)) == ["b", "c"]
        assert "no variable a" in refused(nb, "details", name="a")


def test_a_busy_kernel_is_left_alone():
    with Engine() as e:
        nb = Notebook(e, "x = 1", "import time; time.sleep(2)")
        nb.finish(0)
        nb.run(1)
        assert "busy" in refused(nb, "variables")
        nb.call("explore", what="stop")
        nb.wait_state(1, "done")
        assert "x" in variables(nb)


def test_other_languages():
    folder = Path(tempfile.mkdtemp(prefix="uraynus-test-"))
    script = folder / "kernel.py"
    script.write_text("""
from ipykernel.kernelapp import IPKernelApp
from ipykernel.kernelbase import Kernel
class Other(Kernel):
    implementation, implementation_version, banner = "other", "1", "other"
    language_info = {"name": "other", "mimetype": "text/plain", "file_extension": ".txt"}
    def do_execute(self, code, silent, *_, **__):
        return {"status": "ok", "execution_count": 1, "payload": [], "user_expressions": {}}
IPKernelApp.launch_instance(kernel_class=Other)
""")
    spec = {"argv": [sys.executable, str(script), "-f", "{connection_file}"], "display_name": "Other", "language": "other"}
    (folder / "kernels/other").mkdir(parents=True)
    (folder / "kernels/other/kernel.json").write_text(json.dumps(spec))
    with Engine({"JUPYTER_PATH": str(folder)}) as e:
        nb = Notebook(e, "x")
        nb.call("set_kernel", name="other")
        nb.wait_kernel("idle")
        assert "Python kernels only" in refused(nb, "variables")


def test_a_kernel_on_a_server():
    if NO_SERVER:
        return NO_SERVER
    with Server() as server, Engine() as e:
        nb = Notebook(e, "x = 5")
        nb.call("connect", url=server.url, name="python3")
        nb.finish()
        assert variables(nb)["x"]["info"] == "5"


def test_output_of_a_thread_still_arrives():
    code = """
import threading, time
def work():
    for i in range(8): print("step", i); time.sleep(0.2)
threading.Thread(target=work).start()
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        for _ in range(5):
            variables(nb)
            nb.call("complete", code="time.sl", cursor_pos=7)
            time.sleep(0.2)
        nb.wait_output(0, "step 7")
        assert nb.output(0).split() == " ".join(f"step {i}" for i in range(8)).split()


def test_stop_a_long_question():
    with Engine() as e:
        nb = Notebook(e, "import time\nclass Slow:\n    def __repr__(self): time.sleep(30)\ns = Slow()", "print('fine')")
        nb.finish(0)
        waiting = nb.engine.send("explore", nb=nb.path, what="details", args={"name": "s"})
        time.sleep(0.5)
        nb.call("explore", what="stop")
        try:
            nb.engine.answer(waiting, 5)
            raise AssertionError("answered")
        except RuntimeError as error:
            assert "Stopped" in str(error)
        for i in range(20):  # quick ones, at every moment
            waiting = nb.engine.send("explore", nb=nb.path, what="variables", args={})
            time.sleep(0.001 * i)
            nb.call("explore", what="stop")
            nb.engine.answer(waiting, 5)
        nb.finish(1)
        assert nb.output(1) == "fine"


def test_a_restart_forgets_results():
    if skip := missing("pandas"):
        return skip
    with Engine() as e:
        nb = Notebook(e, "import pandas as pd; df = pd.DataFrame({'a': range(9)})\ndf.head(3)", "1")
        nb.finish(0)
        code = nb.cells[0]
        of_cell = {"what": "tables_of", "cell": nb.ids[0], "args": {"count": 1, "code": code}}
        found = nb.call("explore", **of_cell)
        assert [t["title"] for t in found] == ["df.head(3)", "df"], found
        rows = [ask(nb, "table", target=t["target"], rows=[0, 50], cols=[0, 9])["rows"] for t in found]
        assert rows == [3, 9]
        nb.call("restart")
        nb.wait_kernel("idle")
        nb.finish(1)
        try:
            nb.call("explore", **of_cell)
            raise AssertionError("answered")
        except RuntimeError as error:
            assert "earlier kernel" in str(error)


def test_tensors_and_networks():
    if skip := missing("torch"):
        return skip
    code = """
import torch
from torch import nn
x = torch.zeros(8, 2, 16)
w = torch.ones(3, 4, dtype=torch.bfloat16, requires_grad=True)
loss = torch.tensor(0.6931)
meta = torch.empty(10, 10, device="meta")
sparse = torch.eye(3).to_sparse()
net = nn.Sequential(nn.Linear(1000, 1000), nn.Linear(1000, 10))
for p in net[0].parameters(): p.requires_grad = False
lazy = nn.LazyLinear(3)
batches = [torch.zeros(1000) for _ in range(10)]
"""
    with Engine() as e:
        nb = Notebook(e, code, "print(w.grad_fn, w.requires_grad, net.training)")
        nb.finish(0)
        seen = variables(nb)
        assert seen["x"]["info"] == "8×2×16  float32" and seen["x"]["size"] == 1024
        assert seen["w"]["info"] == "3 × 4  bfloat16  grad".replace(" × ", "×")
        assert seen["loss"]["info"] == "0.6931  float32" and not seen["loss"]["table"]
        assert seen["meta"]["info"] == "10×10  float32  meta"
        assert seen["net"]["info"] == "1.011M params  10.01k trainable" and seen["net"]["size"] == 4 * 1_011_010
        assert seen["lazy"]["type"] == "LazyLinear"
        assert seen["batches"]["info"] == "len 10  Tensor, …" and seen["batches"]["size"] > 40_000
        assert "Linear" in ask(nb, "details", name="net")["text"]
        assert "sparse" in refused(nb, "table", target={"name": "sparse"}, rows=[0, 3], cols=[0, 3])
        assert cells(table(nb, "w"))["0"] == ["1.0"] * 3
        nb.finish(1)
        assert nb.output(1) == "None True True"


def test_gpu_memory():
    if skip := missing("torch"):
        return skip
    # no GPU here: a pretend one
    code = """
import torch
from unittest import mock
for name, value in dict(is_available=True, is_initialized=True, device_count=2, mem_get_info=(9, 12),
                        memory_allocated=1).items():
    setattr(torch.cuda, name, lambda *a, v=value: v)
torch.cuda.memory_reserved = lambda i: [2, 0][i]
"""
    with Engine() as e:
        nb = Notebook(e, "import torch", code)
        nb.finish(0)
        assert ask(nb, "variables")["memory"] == []
        nb.finish(1)
        assert ask(nb, "variables")["memory"] == [
            {"device": "cuda:0", "tensors": 1, "kernel": 2, "used": 3, "total": 12}
        ]


def test_data_frames():
    if skip := missing("pandas"):
        return skip
    code = """
import pandas as pd, numpy as np
df = pd.DataFrame({
    "name": ["Ada", "Bob", None, "Eve", "bo\\nb"], "age": [36, 41, 29, 41, 7], "score": [0.5, np.nan, 0.125, 2, 1],
    "new york": pd.date_range("2024-01-01", periods=5), "ok": [True, False, True, True, False],
    "mixed": [1, "a", None, [1, 2], 2.5]}, index=list("abcde"))
limit = 30
copy = df.copy(deep=True)
"""
    with Engine() as e:
        nb = Notebook(e, code, "print(df.equals(copy), list(df.index))")
        nb.finish(0)
        assert variables(nb)["df"]["info"] == "5 × 6"
        t = table(nb, "df")
        assert t["labels"] == list("abcde") and t["rows"] == 5
        assert cells(t)["name"][3:] == ["Eve", "bo↵b"] and t["columns"][0]["nulls"] == [2]
        assert cells(t)["score"] == ["0.500", "NaN", "0.125", "2.000", "1.000"] and t["columns"][2]["right"]
        assert cells(t)["mixed"][:2] == ["1", "'a'"] or cells(t)["mixed"][:2] == ["1", "a"]
        assert cells(t)["mixed"][3] == "list  len 2  1, 2"

        by_age = {"col": 1, "descending": True}
        assert cells(table(nb, "df", sort=by_age))["age"] == ["41", "41", "36", "29", "7"]
        assert table(nb, "df", sort=by_age)["labels"] == list("bdace"), "equal ones keep their order"
        for down in (True, False):
            assert table(nb, "df", sort={"col": 2, "descending": down})["labels"][-1] == "b", "NaN goes last"
        assert len(table(nb, "df", sort={"col": 5, "descending": False})["labels"]) == 5, "values of all kinds"

        def rows(text, col=0):
            return "".join(table(nb, "df", filter={"text": text, "col": col})["labels"])

        assert rows("age > 30") == "abd" and rows("> 30", 1) == "abd" and rows("== 'Bob'") == "b"
        assert rows("BO") == "be" and rows("'>'") == "" and rows("`new york` > '2024-01-03'") == "de"
        assert rows("age > @limit and score < 1") == "a" and rows("ok == True") == "acd"
        assert rows("name.str.contains('b', na=False)") == "be"
        assert "condition" in refused(nb, "table", target={"name": "df"}, rows=[0, 5], cols=[0, 9],
                                      filter={"text": "(age + 1)", "col": 0})  # fmt: skip
        assert "nope" in refused(nb, "table", target={"name": "df"}, rows=[0, 5], cols=[0, 9],
                                 filter={"text": "nope > 1", "col": 0})  # fmt: skip

        both = {"filter": {"text": "age > 7", "col": 0}, "sort": {"col": 1, "descending": False}}
        assert table(nb, "df", **both)["labels"] == list("cabd")
        assert dict(ask(nb, "table_stats", col=1)) == {"nulls": "0", "min": "29", "max": "41", "mean": "36.75"}
        assert dict(ask(nb, "table_stats", col=0)) == {"nulls": "1", "different": "3"}
        assert ask(nb, "table_cell", row=0, col=1)["copy"] == "29"
        assert ask(nb, "table_row", row=1).split("\t")[:3] == ["Ada", "36", "0.5"]
        ask(nb, "close")
        assert "closed" in refused(nb, "table_stats", col=0)
        nb.finish(1)
        assert nb.output(1) == "True ['a', 'b', 'c', 'd', 'e']"


def test_odd_frames():
    if skip := missing("pandas"):
        return skip
    code = """
import pandas as pd, numpy as np
none = pd.DataFrame(); no_rows = pd.DataFrame({"a": []})
twice = pd.DataFrame([[1, 2], [3, 4]], columns=["a", "a"])
many = pd.DataFrame(np.arange(8).reshape(2, 4), index=pd.MultiIndex.from_tuples([("x", 1), ("y", 2)]),
                    columns=pd.MultiIndex.from_product([["p", "q"], [1, 2]]))
s = pd.Series([3, 1, 2], name="n"); cat = pd.Series(["b", "a", None], dtype="category")
ints = pd.DataFrame({"i": pd.array([1, None, 3], dtype="Int64"), "b": pd.array([True, None, False], dtype="boolean")})
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        assert table(nb, "none")["rows"] == 0 and table(nb, "no_rows")["cols"] == 1
        assert [c["cells"] for c in table(nb, "twice", sort={"col": 1, "descending": True})["columns"]] == [["3", "1"], ["4", "2"]]
        t = table(nb, "many", cols=[1, 3])
        assert t["labels"] == ["x / 1", "y / 2"] and list(cells(t)) == ["p / 2", "q / 1"]
        assert cells(table(nb, "s", sort={"col": 0, "descending": False}))["n"] == ["1", "2", "3"]
        assert cells(table(nb, "cat"))["value"][0] == "b" and ask(nb, "table_stats", col=0)
        assert cells(table(nb, "ints", filter={"text": "> 1", "col": 0}))["i"] == ["3"]
        assert table(nb, "ints", filter={"text": "b", "col": 1})["rows"] == 0
        assert table(nb, "ints")["columns"][0]["nulls"] == [1]


def test_arrays():
    if skip := missing("numpy", "torch"):
        return skip
    code = """
import numpy as np, torch
a = np.array([[3.0, 1], [np.nan, 2], [1.0, 3], [3.0, 4]])
t = torch.arange(24).reshape(2, 3, 4)
v = torch.tensor([0.5, -1e-7, 2.0]); words = np.array(["b", "a"]); one = np.float32(0.1) * np.ones(1, "f4")
flags = torch.tensor([[True, False]]); z = np.array([1 + 2j, 3]); u = np.array([3, 0, 2], "uint8")
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        assert cells(table(nb, "a"))["0"] == ["3.0", "NaN", "1.0", "3.0"]
        assert table(nb, "a", sort={"col": 0, "descending": True})["labels"] == ["0", "3", "2", "1"]
        assert table(nb, "a", sort={"col": 0, "descending": False})["labels"] == ["2", "0", "3", "1"]
        assert table(nb, "a", filter={"text": "> 1", "col": 0})["labels"] == ["0", "3"]
        assert table(nb, "a", filter={"text": "(value > 0) & (value < 3)", "col": 0})["labels"] == ["2"]
        assert table(nb, "a", filter={"text": "3", "col": 0})["rows"] == 2
        table(nb, "a")
        assert dict(ask(nb, "table_stats", col=0)) == {"NaN": "1", "min": "1", "max": "3", "mean": "2.33333"}
        assert table(nb, "u", sort={"col": 0, "descending": True})["labels"] == ["0", "2", "1"]

        t = table(nb, "t")
        assert t["index"] == [0, ":", ":"] and t["rows"] == 3 and cells(t)["1"] == ["1", "5", "9"]
        assert cells(table(nb, "t", index=[1, ":", ":"]))["0"] == ["12", "16", "20"]
        assert cells(table(nb, "t", index=[":", 1, ":"]))["0"] == ["4", "16"]
        assert "out of range" in refused(nb, "table", target={"name": "t"}, rows=[0, 1], cols=[0, 1], index=[9, ":", ":"])
        assert "3 positions" in refused(nb, "table", target={"name": "t"}, rows=[0, 1], cols=[0, 1], index=[0, ":"])

        assert cells(table(nb, "v"))["value"] == ["0.5000", "-1.0e-07", "2.0000"]
        assert table(nb, "words", filter={"text": "A", "col": 0})["rows"] == 1
        table(nb, "one")
        assert ask(nb, "table_cell", row=0, col=0)["copy"] == "0.1"
        assert cells(table(nb, "flags"))["1"] == ["False"] and cells(table(nb, "z"))["value"][0] == "(1+2j)"
        assert table(nb, "t[0].float().requires_grad_()")["rows"] == 3, "an expression"


def test_polars():
    if skip := missing("polars"):
        return skip
    code = "import polars as pl; df = pl.DataFrame({'a b': [3, None, 1], 's': ['x', 'Yy', None]}); lazy = df.lazy()"
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        assert variables(nb)["df"]["info"] == "3 × 2" and variables(nb)["lazy"]["type"] == "LazyFrame"
        t = table(nb, "df")
        assert cells(t) == {"a b": ["3", "None", "1"], "s": ["x", "Yy", "None"]} and t["columns"][0]["nulls"] == [1]
        for down, order in ((True, "021"), (False, "201")):
            assert "".join(table(nb, "df", sort={"col": 0, "descending": down})["labels"]) == order
        assert table(nb, "df", filter={"text": "> 1", "col": 0})["rows"] == 1
        assert table(nb, "df", filter={"text": "s == 'x'", "col": 0})["rows"] == 1
        assert table(nb, "df", filter={"text": "yy", "col": 1})["labels"] == ["1"]
        table(nb, "df")
        assert dict(ask(nb, "table_stats", col=0))["mean"] == "2"
        assert "collect" in refused(nb, "table", target={"name": "lazy"}, rows=[0, 1], cols=[0, 1])


def test_a_hundred_million_rows():
    if skip := missing("pandas"):
        return skip
    code = """
import numpy as np, pandas as pd
df = pd.DataFrame({"x": np.arange(100_000_000, dtype="int32")}, copy=False)
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        slowest = 0
        for first in (0, 50_000_000, 99_999_900):
            start = time.monotonic()
            t = table(nb, "df", rows=[first, first + 300])
            slowest = max(slowest, time.monotonic() - start)
            assert t["labels"][0] == str(first) == cells(t)["x"][0]
        assert slowest < 0.5, slowest
        print(f"     a window of rows within {slowest * 1000:.0f} ms")
