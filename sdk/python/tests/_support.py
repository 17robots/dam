"""Test helpers: puts ../src on sys.path, finds dam, writes fixtures."""

from __future__ import annotations

import os
import shutil
import socket
import stat
import sys
import tempfile
import textwrap
import threading
import unittest
from typing import List, Optional

HERE = os.path.dirname(os.path.abspath(__file__))
SDK_DIR = os.path.dirname(HERE)
SRC = os.path.join(SDK_DIR, "src")
if SRC not in sys.path:
    sys.path.insert(0, SRC)

DAM_ROOT = os.path.normpath(os.path.join(SDK_DIR, "..", ".."))
EXAMPLES_TESTING = os.path.join(DAM_ROOT, "examples", "testing")


def dam_bin() -> Optional[str]:
    """$DAM_BIN, else ../../build/dam relative to the SDK directory."""
    env = os.environ.get("DAM_BIN")
    if env:
        return env
    p = os.path.join(DAM_ROOT, "build", "dam")
    return p if os.access(p, os.X_OK) else None


DAM = dam_bin()
HAVE_DAM = DAM is not None and bool(os.access(DAM, os.X_OK) or shutil.which(DAM))
needs_dam = unittest.skipUnless(
    HAVE_DAM, "dam binary not found: set DAM_BIN or build ../../build/dam"
)

API_STACK = textwrap.dedent(
    """\
    name = api
    inputs {
      msg { type = string }
      n { type = int, default = 1 }
      tags { type = list, default = [] }
      pw { type = string, default = hunter2, sensitive = true }
    }
    resources {
      f { kind = local.file, path = "./out/f.txt", content = "${input.msg} ${input.n} ${input.tags}" }
      s { kind = local.file, path = "./out/s.txt", content = "${input.pw}" }
    }
    outputs {
      msg = "${input.msg}"
      path = "${ref.f.path}"
      secret = { value = "${input.pw}", sensitive = true }
    }
    """
)

DENY_POLICY = textwrap.dedent(
    """\
    rules {
      "no-f" {
        kinds = ["local.file"]
        forbid { path = "./out/f.txt" }
        message = "f is not allowed"
      }
    }
    """
)

PRICES = textwrap.dedent(
    """\
    prices {
      "local.file" { flat = 1.50 }
    }
    """
)

SECRET = "hunter2"


class TempDirCase(unittest.TestCase):
    """A fresh temporary directory per test, removed afterwards."""

    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="dam-sdk-py-")
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def write(self, name: str, content: str, mode: Optional[int] = None) -> str:
        path = os.path.join(self.tmp, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(content)
        if mode is not None:
            os.chmod(path, mode)
        return path

    def fake_dam(self, body: str) -> str:
        """An executable Python script standing in for dam."""
        script = "#!%s\n%s" % (sys.executable, textwrap.dedent(body))
        return self.write(
            "fake-dam", script, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP
        )


class SilentServer:
    """A 127.0.0.1 socket on a kernel-chosen port that accepts connections and never
    answers."""

    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.conns: List[socket.socket] = []
        self._closed = threading.Event()
        self._t = threading.Thread(target=self._accept, daemon=True)
        self._t.start()

    def _accept(self) -> None:
        while not self._closed.is_set():
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(c)

    def close(self) -> None:
        self._closed.set()
        for c in self.conns:
            c.close()
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()
        self._t.join(timeout=2)


def pid_gone(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return False
