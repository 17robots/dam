"""Typed views of ``dam.result/v1`` objects.

Every result keeps the object dam printed in ``raw``, so fields this SDK does not
model (dam may add fields within v1) stay reachable: ``result.raw["new_field"]``
or ``result.get("new_field")``.
"""

from __future__ import annotations

import dataclasses
from dataclasses import dataclass, field
from typing import Any, Callable, ClassVar, Dict, List, Mapping, Optional, Type, TypeVar

RESULT_SCHEMA = "dam.result/v1"

T = TypeVar("T", bound="Result")


def _str(v: Any) -> str:
    return v if isinstance(v, str) else ("" if v is None else str(v))


def _int(v: Any) -> int:
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, int):
        return v
    if isinstance(v, float):
        return int(v)
    return 0


def _list(v: Any) -> List[Any]:
    return list(v) if isinstance(v, list) else []


def _dict(v: Any) -> Dict[str, Any]:
    return dict(v) if isinstance(v, dict) else {}


@dataclass
class Diagnostic:
    """A message dam wrote to stderr: ``severity`` is error, warning or info."""

    severity: str
    message: str
    address: Optional[str] = None

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "Diagnostic":
        addr = d.get("address")
        return cls(
            severity=_str(d.get("severity")),
            message=_str(d.get("message")),
            address=addr if isinstance(addr, str) else None,
        )


@dataclass
class PlannedResource:
    """One resource of a plan: ``action`` is create, update, replace, move, repair,
    destroy or none (v1 may add more)."""

    address: str
    kind: str
    action: str
    summary: str = ""
    unknown_values: bool = False
    sensitive: bool = False
    diffs: List[str] = field(default_factory=list)
    raw: Dict[str, Any] = field(default_factory=dict, repr=False)

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "PlannedResource":
        return cls(
            address=_str(d.get("address")),
            kind=_str(d.get("kind")),
            action=_str(d.get("action")),
            summary=_str(d.get("summary")),
            unknown_values=bool(d.get("unknown_values")),
            sensitive=bool(d.get("sensitive")),
            diffs=[_str(x) for x in _list(d.get("diffs"))],
            raw=dict(d),
        )


@dataclass
class StateResource:
    """One resource in the state (``dam state list``)."""

    address: str
    kind: str
    status: str = ""
    provider_id: str = ""
    props_hash: str = ""
    stack: str = ""
    raw: Dict[str, Any] = field(default_factory=dict, repr=False)

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "StateResource":
        return cls(
            address=_str(d.get("address")),
            kind=_str(d.get("kind")),
            status=_str(d.get("status")),
            provider_id=_str(d.get("provider_id")),
            props_hash=_str(d.get("props_hash")),
            stack=_str(d.get("stack")),
            raw=dict(d),
        )


@dataclass
class OutputItem:
    """One output of ``dam output``; a sensitive value reads ``"<sensitive>"``."""

    stack: str
    name: str
    value: Any = None
    sensitive: bool = False

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "OutputItem":
        return cls(
            stack=_str(d.get("stack")),
            name=_str(d.get("name")),
            value=d.get("value"),
            sensitive=bool(d.get("sensitive")),
        )


@dataclass
class TestRun:
    """One run (a plan or an apply) of a test file."""

    __test__ = False  # not a unittest/pytest test case

    name: str
    command: str = ""
    ok: bool = False
    failures: List[str] = field(default_factory=list)

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "TestRun":
        return cls(
            name=_str(d.get("name")),
            command=_str(d.get("command")),
            ok=bool(d.get("ok")),
            failures=[_str(x) for x in _list(d.get("failures"))],
        )


