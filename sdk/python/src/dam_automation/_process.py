"""Running one dam command: spawn, stream stdout/stderr, cancel, collect."""

from __future__ import annotations

import collections
import json
import math
import os
import queue
import signal
import subprocess
import threading
import time
from dataclasses import dataclass, field
from typing import (
    IO,
    Any,
    Callable,
    Deque,
    Dict,
    List,
    Mapping,
    Optional,
    Protocol,
    Sequence,
    Tuple,
)

from .events import EVENT_SCHEMA, Event, parse_event

RESULT_SCHEMA = "dam.result/v1"
STDERR_TAIL_BYTES = 64 * 1024
# How long to keep reading after dam exited when something it started still holds
# its stdout or stderr open.
_DRAIN_AFTER_EXIT = 2.0
_POLL = 0.05

EventCallback = Callable[[Event], None]
StderrCallback = Callable[[str], None]


class CancelToken(Protocol):
    """Anything with ``is_set()``, such as :class:`threading.Event`."""

    def is_set(self) -> bool: ...


@dataclass
class Outcome:
    argv: List[str]
    pid: int
    exit_code: Optional[int]
    result: Optional[Dict[str, Any]]
    stderr: str
    stopped: Optional[str] = None  # "timeout" or "cancel"
    unknown_schema: Optional[str] = None
    stray_stdout: List[str] = field(default_factory=list)


# What the SDK leaves dam after its own grace (DAM_INTERRUPT_GRACE): dam's forced
# stop, which pushes the state and releases the lock, takes at most 5 seconds.
INTERRUPT_GRACE_MARGIN = 6.0


def find_dam(explicit: Optional[str] = None) -> str:
    """The dam binary: ``explicit``, else ``$DAM_BIN``, else ``dam`` (on PATH). A
    relative path (one with a directory part) is made absolute against this
    process's working directory, since dam runs in the stack's directory."""
    path = explicit or os.environ.get("DAM_BIN") or "dam"
    seps = [os.sep] + ([os.altsep] if os.altsep else [])
    if any(sep in path for sep in seps) and not os.path.isabs(path):
        path = os.path.abspath(path)
    return path


def _pump(stream: IO[bytes], kind: str, q: "queue.Queue[Tuple[str, Optional[bytes]]]") -> None:
    try:
        for line in iter(stream.readline, b""):
            q.put((kind, line))
    except (OSError, ValueError):
        pass
    finally:
        q.put((kind, None))


def _interrupt(proc: "subprocess.Popen[bytes]") -> None:
    if proc.poll() is not None:
        return
    try:
        if hasattr(signal, "SIGINT") and os.name != "nt":
            proc.send_signal(signal.SIGINT)
        else:  # pragma: no cover - Windows
            proc.terminate()
    except OSError:
        pass


def _kill(proc: "subprocess.Popen[bytes]") -> None:
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass


class _Tail:
    """The last ``limit`` bytes of text."""

    def __init__(self, limit: int = STDERR_TAIL_BYTES) -> None:
        self.limit = limit
        self.parts: Deque[bytes] = collections.deque()
        self.size = 0

    def add(self, b: bytes) -> None:
        self.parts.append(b)
        self.size += len(b)
        while self.size - len(self.parts[0]) >= self.limit:
            self.size -= len(self.parts.popleft())
        if self.size > self.limit:
            first = self.parts.popleft()[self.size - self.limit:]
            self.parts.appendleft(first)
            self.size = self.limit

    def text(self) -> str:
        return b"".join(self.parts).decode("utf-8", errors="replace")


