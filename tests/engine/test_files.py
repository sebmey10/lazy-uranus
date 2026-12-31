"""Notebooks on disk, as the system in use sees them."""

import json
import os
import tempfile
from pathlib import Path

from harness import Engine, Notebook


def test_unusual_names_and_line_ends():
    dir = Path(tempfile.mkdtemp(prefix="uraynus-test-")).resolve() / "Übung 1 (日本, $x)"
    dir.mkdir()
    with Engine() as e:
        nb = Notebook(e, "import os; print(os.getcwd())", "2", dir=dir, name="my é [draft] #1.ipynb")
        path = Path(nb.path)
        path.write_bytes(json.dumps(json.loads(path.read_text()), indent=1).replace("\n", "\r\n").encode() + b"\r\n")
        e.call("open", path=nb.path, reload=True)
        nb.finish()
        assert nb.output(0) == str(dir), nb.output(0)
        saved = nb.saved()
        assert saved["cells"][0]["outputs"][0]["text"] == [str(dir) + "\n"]
        raw = path.read_bytes()
        assert raw.endswith(b"}\r\n") and raw.count(b"\n") == raw.count(b"\r\n") > 20
        assert [f.name for f in dir.iterdir()] == [path.name], "nothing is left over"


def test_saving_while_another_program_reads_the_file():
    with Engine() as e:
        nb = Notebook(e, "print('new')")
        nb.finish()
        with open(nb.path):
            saved = nb.saved()
        assert saved["cells"][0]["outputs"][0]["text"] == ["new\n"]
        assert os.listdir(nb.dir) == ["nb.ipynb"]


def test_unsaved_work_of_a_killed_engine():
    state = {"XDG_STATE_HOME": tempfile.mkdtemp(prefix="uraynus-test-")}
    name = f"draft{os.getpid()}"
    with Engine(state) as e:
        nb = Notebook(e, "x = 1", name=name + ".ipynb")
        assert nb.opened["in_use"] is None
        nb.call("snapshot", lines=["# %%", "x = 'typed'"], markers=[{"line": 0, "id": "cell0"}])
        with Engine(state) as other:
            assert other.call("open", path=nb.path)["in_use"] is not None, "two editors"
        e.wait(lambda: list(e.recovery.glob(name + "-*.ipynb")), 10)
        e.proc.kill()
        e.proc.wait()
    with Engine(state) as e:
        found = e.call("open", path=nb.path)
        assert found["in_use"] is None, "the lock went with the engine"
        assert found["recovery"]["lines"] == ["# %%", "x = 'typed'"]
        opened = e.call("open", path=nb.path, reload=True, recover=True)
        assert opened["lines"] == ["# %%", "x = 'typed'"]
        e.call("save", nb=nb.path)
        assert not list(e.recovery.glob(name + "-*.ipynb"))