@dataclass
class TestFile:
    """One ``*.test.dcf`` file of ``dam test``."""

    __test__ = False

    path: str
    stack: str = ""
    ok: bool = False
    error: str = ""
    runs: List[TestRun] = field(default_factory=list)
    kept_dir: Optional[str] = None
    retry: Optional[str] = None
    leaked: List[str] = field(default_factory=list)
    raw: Dict[str, Any] = field(default_factory=dict, repr=False)

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "TestFile":
        kept = d.get("kept_dir")
        retry = d.get("retry")
        return cls(
            path=_str(d.get("path")),
            stack=_str(d.get("stack")),
            ok=bool(d.get("ok")),
            error=_str(d.get("error")),
            runs=[TestRun.from_dict(r) for r in _list(d.get("runs")) if isinstance(r, dict)],
            kept_dir=kept if isinstance(kept, str) else None,
            retry=retry if isinstance(retry, str) else None,
            leaked=[_str(x) for x in _list(d.get("leaked"))],
            raw=dict(d),
        )


@dataclass
class ApiVersions:
    """The schema versions a dam speaks (``dam version``)."""

    result: List[str] = field(default_factory=list)
    event: List[str] = field(default_factory=list)


def _objs(conv: Callable[[Mapping[str, Any]], Any]) -> Callable[[Any], List[Any]]:
    return lambda v: [conv(x) for x in _list(v) if isinstance(x, dict)]


def _api(v: Any) -> ApiVersions:
    d = _dict(v)
    return ApiVersions(
        result=[_str(x) for x in _list(d.get("result"))],
        event=[_str(x) for x in _list(d.get("event"))],
    )


def _opt_dict(v: Any) -> Optional[Dict[str, Any]]:
    return dict(v) if isinstance(v, dict) else None


@dataclass
class Interrupted:
    """Set when SIGINT or SIGTERM stopped the command (exit code 130 or 143).
    ``forced``: a second signal, or the end of dam's grace, stopped it before the
    operations in flight finished."""

    signal: str
    forced: bool = False

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "Interrupted":
        return cls(signal=_str(d.get("signal")), forced=bool(d.get("forced")))


def _interrupted(v: Any) -> Optional[Interrupted]:
    return Interrupted.from_dict(v) if isinstance(v, dict) else None


@dataclass
class Result:
    """The envelope every ``dam.result/v1`` carries, plus the raw object."""

    schema: str = RESULT_SCHEMA
    command: str = ""
    ok: bool = False
    exit_code: int = 0
    dam_version: str = ""
    duration_ms: int = 0
    diagnostics: List[Diagnostic] = field(default_factory=list)
    policy: Optional[Dict[str, Any]] = None
    """The policy report, when the command ran with ``--policy``."""
    interrupted: Optional[Interrupted] = None
    """Set when a signal stopped the command."""
    raw: Dict[str, Any] = field(default_factory=dict, repr=False)

    # field name -> converter from the JSON value; fields not listed are converted
    # by their annotation (str, int, bool, list, dict).
    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "diagnostics": _objs(Diagnostic.from_dict),
        "policy": _opt_dict,
        "interrupted": _interrupted,
    }

    @classmethod
    def from_dict(cls: Type[T], d: Mapping[str, Any]) -> T:
        convs: Dict[str, Callable[[Any], Any]] = {}
        for klass in reversed(cls.__mro__):
            convs.update(klass.__dict__.get("_converters", {}))
        kwargs: Dict[str, Any] = {}
        for f in dataclasses.fields(cls):
            if f.name == "raw" or f.name not in d:
                continue
            v = d[f.name]
            conv = convs.get(f.name)
            if conv is None:
                conv = _BY_TYPE.get(str(f.type), lambda x: x)
            kwargs[f.name] = conv(v)
        kwargs["raw"] = dict(d)
        return cls(**kwargs)

    def get(self, key: str, default: Any = None) -> Any:
        """A field of the raw result (for fields this SDK does not model)."""
        return self.raw.get(key, default)

    @property
    def errors(self) -> List[Diagnostic]:
        """The diagnostics of severity ``error``."""
        return [d for d in self.diagnostics if d.severity == "error"]


