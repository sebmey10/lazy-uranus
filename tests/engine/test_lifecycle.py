"""Kernels starting, stopping, failing, and what happens to the cells meanwhile."""

import json
import os
import sys
import tempfile
import time
from pathlib import Path

from harness import SLEEPER, WINDOWS, Engine, Notebook, wait_dead


def test_run_and_save():
    with Engine() as e:
        nb = Notebook(e, "x = 1", "print(x + 1)", "x + 2")
        nb.finish()
        assert nb.output(1) == "2" and nb.output(2) == "3"
        nb.wait_kernel("idle")
        saved = nb.saved()
        assert saved["cells"][1]["outputs"] == [{"name": "stdout", "output_type": "stream", "text": ["2\n"]}]
        assert saved["metadata"]["kernelspec"]["name"] == "python3"


def test_cells_run_in_order_and_one_at_a_time():
    with Engine() as e:
        nb = Notebook(e, *[f"print({i})" for i in range(30)])
        nb.finish()
        order = [p["cell"] for p in nb.events("cell") if p["state"] == "done"]
        assert order == nb.ids, order


def test_an_error_aborts_the_rest_and_running_again_works():
    with Engine() as e:
        nb = Notebook(e, "a = 1", "1/0", "print('no')", "print('no')")
        nb.finish()
        assert [nb.state(i) for i in range(4)] == ["done", "error", "aborted", "aborted"]
        nb.wait_kernel("idle")
        # at once: ipykernel has a window in which it aborts new requests
        nb.finish(2)
        assert nb.output(2) == "no"


def test_a_cell_tagged_raises_exception_stops_nothing():
    import json
    from pathlib import Path

    with Engine() as e:
        nb = Notebook(e, "1/0", "print('yes')")
        raw = json.loads(Path(nb.path).read_text())
        raw["cells"][0]["metadata"]["tags"] = ["raises-exception"]
        Path(nb.path).write_text(json.dumps(raw))
        e.call("open", path=nb.path, reload=True)
        nb.finish()
        assert nb.output(1) == "yes"


def test_interrupt_a_running_cell_and_the_waiting_ones():
    with Engine() as e:
        nb = Notebook(e, "import time\nprint('go')\ntime.sleep(60)", "print(1)", "print(2)")
        nb.run()
        nb.wait_output(0, "go")
        start = time.monotonic()
        nb.call("interrupt")
        assert nb.state(1) == nb.state(2) == "aborted"  # at once
        nb.wait_state(0, "error", timeout=5)
        nb.wait_kernel("idle", timeout=1)
        assert time.monotonic() - start < 3
        assert nb.saved()["cells"][0]["outputs"][-1]["ename"] == "KeyboardInterrupt"
        nb.finish(1)
        assert nb.output(1) == "1"


def test_interrupt_a_program_that_a_cell_runs():
    code = "import subprocess, sys\nprint('go', flush=True)\nsubprocess.run([sys.executable, '-c', 'import time; time.sleep(60)'])"
    with Engine() as e:
        nb = Notebook(e, code, "print('fine')")
        nb.run(0)
        nb.wait_output(0, "go")
        time.sleep(1)  # until it is up
        nb.call("interrupt")
        nb.wait_state(0, "error", timeout=5)
        nb.finish(1)
        assert nb.output(1) == "fine"


def test_interrupt_right_after_run():
    """The signal must not get lost between the request and the cell's first line."""
    with Engine() as e:
        nb = Notebook(e, "import time", "time.sleep(60)")
        nb.finish(0)
        for _ in range(8):
            nb.run(1)
            nb.call("interrupt")
            nb.wait_state(1, "error", timeout=8)
            nb.wait_kernel("idle", timeout=2)


