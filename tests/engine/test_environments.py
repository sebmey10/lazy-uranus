"""Which Python a notebook gets, and what happens while one is prepared."""

import base64
import hashlib
import io
import os
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

from harness import WINDOWS, Engine, Notebook, alive, own_folder, wait_dead

SITE = "Lib/site-packages" if WINDOWS else "lib/python3*/site-packages"

WHO = "import sys, shutil; print(sys.prefix); print(shutil.which('python'))"


def folder(name="a project"):
    dir = Path(tempfile.mkdtemp(prefix="uraynus-test-")).resolve() / name
    dir.mkdir()
    return dir


def python_of(prefix, name="python"):
    return prefix / "Scripts" / f"{name}.exe" if WINDOWS else prefix / "bin" / name


def link(path, folder):
    if WINDOWS:
        import _winapi

        _winapi.CreateJunction(str(folder), str(path))  # a symlink needs a permission
    else:
        path.symlink_to(folder)


def venv(prefix, ipykernel=True):
    """A real venv."""
    subprocess.run([sys.executable, "-m", "venv", "--without-pip", str(prefix)], check=True)
    if ipykernel:
        lend_ipykernel(prefix)
    return prefix


def lend_ipykernel(prefix):
    """Instead of installing it: use the one of this Python."""
    site = next(prefix.glob(SITE))
    ours = next(p for p in sys.path if p.endswith("site-packages"))
    (site / "borrowed.pth").write_text(ours + "\n")
    link(site / "ipykernel", Path(ours, "ipykernel"))


def fake_uv(script):
    """A PATH with a `uv` of our own, in Python, and no Python kernel."""
    bin = folder("bin")
    if WINDOWS:
        from pip._vendor.distlib import scripts  # has the .exe that pip starts scripts with

        code = io.BytesIO()
        with zipfile.ZipFile(code, "w") as z:
            z.writestr("__main__.py", script)
        launcher = Path(scripts.__file__).with_name("t64.exe").read_bytes()
        (bin / "uv.exe").write_bytes(launcher + f"#!{sys.executable}\n".encode() + code.getvalue())
        return {"PATH": f"{bin};{os.environ['SystemRoot']}\\System32"}
    uv = bin / "uv"
    uv.write_text(f"#!{sys.executable}\n{script}")
    uv.chmod(0o755)
    return {"PATH": f"{bin}:/usr/bin:/bin"}


def test_the_project_venv_wins_and_is_activated():
    dir = folder()
    env = venv(dir / ".venv")
    other = venv(folder("elsewhere") / "tools")
    with Engine({"VIRTUAL_ENV": str(other)}) as e:
        (dir / "notebooks").mkdir()
        slow = "import time; print('go', flush=True); time.sleep(60)"
        nb = Notebook(e, WHO, "import os; print(os.environ['VIRTUAL_ENV'])", slow, "print(os.getpid())", dir=dir / "notebooks")
        assert nb.opened["python"] == str(python_of(env, "python" if WINDOWS else "python3"))
        nb.finish(0, 1)
        prefix, python = nb.output(0).splitlines()
        assert prefix == str(env) and os.path.normcase(python) == os.path.normcase(python_of(env)), nb.output(0)
        assert nb.output(1) == str(env)
        shown = [p["display_name"] for p in nb.events("kernel") if p["state"] == "starting"]
        assert shown[0].endswith("· a project"), shown
        assert nb.saved()["metadata"]["kernelspec"]["name"] == "python3"
        # on Windows the venv's python.exe only starts the real one
        nb.run(2)
        nb.wait_output(2, "go")
        nb.call("interrupt")
        nb.wait_state(2, "error", timeout=5)
        nb.finish(3)
        e.proc.kill()
        wait_dead(int(nb.output(3)), timeout=3)


