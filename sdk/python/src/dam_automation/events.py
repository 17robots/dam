"""Typed views of ``dam.event/v1`` objects.

:func:`parse_event` gives the subclass for the event types this SDK knows and a
plain :class:`Event` for any other (dam may add event types within v1). Every event
keeps the object dam wrote in ``raw``.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Dict, List, Mapping, Optional, Type

EVENT_SCHEMA = "dam.event/v1"


def _s(v: Any) -> str:
    return v if isinstance(v, str) else ""


def _i(v: Any) -> int:
    return v if isinstance(v, int) and not isinstance(v, bool) else 0


def _os(v: Any) -> Optional[str]:
    return v if isinstance(v, str) else None


@dataclass
class Event:
    """The fields every event has, plus the raw object."""

    schema: str
    seq: int
    time: str
    elapsed_ms: int
    type: str
    raw: Dict[str, Any] = field(default_factory=dict, repr=False)

    def get(self, key: str, default: Any = None) -> Any:
        """A field of the raw event."""
        return self.raw.get(key, default)

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {}

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "Event":
        return cls(
            schema=_s(d.get("schema")),
            seq=_i(d.get("seq")),
            time=_s(d.get("time")),
            elapsed_ms=_i(d.get("elapsed_ms")),
            type=_s(d.get("type")),
            raw=dict(d),
            **cls._fields(d),
        )


@dataclass
class RunStart(Event):
    command: str = ""
    dam_version: str = ""

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {"command": _s(d.get("command")), "dam_version": _s(d.get("dam_version"))}


@dataclass
class RunEnd(Event):
    command: str = ""
    ok: bool = False
    exit_code: int = 0
    duration_ms: int = 0

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {
            "command": _s(d.get("command")),
            "ok": bool(d.get("ok")),
            "exit_code": _i(d.get("exit_code")),
            "duration_ms": _i(d.get("duration_ms")),
        }


@dataclass
class ResourcePlanned(Event):
    stack: str = ""
    address: str = ""
    kind: str = ""
    action: str = ""
    summary: str = ""
    unknown_values: bool = False
    sensitive: bool = False
    diffs: List[str] = field(default_factory=list)

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        diffs = d.get("diffs")
        return {
            "stack": _s(d.get("stack")),
            "address": _s(d.get("address")),
            "kind": _s(d.get("kind")),
            "action": _s(d.get("action")),
            "summary": _s(d.get("summary")),
            "unknown_values": bool(d.get("unknown_values")),
            "sensitive": bool(d.get("sensitive")),
            "diffs": [_s(x) for x in diffs] if isinstance(diffs, list) else [],
        }


@dataclass
class ResourceOpStart(Event):
    stack: str = ""
    address: str = ""
    kind: str = ""
    op: str = ""

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {
            "stack": _s(d.get("stack")),
            "address": _s(d.get("address")),
            "kind": _s(d.get("kind")),
            "op": _s(d.get("op")),
        }


@dataclass
class ResourceOpProgress(ResourceOpStart):
    message: str = ""

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        f = ResourceOpStart._fields(d)
        f["message"] = _s(d.get("message"))
        return f


@dataclass
class ResourceOpEnd(ResourceOpStart):
    ok: bool = False
    duration_ms: int = 0
    provider_id: Optional[str] = None
    error: Optional[str] = None

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        f = ResourceOpStart._fields(d)
        f.update(
            ok=bool(d.get("ok")),
            duration_ms=_i(d.get("duration_ms")),
            provider_id=_os(d.get("provider_id")),
            error=_os(d.get("error")),
        )
        return f


@dataclass
class DiagnosticEvent(Event):
    severity: str = ""
    message: str = ""
    address: Optional[str] = None

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {
            "severity": _s(d.get("severity")),
            "message": _s(d.get("message")),
            "address": _os(d.get("address")),
        }


@dataclass
class CheckWarning(Event):
    stack: str = ""
    message: str = ""

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        return {"stack": _s(d.get("stack")), "message": _s(d.get("message"))}


@dataclass
class Summary(Event):
    """Counts after a phase. ``phase`` is plan, drift, apply, applied, refresh,
    destroy or interrupted; ``counts`` holds the phase's numbers (``create``, ``has_changes``, ...
    or ``run_id``, ``created``, ... or ``checked``, ``drifted``, ...)."""

    stack: str = ""
    phase: str = ""
    counts: Dict[str, Any] = field(default_factory=dict)

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        skip = {"schema", "seq", "time", "elapsed_ms", "type", "stack", "phase"}
        return {
            "stack": _s(d.get("stack")),
            "phase": _s(d.get("phase")),
            "counts": {k: v for k, v in d.items() if k not in skip},
        }


@dataclass
class PolicyResultEvent(Event):
    report: Dict[str, Any] = field(default_factory=dict)

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        r = d.get("report")
        return {"report": dict(r) if isinstance(r, dict) else {}}


@dataclass
class CostResultEvent(PolicyResultEvent):
    pass


@dataclass
class OutputsEvent(Event):
    stack: str = ""
    outputs: Dict[str, Any] = field(default_factory=dict)

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        o = d.get("outputs")
        return {"stack": _s(d.get("stack")), "outputs": dict(o) if isinstance(o, dict) else {}}


@dataclass
class TestResultEvent(Event):
    __test__ = False

    file: str = ""
    ok: bool = False
    run: Optional[str] = None
    command: Optional[str] = None
    failures: List[str] = field(default_factory=list)
    error: Optional[str] = None

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        fs = d.get("failures")
        return {
            "file": _s(d.get("file")),
            "ok": bool(d.get("ok")),
            "run": _os(d.get("run")),
            "command": _os(d.get("command")),
            "failures": [_s(x) for x in fs] if isinstance(fs, list) else [],
            "error": _os(d.get("error")),
        }


@dataclass
class RunInterrupted(Event):
    """SIGINT or SIGTERM reached dam. ``stage`` is stopping (the operations in flight
    get ``grace_ms`` to finish) or forced (dam stops at once)."""

    signal: str = ""
    stage: str = ""
    grace_ms: Optional[int] = None

    @classmethod
    def _fields(cls, d: Mapping[str, Any]) -> Dict[str, Any]:
        g = d.get("grace_ms")
        return {
            "signal": _s(d.get("signal")),
            "stage": _s(d.get("stage")),
            "grace_ms": g if isinstance(g, int) and not isinstance(g, bool) else None,
        }


EVENT_TYPES: Dict[str, Type[Event]] = {
    "run_start": RunStart,
    "run_end": RunEnd,
    "resource_planned": ResourcePlanned,
    "resource_op_start": ResourceOpStart,
    "resource_op_progress": ResourceOpProgress,
    "resource_op_end": ResourceOpEnd,
    "diagnostic": DiagnosticEvent,
    "check_warning": CheckWarning,
    "summary": Summary,
    "policy_result": PolicyResultEvent,
    "cost_result": CostResultEvent,
    "outputs": OutputsEvent,
    "test_result": TestResultEvent,
    "run_interrupted": RunInterrupted,
}


def parse_event(d: Mapping[str, Any]) -> Event:
    """The typed event for a decoded ``dam.event/v1`` object (a plain
    :class:`Event` for a type this SDK does not know)."""
    cls = EVENT_TYPES.get(_s(d.get("type")), Event)
    return cls.from_dict(d)