def test_interrupt_an_await():
    with Engine() as e:
        nb = Notebook(e, "import asyncio\nprint('go')\nawait asyncio.sleep(60)", "print('fine')")
        nb.run()
        nb.wait_output(0, "go")
        time.sleep(0.5)
        nb.call("interrupt")
        nb.wait_state(0, "error", timeout=3)
        nb.finish(1)
        assert nb.output(1) == "fine"


def test_double_interrupt():
    with Engine() as e:
        nb = Notebook(e, "import time\nprint('go')\ntime.sleep(60)", "print('fine')")
        nb.run(0)
        nb.wait_output(0, "go")
        nb.call("interrupt")
        nb.call("interrupt")
        nb.wait_state(0, "error", timeout=5)
        nb.finish(1)
        assert nb.output(1) == "fine"


def test_a_cell_that_swallows_interrupts():
    code = """
import time
print('go', flush=True)
while True:
    try:
        time.sleep(60)
    except KeyboardInterrupt:
        print('no!', flush=True)
"""
    with Engine() as e:
        nb = Notebook(e, code, "print('after')")
        nb.run(0)
        nb.wait_output(0, "go")
        nb.call("interrupt")
        nb.wait_output(0, "no!")
        e.wait(lambda: any(k == "log" and "takes no notice" in p["message"] for _, k, p in e.log), 10)
        assert nb.state(0) == "running"
        nb.call("restart")
        nb.wait_state(0, "aborted", timeout=1)
        nb.finish(1)
        assert nb.output(1) == "after"


def test_interrupt_during_input():
    with Engine() as e:
        nb = Notebook(e, "name = input('who? ')", "print('ok')", "print('hi', input())")
        nb.run(0)
        e.wait(lambda: nb.events("input_request"))
        nb.call("interrupt")
        nb.wait_state(0, "error", timeout=5)
        nb.call("input_reply", value="too late")
        nb.finish(1)
        assert nb.output(1) == "ok"
        nb.run(2)
        e.wait(lambda: len(nb.events("input_request")) == 2)
        nb.call("input_reply", value="you")
        nb.wait_state(2, "done")
        assert nb.output(2) == "hi you"


def test_breakpoint_asks():
    with Engine() as e:
        nb = Notebook(e, "a = 41\nbreakpoint()\nprint('on')", "print(sorted(n for n in globals() if 'sys' in n))")
        nb.run(0)
        for n, command in enumerate(("p a + 1", "c")):
            e.wait(lambda: len(nb.events("input_request")) > n)
            nb.call("input_reply", value=command)
        nb.wait_state(0, "done")
        assert "\n42\n" in nb.output(0) and nb.output(0).endswith("on"), nb.output(0)
        nb.finish(1)
        assert nb.output(1) == "[]"


def test_interrupt_during_startup():
    with Engine() as e:
        nb = Notebook(e, "print('hi')")
        nb.run()
        nb.wait_kernel("starting")
        nb.call("interrupt")
        nb.wait_state(0, "aborted", timeout=1)
        nb.wait_kernel("off", timeout=1)
        nb.finish()
        assert nb.output(0) == "hi"


def test_restart_twice_quickly():
    with Engine() as e:
        nb = Notebook(e, "import os; print(os.getpid())")
        nb.finish()
        first = int(nb.output(0))
        nb.call("restart")
        nb.call("restart")
        nb.finish()
        second = int(nb.output(0))
        assert first != second
        wait_dead(first)
        nb.call("restart")  # while starting
        nb.wait_kernel("starting")
        nb.call("restart")
        nb.finish()
        assert int(nb.output(0)) not in (first, second)


def test_restart_and_run_all():
    with Engine() as e:
        nb = Notebook(e, "try: n += 1\nexcept NameError: n = 0", "import time; time.sleep(1)", "print(n)")
        nb.finish()
        for _ in range(3):
            nb.run(1, 2)
            nb.wait_state(1, "running")
            before = len(e.log)
            nb.call("restart")
            nb.finish()
            assert nb.output(2) == "0"
            states = [(p["cell"], p["state"]) for p in nb.events("cell", before)]
            # nothing of the old run comes after the new one is queued
            assert states[:2] == [("cell2", "aborted"), ("cell1", "aborted")], states
            assert [s for s in states if s[1] == "done"] == [("cell0", "done"), ("cell1", "done"), ("cell2", "done")]


