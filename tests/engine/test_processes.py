"""No process outlives its notebook, however the end comes."""

import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from harness import ENGINE, ROOT, SLEEPER, WINDOWS, Engine, Notebook, alive, own_folder, wait_dead
from test_environments import venv

# a kernel with a child that ignores polite requests, like a stuck server
STUBBORN = """
import os, signal, subprocess, sys
child = subprocess.Popen([sys.executable, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(300)'])
print(os.getpid(), child.pid)
"""

WORKERS = """
import os, time, multiprocessing as mp
from torch.utils.data import DataLoader
class Data(list):
    def __getitem__(self, i):
        return i
it = iter(DataLoader(Data(range(100000)), num_workers=2))
next(it)
print(os.getpid(), *[p.pid for p in mp.active_children()])
"""


def pids_of(nb):
    nb.finish()
    return [int(p) for p in nb.output(0).split()]


def test_engine_killed():
    e = Engine()
    pids = pids_of(Notebook(e, STUBBORN))
    e.proc.kill()
    e.proc.wait()
    wait_dead(*pids, timeout=3)


def test_engine_killed_with_data_loader_workers():
    try:
        import torch  # noqa: F401
    except ImportError:
        return "no torch"
    e = Engine()
    pids = pids_of(Notebook(e, WORKERS))
    assert len(pids) == 3
    e.proc.kill()
    e.proc.wait()
    wait_dead(*pids, timeout=3)


def test_engine_told_to_stop():
    for how in ["close"] if WINDOWS else ["close", signal.SIGTERM, signal.SIGHUP]:
        e = Engine()
        pids = pids_of(Notebook(e, STUBBORN))
        start = time.monotonic()
        if how == "close":
            e.proc.stdin.close()
        else:
            e.proc.send_signal(how)
        assert e.proc.wait(5) == 0
        assert time.monotonic() - start < 1.5, "Neovim doesn't wait longer"
        wait_dead(*pids, timeout=1)


def test_kernel_dies_and_leaves_children():
    with Engine() as e:
        nb = Notebook(e, STUBBORN, "import os; os._exit(1)")
        nb.finish()
        pids = [int(p) for p in nb.output(0).split()]
        wait_dead(*pids)


def test_guards_go_with_their_kernels():
    if WINDOWS:
        return "job objects need no guard"
    with Engine() as e:
        nb = Notebook(e, "print(1)")
        for _ in range(3):
            nb.finish()
            nb.call("restart")
        nb.finish()

        def children():
            out = subprocess.run(["ps", "-axo", "ppid=,args="], capture_output=True, text=True).stdout
            return [line for line in out.splitlines() if line.split()[0] == str(e.proc.pid) and "guard" in line]

        end = time.monotonic() + 5
        while len(children()) != 1:
            assert time.monotonic() < end, children()
            time.sleep(0.1)


def test_connection_files_are_private_and_temporary():
    runtime = tempfile.mkdtemp(prefix="uraynus-test-")
    # on macOS and Windows this is one folder for all: a kernel of our own tells its files apart
    folder, project = own_folder(runtime), Path(tempfile.mkdtemp(prefix="uraynus-test-")).resolve()
    venv(project / ".venv")

    def mode(file):
        try:
            mode = file.stat().st_mode & 0o777
            return mode if project.name in file.read_text() else None
        except OSError:
            return None  # gone already

    with Engine({"XDG_RUNTIME_DIR": runtime}) as e:
        nb = Notebook(e, "print('up')", dir=project)
        nb.finish()  # makes the folder
        left = folder / "kernel-left-by-a-crash.json"
        left.write_text("{}")
        os.utime(left, (1, 1))
        nb.call("restart")
        nb.run()
        modes = {}
        while nb.state(0) != "done":
            for f in set(folder.glob("kernel-*.json")) - set(modes):
                if seen := mode(f):
                    modes[f] = seen
            time.sleep(0.005)
        assert not left.exists()
        # on Windows a user's folders are closed to others
        assert list(modes.values()) == [0o666 if WINDOWS else 0o600], modes
        e.wait(lambda: not any(f.exists() for f in modes), 10)


def test_neovim_killed():
    nvim = os.environ.get("NVIM_BIN", "nvim")
    try:
        subprocess.run([nvim, "--version"], capture_output=True)
    except FileNotFoundError:
        return "no nvim"
    dir = Path(tempfile.mkdtemp(prefix="uraynus-test-"))
    pids_file = dir / "pids"
    script = f"""
        vim.opt.rtp:prepend({str(ROOT)!r})
        vim.cmd('runtime plugin/uraynus.lua')
        require('uraynus').setup({{ binary = {ENGINE!r} }})
        vim.cmd.edit(vim.fn.tempname() .. '.ipynb')
        local buf, nb = vim.api.nvim_get_current_buf(), require('uraynus.notebook')
        local code = [[import os, subprocess, sys; print(os.getpid(), os.getppid(), {SLEEPER})]]
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, {{ '# %%', code }})
        vim.api.nvim_win_set_cursor(0, {{ 2, 0 }})
        nb.run('cell')
        vim.wait(30000, function()
          local c = nb.bufs[buf].cells[nb.layout(buf)[1].id] or {{}}
          if c.state ~= 'done' then return false end
          local text = ''
          for _, chunk in ipairs(c.rendered.lines[1]) do text = text .. chunk[1] end
          vim.fn.writefile({{ text }}, {str(pids_file)!r})
          return true
        end, 50)
        vim.wait(60000)
    """
    lua = dir / "script.lua"
    lua.write_text(script)
    env = {**os.environ, "PATH": os.path.dirname(sys.executable) + os.pathsep + os.environ["PATH"]}
    proc = subprocess.Popen(
        [nvim, "--headless", "-u", "NONE", "-c", f"luafile {lua}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
    )
    try:
        end = time.monotonic() + 30
        while not (pids_file.exists() and pids_file.read_text().strip()):
            assert time.monotonic() < end, "the cell didn't run"
            time.sleep(0.05)
        pids = [int(p) for p in pids_file.read_text().split()]
        assert len(pids) == 3 and all(alive(p) for p in pids)
    finally:
        proc.kill()
        proc.wait()
    wait_dead(*pids, timeout=5)
