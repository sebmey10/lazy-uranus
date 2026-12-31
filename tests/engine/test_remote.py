"""Kernels on a Jupyter server. Set JUPYTER_SERVER to a `jupyter-server` program to run."""

import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

from harness import Engine, Notebook, alive

PROGRAM = os.environ.get("JUPYTER_SERVER") or shutil.which("jupyter-server")
MISSING = not PROGRAM and "no jupyter-server"
TOKEN = "s3cret+/token"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def certificate():
    """One for this machine that nobody but us trusts."""
    dir = Path(tempfile.mkdtemp(prefix="uraynus-test-"))
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
         "-addext", "subjectAltName=IP:127.0.0.1", "-addext", "basicConstraints=critical,CA:FALSE",
         "-keyout", dir / "key.pem", "-out", dir / "cert.pem"],
        check=True, capture_output=True,
    )
    return dir


class Server:
    def __init__(self, certificate=None):
        self.scheme = "https" if certificate else "http"
        self.port = free_port()
        self.log = Path(tempfile.mkdtemp(prefix="uraynus-test-")) / "server.log"
        env = {**os.environ, "JUPYTER_TOKEN": TOKEN}
        env["PATH"] = os.path.dirname(PROGRAM) + os.pathsep + env["PATH"]
        self.proc = subprocess.Popen(
            [PROGRAM, f"--port={self.port}", "--no-browser", "--allow-root", "--ServerApp.base_url=/hub/me/"]
            + ([f"--certfile={certificate}/cert.pem", f"--keyfile={certificate}/key.pem"] if certificate else []),
            cwd=self.log.parent, env=env, stdout=self.log.open("w"), stderr=subprocess.STDOUT,
        )
        self.url = f"{self.scheme}://127.0.0.1:{self.port}/hub/me/lab/tree/x.ipynb?token=s3cret%2B%2Ftoken"
        end = time.monotonic() + 30
        while True:
            try:
                self.kernels()
                return
            except OSError:
                assert time.monotonic() < end, self.log.read_text()
                time.sleep(0.1)

    def api(self, method, path, port=None):
        url = f"{self.scheme}://127.0.0.1:{port or self.port}/hub/me/api/{path}"
        req = urllib.request.Request(url, method=method, headers={"Authorization": f"token {TOKEN}"})
        tls = urllib.request.HTTPSHandler(context=ssl._create_unverified_context())
        with urllib.request.build_opener(urllib.request.ProxyHandler({}), tls).open(req, timeout=10) as answer:
            return json.loads(answer.read() or "null")

    def kernels(self):
        return self.api("GET", "kernels")

    def __enter__(self):
        return self

    def __exit__(self, *_):
        for k in self.kernels():
            self.api("DELETE", f"kernels/{k['id']}")
        self.proc.terminate()
        self.proc.wait(10)


class Cable:
    """A TCP relay that can be unplugged."""

    def __init__(self, to):
        self.to = to
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.open = []
        self.plugged = True
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            a, _ = self.listener.accept()
            if not self.plugged:
                a.close()
                continue
            b = socket.create_connection(("127.0.0.1", self.to))
            self.open += [a, b]
            for x, y in ((a, b), (b, a)):
                threading.Thread(target=self.copy, args=(x, y), daemon=True).start()

    def copy(self, x, y):
        try:
            while data := x.recv(65536):
                y.sendall(data)
        except OSError:
            pass
        for s in (x, y):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def unplug(self):
        self.plugged = False
        for s in self.open:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.open = []


def test_a_kernel_on_a_server():
    if MISSING:
        return MISSING
    with Server() as server, Engine() as e:
        nb = Notebook(
            e, "import os, time; pid = os.getpid(); print(pid)", "input('?')", "import asyncio\nprint('go')\nawait asyncio.sleep(60)",
            "print('x' * 3_000_000)", "from IPython.display import Image; Image(b'\\x89PNG....')",
        )
        found = nb.call("connect", url=server.url)
        assert found["host"] == "127.0.0.1"
        assert [k["name"] for k in found["kernels"]] == ["python3"] and not found["kernels"][0]["running"]
        nb.call("connect", url=server.url, name="python3")
        nb.finish(0)
        pid = int(nb.output(0))
        assert len(server.kernels()) == 1
        nb.run(1)
        e.wait(lambda: nb.events("input_request"))
        nb.call("input_reply", value="yes")
        nb.wait_state(1, "done")
        assert nb.output(1) == "'yes'"
        nb.run(2)
        nb.wait_output(2, "go")
        nb.call("interrupt")
        nb.wait_state(2, "error", timeout=5)
        nb.finish(3, 4)
        assert "print" in nb.call("complete", code="pri", cursor_pos=3)["matches"]
        # restart: another kernel, the old one is gone
        nb.call("restart")
        nb.finish(0)
        assert int(nb.output(0)) != pid and len(server.kernels()) == 1
        saved = json.dumps(nb.saved())
        assert "s3cret" not in saved and str(server.port) not in saved
        assert "s3cret" not in json.dumps([x[1:] for x in e.log])
        nb.call("shutdown")
        end = time.monotonic() + 5
        while server.kernels():
            assert time.monotonic() < end
            time.sleep(0.1)