def test_change_kernel_while_running():
    with Engine() as e:
        nb = Notebook(e, "import os, time; print(os.getpid(), flush=True); time.sleep(60)", "print('new')")
        nb.run()
        e.wait(lambda: nb.output(0).strip().isdigit())
        pid = int(nb.output(0))
        kernels = e.call("kernels", cwd=str(nb.dir))
        nb.call("set_kernel", name=kernels[0]["name"])
        nb.wait_state(0, "aborted", timeout=1)
        nb.wait_kernel("idle")
        wait_dead(pid)
        nb.finish(1)
        assert nb.output(1) == "new"
        nb.call("set_kernel", name="no-such-kernel")
        nb.finish(1)
        assert any(k == "log" and "is gone" in p["message"] for _, k, p in e.log)


def test_kernel_dies_while_cells_wait():
    with Engine() as e:
        nb = Notebook(e, "import os; os.kill(os.getpid(), 9)", "print('next')", "print('last')")
        nb.finish()
        assert [nb.state(i) for i in range(3)] == ["error", "aborted", "aborted"]
        # Windows doesn't tell who ended a program
        assert ("exited with code 9" if WINDOWS else "out of memory") in nb.output(0), nb.output(0)
        nb.wait_kernel("dead")
        nb.finish(1)
        assert nb.output(1) == "next"


def test_a_crash_is_explained():
    with Engine() as e:
        crash = "read_null" if WINDOWS else "sigsegv"
        nb = Notebook(e, f"import faulthandler; faulthandler._{crash}()", "import os; os._exit(3)")
        nb.finish(0)
        assert "segmentation fault" in nb.output(0), nb.output(0)
        nb.finish(1)
        assert nb.output(1) == "DeadKernelError: The kernel exited with code 3", nb.output(1)


def test_pending_questions_fail_when_the_kernel_dies():
    with Engine() as e:
        nb = Notebook(e, "import time, os; print('go', flush=True); time.sleep(1); os._exit(1)")
        nb.run()
        nb.wait_output(0, "go")
        start = time.monotonic()
        question = e.send("complete", nb=nb.path, code="pri", cursor_pos=3)
        try:
            e.answer(question)
            raise AssertionError("answered by a dead kernel")
        except RuntimeError as err:
            assert "stopped" in str(err)
        assert time.monotonic() - start < 4


def test_complete_and_inspect():
    with Engine() as e:
        nb = Notebook(e, "value = 1")
        nb.finish()
        assert "print" in nb.call("complete", code="pri", cursor_pos=3)["matches"]
        found = nb.call("inspect", code="len", cursor_pos=3)
        assert found["found"] and "Return the number of items" in found["text"]


def test_close_stops_the_kernel_and_what_it_started():
    code = f"import os, subprocess, sys; print(os.getpid(), {SLEEPER})"
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        pids = [int(p) for p in nb.output(0).split()]
        start = time.monotonic()
        nb.call("close")
        assert time.monotonic() - start < 0.5, "close must not wait for the kernel"
        wait_dead(*pids)


def test_atexit_handlers_get_to_run():
    with Engine() as e:
        nb = Notebook(e, "import atexit; atexit.register(lambda: open('bye', 'w').close())")
        nb.finish()
        nb.call("restart")
        nb.wait_kernel("starting")
        assert (nb.dir / "bye").exists()


