"""Output: a lot of it, late, updated, cleared, and what ends up in the file."""

import json
import os
import time

from harness import Engine, Notebook, text_of


def slowest_answer(e, until):
    """How long the engine takes to answer while something else goes on."""
    worst = 0
    while not until():
        start = time.monotonic()
        e.call("hello")
        worst = max(worst, time.monotonic() - start)
        time.sleep(0.01)
    return worst


def check_flood(code, last, limit=0.25):
    with Engine() as e:
        nb = Notebook(e, code)
        nb.run()
        start = time.monotonic()
        worst = slowest_answer(e, lambda: nb.state(0) == "done")
        took = time.monotonic() - start
        assert last in nb.output(0)
        assert worst < limit, f"the engine was stuck for {worst:.2f}s (cell took {took:.1f}s)"
        assert e.biggest < 200_000, f"a message of {e.biggest} bytes for the editor"
        print(f"     {took:.1f}s, answers within {worst * 1000:.0f} ms, biggest message {e.biggest // 1000} kB")
        return nb.saved()


def test_200k_lines():
    saved = check_flood("for i in range(200_000): print('line', i)", "line 199999")
    assert len(saved["cells"][0]["outputs"][0]["text"]) == 200_000


def test_50_megabytes():
    check_flood("for i in range(500): print(('x' * 99 + '\\n') * 1000, end='')\nprint('end')", "end")


def test_one_endless_line():
    check_flood("for i in range(200): print('x' * 100_000, end='')\nprint('\\nend')", "end")


def test_many_carriage_returns():
    code = "import sys\nfor i in range(100_000): sys.stdout.write(f'\\rstep {i}')"
    saved = check_flood(code, "step 99999")
    assert saved["cells"][0]["outputs"][0]["text"] == ["step 99999"]


def test_many_displays():
    check_flood("for i in range(3000): display(i)", "2999")


def test_updates_reach_finished_cells_and_nothing_leaks_into_the_file():
    with Engine() as e:
        nb = Notebook(
            e,
            "h = display('first', display_id='mine')\ndisplay('other')",
            "h.update('second')",
            "from IPython.display import clear_output\nprint('old')\nclear_output(wait=True)",
            "print('old')\nclear_output(wait=True)\nprint('new')",
        )
        nb.finish()
        nb.wait_output(0, "'second'")
        assert nb.state(0) == "done"
        assert nb.output(2) == "old", "waits for an output that never comes"
        assert nb.output(3) == "new"
        saved = nb.saved()
        assert "uraynus" not in json.dumps(saved)
        assert saved["cells"][0]["outputs"][0]["data"]["text/plain"] in ("'second'", ["'second'"])


def test_an_update_after_running_again_does_not_touch_other_outputs():
    with Engine() as e:
        nb = Notebook(e, "h = display('a', display_id=True)", "h.update('b')")
        nb.finish()
        # the first cell now shows something else
        nb.call("sync", lines=["# %%", "display('z')", "# %%", "h.update('c')"],
                markers=[{"line": 0, "id": "cell0"}, {"line": 2, "id": "cell1"}])
        nb.finish()
        assert nb.output(0) == "'z'"


def test_output_of_a_thread_after_the_cell_is_done():
    code = """
import threading, time
def late():
    time.sleep(0.5)
    print('from the thread')
threading.Thread(target=late).start()
print('main')
"""
    with Engine() as e:
        nb = Notebook(e, code)
        nb.finish()
        nb.wait_output(0, "from the thread", timeout=5)
        assert nb.state(0) == "done"


def test_help_and_full_output():
    with Engine() as e:
        nb = Notebook(e, "len?", "for i in range(100): print(i)", "print('x' * 9_000_000)")
        nb.finish()
        nb.wait_output(0, "Return the number of items")
        assert nb.call("output_text", cell="cell1")["lines"][50][0][0] == "50"
        text = text_of(nb.call("output_text", cell="cell2"))
        assert len(text) < 5_000_000 and "all of it is in" in text


def test_clear():
    with Engine() as e:
        nb = Notebook(e, "print(1)", "print(2)")
        nb.finish()
        assert nb.call("clear", cells=["cell0"])["cells"] == ["cell0"]
        saved = nb.saved()["cells"]
        assert saved[0]["outputs"] == [] and saved[0]["execution_count"] is None
        assert saved[1]["outputs"]


def test_running_code_that_is_no_cell():
    with Engine() as e:
        nb = Notebook(e, "x = 20", "print(x)")
        nb.finish()
        before = nb.saved()
        shown = lambda: [p for p in nb.events("cell") if p["cell"] == "selection"]
        for code, state, text in [("x + 1", "done", "21"), ("1 / 0", "error", "ZeroDivisionError")]:
            since = len(e.log)
            nb.call("execute_code", code=code)
            nb.run(1)  # goes on after a failure
            e.wait(lambda: [p for p in nb.events("cell", since) if p["cell"] == "cell1" and p["state"] == "done"])
            assert shown()[-1]["state"] == state and text in text_of(shown()[-1]["rendered"])
        assert text_of(nb.call("output_text", cell="selection")).startswith("---")
        after = nb.saved()
        assert [c["outputs"] for c in after["cells"]] == [c["outputs"] for c in before["cells"]]
        # two selections and two cells later: only the cells counted
        assert after["cells"][1]["execution_count"] == before["cells"][1]["execution_count"] + 2


def test_a_moved_notebook_keeps_its_kernel():
    with Engine() as e:
        nb = Notebook(e, "x = 5", "print(x)")
        nb.finish(0)
        new = nb.path.replace("nb.ipynb", "new.ipynb")
        os.rename(nb.path, new)
        nb.call("moved", path=new)
        assert e.call("open", path=new, reload=True)["nb"] == nb.path
        nb.finish(1)
        assert nb.output(1) == "5"
