"""Which Python a notebook gets, and what happens while one is prepared."""

import base64
import hashlib
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from harness import Engine, Notebook, alive, wait_dead

WHO = "import sys, shutil; print(sys.prefix); print(shutil.which('python'))"


def folder(name="a project"):
    dir = Path(tempfile.mkdtemp(prefix="uraynus-test-")).resolve() / name
    dir.mkdir()
    return dir


def venv(prefix, ipykernel=True):
    """A real venv. It borrows ipykernel from this Python instead of installing it."""
    subprocess.run([sys.executable, "-m", "venv", "--without-pip", str(prefix)], check=True)
    if ipykernel:
        site = next(prefix.glob("lib/python3*/site-packages"))
        ours = next(p for p in sys.path if p.endswith("site-packages"))
        (site / "borrowed.pth").write_text(ours + "\n")
        (site / "ipykernel").symlink_to(Path(ours, "ipykernel"))
    return prefix


def fake_uv(script):
    """A PATH with a `uv` of our own and no Python kernel."""
    bin = folder("bin")
    uv = bin / "uv"
    uv.write_text("#!/bin/sh\n" + script)
    uv.chmod(0o755)
    return {"PATH": f"{bin}:/usr/bin:/bin"}


def test_the_project_venv_wins_and_is_activated():
    dir = folder()
    env = venv(dir / ".venv")
    other = venv(folder("elsewhere") / "tools")
    with Engine({"VIRTUAL_ENV": str(other)}) as e:
        (dir / "notebooks").mkdir()
        nb = Notebook(e, WHO, "import os; print(os.environ['VIRTUAL_ENV'])", dir=dir / "notebooks")
        assert nb.opened["python"] == f"{env}/bin/python3"
        nb.finish()
        assert nb.output(0).splitlines() == [str(env), f"{env}/bin/python"], nb.output(0)
        assert nb.output(1) == str(env)
        shown = [p["display_name"] for p in nb.events("kernel") if p["state"] == "starting"]
        assert shown[0].endswith("· a project"), shown
        assert nb.saved()["metadata"]["kernelspec"]["name"] == "python3"


def test_a_pick_is_remembered():
    dir = folder()
    venv(dir / ".venv")
    other = venv(folder("elsewhere") / "tools")
    state = {"XDG_STATE_HOME": str(folder("state")), "VIRTUAL_ENV": str(other)}
    with Engine(state) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.call("set_kernel", name=f"env:{other}")
        nb.finish()
        assert nb.output(0).startswith(str(other))
    with Engine(state) as e:
        nb = Notebook(e, WHO, dir=dir)
        assert nb.opened["python"].startswith(str(other))
        nb.finish()
        assert nb.output(0).startswith(str(other))


def test_poetry():
    dir = folder("poems")
    (dir / "pyproject.toml").write_text("[tool.poetry]\nname = 'poems'\n")
    mark = base64.urlsafe_b64encode(hashlib.sha256(str(dir).encode()).digest()).decode()[:8]
    cache = folder("cache")
    env = venv(cache / "virtualenvs" / f"poems-{mark}-py3.12")
    with Engine({"POETRY_CACHE_DIR": str(cache)}) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.output(0).startswith(str(env)), nb.output(0)


def test_a_broken_venv_is_said_and_passed_over():
    dir = folder()
    env = venv(dir / ".venv")
    for python in env.glob("bin/python*"):
        python.unlink()
    with Engine() as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.output(0).startswith(sys.prefix)
        assert any(k == "log" and "has lost its Python" in p["message"] for _, k, p in e.log)


def test_stop_and_close_while_preparing():
    dir = folder()
    venv(dir / ".venv", ipykernel=False)
    env = fake_uv(f'echo $$ > "{dir}/pid"; sleep 60')
    pid = dir / "pid"

    def started():
        end = time.monotonic() + 10
        while not (pid.exists() and pid.read_text().strip()):
            assert time.monotonic() < end
            time.sleep(0.02)
        found = int(pid.read_text())
        pid.unlink()
        assert alive(found)
        return found

    with Engine(env) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.run()
        first = started()
        assert nb.kernel() == "preparing"
        nb.call("interrupt")
        nb.wait_state(0, "aborted", timeout=1)
        nb.wait_kernel("off", timeout=1)
        wait_dead(first, timeout=1)
        nb.run()
        second = started()
        nb.call("close")
        wait_dead(second, timeout=1)
        nb = Notebook(e, WHO, dir=dir)
        nb.run()
        third = started()
        e.proc.kill()
        wait_dead(third, timeout=2)


def test_a_failed_installation_is_explained():
    dir = folder()
    venv(dir / ".venv", ipykernel=False)
    with Engine(fake_uv("echo 'no network' >&2; exit 2")) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.state(0) == "aborted"
        nb.wait_kernel("dead")
        message = nb.events("kernel")[-1]["message"]
        assert "no network" in message and "ipykernel" in message, message
    with Engine(fake_uv("echo 'Caused by: error sending request for url (https://pypi.org/simple/pip/)' >&2; exit 2")) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        nb.wait_kernel("dead")
        assert "is there a network?" in nb.events("kernel")[-1]["message"]


def test_a_kernel_that_cannot_start_is_explained():
    dir = folder()
    env = venv(dir / ".venv")
    site = next(env.glob("lib/python3*/site-packages"))
    (site / "ipykernel_launcher.py").write_text("raise RuntimeError('broken install')")
    (site / "borrowed.pth").unlink()
    with Engine() as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.state(0) == "aborted"
        nb.wait_kernel("dead")
        message = nb.events("kernel")[-1]["message"]
        assert message.startswith("Could not start Python 3") and "broken install" in message, message


def test_opening_is_fast():
    with Engine() as e:
        nb = Notebook(e, "1")
        start = time.monotonic()
        for _ in range(20):
            e.call("open", path=nb.path, reload=True)
        assert (time.monotonic() - start) / 20 < 0.03