def test_reopen_after_an_engine_crash():
    """The editor gives a new engine the buffer it has; ids survive, also of unsaved cells."""
    with Engine() as e:
        nb = Notebook(e, "print('one')", "print('two')")
        nb.finish()
        nb.call("save")
        e.proc.kill()
        e.proc.wait()
    with Engine() as e:
        lines = ["# %%", "print('one')", "# %%", "print('unsaved')", "# %%", "print('two!')"]
        markers = [{"line": 0, "id": "cell0"}, {"line": 2, "id": "fresh"}, {"line": 4, "id": "cell1"}]
        opened = e.call("open", path=nb.path, reload=True, lines=lines, markers=markers)
        assert [m["id"] for m in opened["markers"]] == ["cell0", "fresh", "cell1"]
        assert opened["cells"][0]["cell"] == "cell0", "saved outputs are back"
        nb.engine = e
        nb.ids = ["cell0", "fresh", "cell1"]
        nb.finish()
        assert [nb.output(i) for i in range(3)] == ["one", "unsaved", "two!"]


def test_reload_while_running():
    code = "import time\nfor i in range(10): print(i, flush=True); time.sleep(0.2)"
    with Engine() as e:
        nb = Notebook(e, code, "print('kept')", "print('deleted')")
        nb.run()
        nb.wait_output(0, "2")
        del nb.cells[2], nb.ids[2]
        nb.write()  # another program changes the file
        opened = e.call("open", path=nb.path, reload=True)
        states = {c["cell"]: c["state"] for c in opened["cells"]}
        assert states == {"cell0": "running", "cell1": "queued"}, states
        assert opened["kernel_state"] == "busy"
        nb.wait_state(1, "done")
        assert nb.output(0).split() == [str(i) for i in range(10)]
        assert nb.output(1) == "kept"


def test_a_deleted_cell_does_not_run():
    with Engine() as e:
        nb = Notebook(e, "import time; time.sleep(1)", "open('ran', 'w')", "print('ok')")
        nb.run()
        nb.wait_state(0, "running")
        lines = ["# %%", nb.cells[0], "# %%", nb.cells[2]]
        nb.call("sync", lines=lines, markers=[{"line": 0, "id": "cell0"}, {"line": 2, "id": "cell2"}])
        nb.wait_state(2, "done")
        assert not (nb.dir / "ran").exists()
        assert nb.state(1) == "idle", "it isn't left waiting, in case undo brings it back"


def test_a_port_taken_by_another_program():
    """Kernels started at the same time compete for the same free ports."""
    with Engine() as e:
        nbs = [Notebook(e, "print('up')") for _ in range(4)]
        for nb in nbs:
            nb.run()
        for nb in nbs:
            nb.wait_output(0, "up", timeout=60)


def test_a_kernel_that_lost_its_port_and_hangs():
    """ipykernel says that the address is in use, and then doesn't always manage to exit."""
    folder = Path(tempfile.mkdtemp(prefix="uraynus-test-"))
    script = f"""if True:
        import pathlib, runpy, sys, time
        tried = pathlib.Path({str(folder / "tried")!r})
        if not tried.exists():
            tried.touch()
            print("Address already in use", file=sys.stderr, flush=True)
            time.sleep(100)
        sys.argv[1:] = ["-f", sys.argv[1]]
        runpy.run_module("ipykernel_launcher", run_name="__main__")"""
    (folder / "kernels/slow").mkdir(parents=True)
    spec = {"argv": [sys.executable, "-c", script, "{connection_file}"], "display_name": "Slow", "language": "python"}
    (folder / "kernels/slow/kernel.json").write_text(json.dumps(spec))
    with Engine({"JUPYTER_PATH": str(folder)}) as e:
        nb = Notebook(e, "print('up')")
        nb.call("set_kernel", name="slow")
        nb.finish(timeout=15)
        assert nb.output(0) == "up"


def test_unusual_bytes_from_the_editor():
    with Engine() as e:
        e.proc.stdin.write(b'{"id": 900, "method": "hello", "params": {"x": "\xff"}}\nnot json\n')
        assert e.call("hello")["version"]
        assert 900 in e.replies