_BY_TYPE: Dict[str, Callable[[Any], Any]] = {
    "str": _str,
    "int": _int,
    "bool": bool,
    "List[Any]": _list,
    "List[str]": lambda v: [_str(x) for x in _list(v)],
    "Dict[str, Any]": _dict,
}


@dataclass
class VersionResult(Result):
    version: str = ""
    api: ApiVersions = field(default_factory=ApiVersions)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {"api": _api}


@dataclass
class PlanResult(Result):
    stack: str = ""
    create: int = 0
    update: int = 0
    move: int = 0
    drift: int = 0
    destroy: int = 0
    unchanged: int = 0
    has_changes: bool = False
    refreshed: bool = False
    destroy_plan: bool = False
    plan_file: str = ""
    resources: List[PlannedResource] = field(default_factory=list)
    warnings: List[Any] = field(default_factory=list)
    snapshot: bool = False
    snapshot_serial: int = 0
    snapshot_digest: str = ""

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "resources": _objs(PlannedResource.from_dict),
    }


@dataclass
class ApplyResult(Result):
    stack: str = ""
    run_id: int = 0
    created: int = 0
    updated: int = 0
    destroyed: int = 0
    plan_file: str = ""
    resources: List[PlannedResource] = field(default_factory=list)
    outputs: Dict[str, Any] = field(default_factory=dict)
    warnings: List[Any] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "resources": _objs(PlannedResource.from_dict),
    }


@dataclass
class DestroyResult(Result):
    stack: str = ""
    run_id: int = 0
    destroyed: int = 0


@dataclass
class RefreshResult(Result):
    stack: str = ""
    checked: int = 0
    drifted: int = 0
    missing: int = 0


@dataclass
class DriftResult(Result):
    stack: str = ""
    drifted: bool = False
    drift_count: int = 0
    create: int = 0
    update: int = 0
    destroy: int = 0
    unchanged: int = 0
    resources: List[PlannedResource] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "resources": _objs(PlannedResource.from_dict),
    }


@dataclass
class OutputResult(Result):
    outputs: Dict[str, Any] = field(default_factory=dict)
    items: List[OutputItem] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "items": _objs(OutputItem.from_dict),
    }


@dataclass
class StateListResult(Result):
    resources: List[StateResource] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "resources": _objs(StateResource.from_dict),
    }


@dataclass
class PolicyCheckResult(Result):
    """The policy report. ``ok`` is False (exit code 3) when a rule denied."""

    stack: str = ""
    checked_resources: int = 0
    checked_rules: int = 0
    denies: int = 0
    warns: int = 0
    plan_checked: bool = False
    checked_changes: int = 0
    change_rules_skipped: int = 0
    violations: List[Dict[str, Any]] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "violations": lambda v: [dict(x) for x in _list(v) if isinstance(x, dict)],
    }


@dataclass
class CostResult(Result):
    """The cost report. ``ok`` is False (exit code 1) when a gate failed."""

    currency: str = ""
    limit_source: str = ""
    phase: str = ""
    stacks: List[Any] = field(default_factory=list)
    total: Dict[str, Any] = field(default_factory=dict)
    clouds: List[Dict[str, Any]] = field(default_factory=list)
    resources: List[Dict[str, Any]] = field(default_factory=list)
    problems: List[str] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "clouds": lambda v: [dict(x) for x in _list(v) if isinstance(x, dict)],
        "resources": lambda v: [dict(x) for x in _list(v) if isinstance(x, dict)],
    }


@dataclass
class TestResult(Result):
    """The test report. ``ok`` is False when a test failed."""

    __test__ = False

    passed: int = 0
    failed: int = 0
    files: List[TestFile] = field(default_factory=list)

    _converters: ClassVar[Dict[str, Callable[[Any], Any]]] = {
        "files": _objs(TestFile.from_dict),
    }