def test_a_python_that_is_not_on_path():
    """python.org's installer leaves PATH alone, and Windows has a `python` that opens the Store."""
    if not WINDOWS:
        return "only Windows has Pythons that no shell can find"
    apps = folder("WindowsApps")
    (apps / "python.exe").write_bytes(b"")
    installed = Path(os.environ["LOCALAPPDATA"], "Programs", "Python", "Python399")
    installed.parent.mkdir(parents=True, exist_ok=True)
    link(installed, Path(sys.executable).parent)
    try:
        with Engine({"PATH": f"{apps};{os.environ['SystemRoot']}\\System32"}) as e:
            nb = Notebook(e, "import sys; print(sys.version_info[:2])", dir=folder())
            python = nb.opened["python"]
            assert os.path.samefile(python, sys.executable) and not python.startswith("\\\\?"), python
            nb.finish()
            assert nb.output(0) == str(sys.version_info[:2])
    finally:
        installed.rmdir()  # only the link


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
    mark = base64.urlsafe_b64encode(hashlib.sha256(os.path.normcase(dir).encode()).digest()).decode()[:8]
    cache = folder("cache")
    env = venv(cache / "virtualenvs" / f"poems-{mark}-py3.12")
    with Engine({"POETRY_CACHE_DIR": str(cache)}) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.output(0).startswith(str(env)), nb.output(0)


def test_a_broken_venv_is_said_and_passed_over():
    dir = folder()
    env = venv(dir / ".venv")
    for python in python_of(env).parent.glob("python*"):
        python.unlink()
    with Engine() as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.output(0).startswith(sys.prefix)
        assert any(k == "log" and "has lost its Python" in p["message"] for _, k, p in e.log)


def test_stop_and_close_while_preparing():
    dir = folder()
    venv(dir / ".venv", ipykernel=False)
    pid = dir / "pid"
    env = fake_uv(f"import os, time; open({str(pid)!r}, 'w').write(str(os.getpid())); time.sleep(60)")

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


def test_an_environment_of_our_own():
    """For a machine without a Python kernel. Two Neovims need it at the same time."""
    if WINDOWS:
        return "the folder for it can't be moved, tests/auto_env.lua makes a real one"
    script = f"""
import pathlib, sys, time
sys.path.insert(0, {os.path.dirname(__file__)!r})
from test_environments import lend_ipykernel, venv
if sys.argv[1] == "venv":
    if pathlib.Path(sys.argv[-1]).exists():
        sys.exit("A virtual environment already exists")
    venv(pathlib.Path(sys.argv[-1]), ipykernel=False)
elif sys.argv[1] == "pip":
    prefix = pathlib.Path(sys.argv[4]).parent.parent
    lend_ipykernel(prefix)
    (prefix / "installed").open("a").write("x")
time.sleep(0.5)
"""
    home = folder("home")
    env = {**fake_uv(script), "HOME": str(home), "XDG_DATA_HOME": str(home)}
    with Engine(env) as one, Engine(env) as two:
        nbs = [Notebook(e, WHO, dir=folder()) for e in (one, two)]
        for nb in nbs:
            nb.run()
        for nb in nbs:
            nb.wait_state(0, "done")
        prefix = Path(nbs[0].output(0).splitlines()[0])
        assert prefix == own_folder(home, home=home).resolve() / "python", prefix
        assert nbs[0].output(0) == nbs[1].output(0)
        assert (prefix / "installed").read_text() == "x", "installed once"
    for python in (prefix / "bin").glob("python*"):
        python.unlink()  # an upgrade of the system takes it away
    with Engine(env) as e:
        nb = Notebook(e, WHO, dir=folder())
        nb.finish()
        assert nb.output(0).startswith(str(prefix)), nb.kernel()


def test_a_failed_installation_is_explained():
    dir = folder()
    venv(dir / ".venv", ipykernel=False)
    with Engine(fake_uv("import sys; sys.exit('no network')")) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        assert nb.state(0) == "aborted"
        nb.wait_kernel("dead")
        message = nb.events("kernel")[-1]["message"]
        assert "no network" in message and "ipykernel" in message, message
    with Engine(fake_uv("import sys; sys.exit('Caused by: error sending request for url (https://pypi.org/simple/pip/)')")) as e:
        nb = Notebook(e, WHO, dir=dir)
        nb.finish()
        nb.wait_kernel("dead")
        assert "is there a network?" in nb.events("kernel")[-1]["message"]


def test_a_kernel_that_cannot_start_is_explained():
    dir = folder()
    env = venv(dir / ".venv")
    site = next(env.glob(SITE))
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