def test_leaving_and_coming_back():
    if MISSING:
        return MISSING
    with Server() as server:
        with Engine() as e:
            nb = Notebook(e, "import os, time; model = 'trained'; print(os.getpid())", "time.sleep(4)")
            nb.call("connect", url=server.url, name="python3")
            nb.finish(0)
            pid = int(nb.output(0))
            nb.run(1)
            nb.wait_state(1, "running")
        assert alive(pid), "the kernel goes on"
        with Engine() as e:
            nb = Notebook(e, "print(model)", "import os; print(os.getpid())", "print(model)")
            running = [k for k in nb.call("connect", url=server.url)["kernels"] if k["running"]]
            assert len(running) == 1
            nb.call("connect", url=server.url, name=running[0]["name"])  # still busy
            nb.finish(0, 1)
            assert nb.output(0) == "trained" and int(nb.output(1)) == pid
            nb.call("restart")
            nb.finish(2)
            assert "NameError" in nb.output(2), "restarting clears it"
            # it isn't ours: switching to a local kernel leaves it alone
            nb.call("set_kernel", name=e.call("kernels", cwd=str(nb.dir))[0]["name"])
            nb.finish(1)
            assert len(server.kernels()) == 1


def test_a_lost_connection():
    if MISSING:
        return MISSING
    with Server() as server, Engine() as e:
        cable = Cable(server.port)
        nb = Notebook(e, "import time\nfor i in range(12): print(i); time.sleep(0.5)", "print('next')")
        nb.call("connect", url=server.url.replace(str(server.port), str(cable.port)), name="python3")
        nb.run()
        nb.wait_output(0, "2")
        cable.unplug()
        time.sleep(5)
        assert nb.state(0) == "running"
        cable.plugged = True
        nb.wait_state(1, "done", timeout=20)
        assert nb.output(0).split() == [str(i) for i in range(12)], nb.output(0)
        said = [p["message"] for _, k, p in e.log if k == "log"]
        assert len(said) == 2 and "Lost the connection" in said[0] and "again" in said[1], said


def test_a_kernel_that_dies_over_there():
    if MISSING:
        return MISSING
    with Server() as server, Engine() as e:
        nb = Notebook(e, "import os; os._exit(1)", "print('fine')")
        nb.call("connect", url=server.url, name="python3")
        nb.finish()
        assert "died on 127.0.0.1" in nb.output(0) and nb.state(1) == "aborted"
        nb.finish(1)
        assert nb.output(1) == "fine"


def test_wrong_addresses():
    if MISSING:
        return MISSING

    def error(url):
        try:
            nb.call("connect", url=url)
        except RuntimeError as err:
            return str(err)

    with Server() as server, Engine() as e:
        nb = Notebook(e, "1")
        wrong = re.sub("token=.*", "token=wrong", server.url)
        assert "valid token" in error(wrong) and "wrong" not in error(wrong)
        assert "could not reach" in error(f"http://127.0.0.1:{free_port()}/?token=abc")
        assert "address" in error("ftp://x")


def test_https():
    """The websocket and the REST calls both check the certificate."""
    if MISSING:
        return MISSING
    trusted = certificate()
    with Server(trusted) as server:
        with Engine({"SSL_CERT_FILE": f"{trusted}/cert.pem"}) as e:
            nb = Notebook(e, "print(6 * 7)")
            nb.call("connect", url=server.url, name="python3")
            nb.finish()
            assert nb.output(0) == "42"
            nb.call("shutdown")
        with Engine() as e:
            nb = Notebook(e, "print(6 * 7)")
            try:
                nb.call("connect", url=server.url)
                raise AssertionError("an unknown certificate was accepted")
            except RuntimeError as err:
                assert "certificate" in str(err).lower(), err
                assert TOKEN not in str(err)