def run(
    argv: Sequence[str],
    *,
    cwd: Optional[str] = None,
    env: Optional[Mapping[str, str]] = None,
    on_event: Optional[EventCallback] = None,
    on_stderr: Optional[StderrCallback] = None,
    timeout: Optional[float] = None,
    cancel: Optional[CancelToken] = None,
    grace_period: float = 10.0,
) -> Outcome:
    """Run dam (``argv`` already has ``--output json --events jsonl``), stream its
    events to ``on_event`` and its stderr lines to ``on_stderr`` (both called on this
    thread), and return what it left. Cancelling or timing out sends SIGINT, then
    SIGKILL after ``grace_period`` seconds. An exception from a callback (or a
    KeyboardInterrupt) stops dam the same way and propagates. ``env`` (None: this
    process's) gets ``DAM_INTERRUPT_GRACE``, dam's wait for the operations in flight
    after SIGINT, and ``DAM_INTERRUPT_CLEANUP_GRACE``, how long after SIGINT ``dam
    test`` may go on destroying what its runs made, each set to ``grace_period`` less
    6 seconds (dam's forced stop takes at most 5) unless it sets it."""
    argv = list(argv)
    child_env = dict(os.environ if env is None else env)
    secs = str(max(0, math.floor(grace_period - INTERRUPT_GRACE_MARGIN)))
    child_env.setdefault("DAM_INTERRUPT_GRACE", secs)
    child_env.setdefault("DAM_INTERRUPT_CLEANUP_GRACE", secs)
    proc = subprocess.Popen(
        argv,
        cwd=cwd,
        env=child_env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    q: "queue.Queue[Tuple[str, Optional[bytes]]]" = queue.Queue()
    assert proc.stdout is not None and proc.stderr is not None
    readers = [
        threading.Thread(target=_pump, args=(proc.stdout, "out", q), daemon=True),
        threading.Thread(target=_pump, args=(proc.stderr, "err", q), daemon=True),
    ]
    for t in readers:
        t.start()

    tail = _Tail()
    result: Optional[Dict[str, Any]] = None
    unknown: Optional[str] = None
    stray: List[str] = []
    stopped: Optional[str] = None
    deadline = time.monotonic() + timeout if timeout is not None else None
    kill_at: Optional[float] = None
    exited_at: Optional[float] = None
    open_streams = 2

    def handle(kind: str, raw: bytes) -> None:
        nonlocal result, unknown
        if kind == "err":
            tail.add(raw)
            if on_stderr is not None:
                on_stderr(raw.decode("utf-8", errors="replace").rstrip("\r\n"))
            return
        line = raw.decode("utf-8", errors="replace").strip()
        if not line:
            return
        try:
            obj = json.loads(line)
        except ValueError:
            stray.append(line)
            return
        if not isinstance(obj, dict):
            stray.append(line)
            return
        schema = obj.get("schema")
        if schema == EVENT_SCHEMA:
            if on_event is not None and unknown is None:
                on_event(parse_event(obj))
        elif schema == RESULT_SCHEMA:
            result = obj
        elif isinstance(schema, str) and (
            schema.startswith("dam.result/") or schema.startswith("dam.event/")
        ):
            # A newer dam: stop interpreting, let it finish, report at the end.
            if unknown is None:
                unknown = schema
        else:
            stray.append(line)

    try:
        while open_streams:
            now = time.monotonic()
            if stopped is None:
                if cancel is not None and cancel.is_set():
                    stopped = "cancel"
                elif deadline is not None and now >= deadline:
                    stopped = "timeout"
                if stopped is not None:
                    _interrupt(proc)
                    kill_at = now + max(grace_period, 0.0)
            if kill_at is not None and now >= kill_at:
                _kill(proc)
                kill_at = None
            try:
                kind, raw = q.get(timeout=_POLL)
            except queue.Empty:
                if proc.poll() is not None:
                    if exited_at is None:
                        exited_at = now
                    elif now - exited_at > _DRAIN_AFTER_EXIT:
                        break
                continue
            if raw is None:
                open_streams -= 1
                continue
            handle(kind, raw)
        # Lines still queued (when we stopped draining early).
        while True:
            try:
                kind, raw = q.get_nowait()
            except queue.Empty:
                break
            if raw is not None:
                handle(kind, raw)
        if kill_at is not None:
            remaining = max(kill_at - time.monotonic(), 0.0)
            try:
                proc.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                _kill(proc)
        exit_code = proc.wait()
    except BaseException:
        _interrupt(proc)
        try:
            proc.wait(timeout=max(grace_period, 0.0))
        except BaseException:
            pass
        _kill(proc)
        proc.wait()
        raise
    finally:
        # A reader still blocked (something dam started holds the pipe) keeps its
        # stream: closing it under the reader would wait for the reader's lock.
        for stream, reader in zip((proc.stdout, proc.stderr), readers):
            reader.join(timeout=0.2)
            if not reader.is_alive():
                try:
                    stream.close()
                except Exception:
                    pass

    return Outcome(
        argv=argv,
        pid=proc.pid,
        exit_code=exit_code,
        result=result,
        stderr=tail.text(),
        stopped=stopped,
        unknown_schema=unknown,
        stray_stdout=stray,
    )
