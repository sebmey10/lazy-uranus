"""Drives the real engine over stdin/stdout, against real kernels.

    python tests/engine/run.py [name …]      # with ipykernel in this Python
"""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
ENGINE = os.environ.get("URAYNUS_BIN") or str(ROOT / f"target/release/uraynus{EXE}")
# a child of a kernel that would run for minutes
SLEEPER = "subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(300)']).pid"


def own_folder(*unix, home=None):
    """Where the engine keeps files of its own; `unix` are the candidates on Linux."""
    if WINDOWS:
        base = os.environ["LOCALAPPDATA"]
    elif sys.platform == "darwin":
        base = Path(home or Path.home()) / "Library/Application Support"
    else:
        base = next(filter(None, unix))
    return Path(base, "lazy-uraynus")


def text_of(rendered):
    """What the user sees of a cell's output."""
    lines = (rendered or {}).get("lines") or []
    return "\n".join("".join(chunk[0] for chunk in line) for line in lines)


class Engine:
    def __init__(self, env=None):
        # kernels run in this Python
        path = os.path.dirname(sys.executable) + os.pathsep + os.environ["PATH"]
        state = {"XDG_STATE_HOME": tempfile.mkdtemp(prefix="uraynus-test-"), **(env or {})}
        self.recovery = own_folder(state["XDG_STATE_HOME"]) / "recovery"
        self.proc = subprocess.Popen(
            [ENGINE],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env={**os.environ, "PATH": path, **state},
            # what Neovim's own server process hands down: Ctrl-C is turned off
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if WINDOWS else 0,
        )
        self.next_id = 0
        self.replies = {}
        self.events = queue.Queue()
        self.log = []  # every event, in order
        self.biggest = 0
        self.arrived = threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            self.biggest = max(self.biggest, len(line))
            msg = json.loads(line)
            with self.arrived:
                if "event" in msg:
                    self.log.append((time.monotonic(), msg["event"], msg["params"]))
                else:
                    self.replies[msg["id"]] = msg
                self.arrived.notify_all()

    def send(self, method, **params):
        self.next_id += 1
        req = {"id": self.next_id, "method": method, "params": params}
        self.proc.stdin.write((json.dumps(req) + "\n").encode())
        self.proc.stdin.flush()
        return self.next_id

    def wait(self, what, timeout=40):
        """Wait until `what()` is true, looking again whenever something arrives."""
        end = time.monotonic() + timeout
        with self.arrived:
            while not (found := what()):
                left = end - time.monotonic()
                if left <= 0:
                    raise AssertionError("timed out; last events:\n" + self.tail())
                self.arrived.wait(min(left, 0.2))
            return found

    def answer(self, id, timeout=40):
        msg = self.wait(lambda: self.replies.get(id), timeout)
        if "error" in msg:
            raise RuntimeError(msg["error"])
        return msg["result"]

    def call(self, method, timeout=40, **params):
        return self.answer(self.send(method, **params), timeout)

    def tail(self, n=12):
        return "\n".join(json.dumps(e[1:])[:300] for e in self.log[-n:])

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(10)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.proc.poll() is None:
            self.close()


class Notebook:
    """A notebook in a folder of its own, with one cell per string."""

    def __init__(self, engine, *cells, dir=None, name="nb.ipynb"):
        self.engine = engine
        self.dir = Path(dir or tempfile.mkdtemp(prefix="uraynus-test-"))
        self.path = str(self.dir / name)
        self.ids = [f"cell{i}" for i in range(len(cells))]
        self.cells = list(cells)
        self.write()
        self.opened = engine.call("open", path=self.path, reload=True)
        assert self.opened["nb"] == self.path

    def write(self):
        cells = [
            {"cell_type": "code", "id": i, "metadata": {}, "source": c, "outputs": [], "execution_count": None}
            for i, c in zip(self.ids, self.cells)
        ]
        nb = {"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5}
        Path(self.path).write_text(json.dumps(nb))

    def call(self, method, **params):
        return self.engine.call(method, nb=self.path, **params)

    def run(self, *which):
        """Start cells (all, without arguments)."""
        self.since = len(self.engine.log)
        ids = [self.ids[i] for i in which] or self.ids
        self.call("execute", cells=ids)

    def events(self, kind, since=0):
        return [p for _, e, p in self.engine.log[since:] if e == kind and p.get("nb") == self.path]

    def state(self, i):
        seen = [p["state"] for p in self.events("cell") if p["cell"] == self.ids[i]]
        return seen[-1] if seen else None

    def output(self, i):
        seen = [p for p in self.events("cell") if p["cell"] == self.ids[i] and "rendered" in p]
        return text_of(seen[-1]["rendered"]) if seen else ""

    def kernel(self):
        seen = self.events("kernel")
        return seen[-1]["state"] if seen else None

    def wait_state(self, i, *states, timeout=40):
        self.engine.wait(lambda: self.state(i) in states, timeout)

    def wait_output(self, i, text, timeout=40):
        self.engine.wait(lambda: text in self.output(i), timeout)

    def wait_kernel(self, *states, timeout=40):
        self.engine.wait(lambda: self.kernel() in states, timeout)

    def finish(self, *which, timeout=60):
        """Run cells and wait until none of them is waiting or running."""
        self.run(*which)
        over = ("done", "error", "aborted")
        for i in which or range(len(self.ids)):
            self.engine.wait(
                lambda i=i: any(
                    p["cell"] == self.ids[i] and p["state"] in over for p in self.events("cell", self.since)
                ),
                timeout,
            )

    def saved(self):
        self.call("save")
        return json.loads(Path(self.path).read_text("utf-8"))


def alive(pid):
    """Is it running? (A zombie is not.)"""
    if WINDOWS:
        import ctypes

        SYNCHRONIZE, TIMEOUT = 0x100000, 258
        kernel32 = ctypes.WinDLL("kernel32")
        kernel32.OpenProcess.restype = ctypes.c_void_p
        handle = ctypes.c_void_p(kernel32.OpenProcess(SYNCHRONIZE, False, pid))
        if not handle:
            return False
        running = kernel32.WaitForSingleObject(handle, 0) == TIMEOUT
        kernel32.CloseHandle(handle)
        return running
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout
    return state.strip() != "" and not state.startswith("Z")


def wait_dead(*pids, timeout=10):
    end = time.monotonic() + timeout
    while any(alive(p) for p in pids):
        if time.monotonic() > end:
            raise AssertionError(f"still running: {[p for p in pids if alive(p)]}")
        time.sleep(0.05)
