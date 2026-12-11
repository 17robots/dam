"""Errors raised by the SDK."""

from __future__ import annotations

from typing import List, Optional, Sequence

from .results import Diagnostic, Result


class DamError(Exception):
    """A dam command failed, or produced no result.

    ``result`` is the parsed ``dam.result/v1`` (None when dam crashed, was killed, or
    printed no result), ``diagnostics`` its diagnostics, ``stderr`` the last 64 KiB
    dam wrote to stderr, ``argv`` the command line and ``exit_code`` the process exit
    code (negative: killed by that signal; None: unknown).
    """

    def __init__(
        self,
        message: str,
        *,
        command: str = "",
        argv: Optional[Sequence[str]] = None,
        exit_code: Optional[int] = None,
        result: Optional[Result] = None,
        stderr: str = "",
        pid: Optional[int] = None,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.command = command
        self.argv: List[str] = list(argv or [])
        self.exit_code = exit_code
        self.result = result
        self.diagnostics: List[Diagnostic] = list(result.diagnostics) if result else []
        self.stderr = stderr
        self.pid = pid

    def __str__(self) -> str:
        msg = self.message
        if self.result is None and self.stderr.strip():
            tail = self.stderr.strip().splitlines()[-5:]
            msg += "\nstderr:\n  " + "\n  ".join(tail)
        return msg


class PolicyDeniedError(DamError):
    """A policy rule denied (exit code 3) a plan, apply or destroy run with
    ``policy=``. The report is ``result.policy``."""


class DamCancelledError(DamError):
    """The call was cancelled: dam got SIGINT. dam lets the operations in flight
    finish, records them, releases the state lock and prints its result (exit code
    130, ``result.interrupted`` set); if it still runs after the grace period it
    gets SIGKILL, and ``result`` is None."""


class DamTimeoutError(DamCancelledError):
    """The call's timeout ran out: dam was cancelled as by
    :class:`DamCancelledError`."""


class DamVersionError(DamError):
    """dam answered with a schema this SDK does not speak (say ``dam.result/v2``):
    the dam is newer than the SDK."""
