"""The :class:`Stack` client, :func:`version` and :func:`stream`."""

from __future__ import annotations

import json
import os
import queue
import threading
from typing import (
    Any,
    Callable,
    Dict,
    Generic,
    Iterator,
    List,
    Mapping,
    Optional,
    Sequence,
    Tuple,
    Type,
    TypeVar,
    Union,
)

from . import _process
from ._process import CancelToken, EventCallback, Outcome, StderrCallback
from .errors import (
    DamCancelledError,
    DamError,
    DamTimeoutError,
    DamVersionError,
    PolicyDeniedError,
)
from .events import EVENT_SCHEMA, Event
from .results import (
    RESULT_SCHEMA,
    ApplyResult,
    CostResult,
    DestroyResult,
    DriftResult,
    OutputResult,
    PlanResult,
    PolicyCheckResult,
    RefreshResult,
    Result,
    StateListResult,
    TestResult,
    VersionResult,
)

R = TypeVar("R", bound=Result)
T = TypeVar("T")

DEFAULT_GRACE_PERIOD = 10.0

Paths = Union[str, "os.PathLike[str]", Sequence[Union[str, "os.PathLike[str]"]], None]
Ceiling = Union[int, float, str, Sequence[Union[int, float, str]], Mapping[str, Union[int, float]], None]


def _reject_flag(name: str, val: str) -> str:
    if val.startswith("-"):
        raise ValueError("invalid %s %r: must not start with '-'" % (name, val))
    return val


def _paths(v: Paths, *, name: str = "path") -> List[str]:
    if v is None:
        return []
    if isinstance(v, (str, os.PathLike)):
        return [_reject_flag(name, os.fspath(v))]
    return [_reject_flag(name, os.fspath(x)) for x in v]


def _repeat(flag: str, values: Paths, *, name: str = "value") -> List[str]:
    out: List[str] = []
    for v in _paths(values, name=name):
        out += [flag, v]
    return out


def _finish(cls: Type[R], command: str, out: Outcome, reports: Sequence[str] = ()) -> R:
    """The typed result of a run, or the DamError it amounts to. ``reports``: fields
    whose presence makes a failed result a report to return (policy check, cost,
    test) rather than an error."""
    if out.unknown_schema is not None:
        raise DamVersionError(
            "dam answered with %s, which this SDK does not speak (it speaks %s and %s): "
            "the dam is newer than the SDK" % (out.unknown_schema, RESULT_SCHEMA, EVENT_SCHEMA),
            command=command,
            argv=out.argv,
            exit_code=out.exit_code,
            stderr=out.stderr,
            pid=out.pid,
        )
    result = cls.from_dict(out.result) if out.result is not None else None
    common: Dict[str, Any] = dict(
        command=command, argv=out.argv, exit_code=out.exit_code, result=result,
        stderr=out.stderr, pid=out.pid,
    )
    # Cancelled: dam either printed its interrupted result (exit 130) or was killed.
    if out.stopped is not None and (result is None or not result.ok):
        if out.stopped == "timeout":
            raise DamTimeoutError("dam %s timed out" % command, **common)
        raise DamCancelledError("dam %s was cancelled" % command, **common)
    if result is None:
        raise DamError(
            "dam %s printed no result (exit code %s)" % (command, out.exit_code), **common
        )
    if result.ok:
        return result
    if reports and any(k in result.raw for k in reports):
        return result
    first = next((d.message for d in result.diagnostics if d.severity == "error"), "")
    msg = "dam %s failed (exit code %d)" % (command, result.exit_code)
    if first:
        msg += ": " + first
    if result.exit_code == 3:
        raise PolicyDeniedError(msg, **common)
    raise DamError(msg, **common)


def _call(
    cls: Type[R],
    command: str,
    args: List[str],
    *,
    dam_bin: Optional[str],
    cwd: Optional[str],
    env: Optional[Mapping[str, str]],
    on_event: Optional[EventCallback],
    on_stderr: Optional[StderrCallback],
    timeout: Optional[float],
    cancel: Optional[CancelToken],
    grace_period: float,
    extra_args: Optional[Sequence[str]],
    reports: Sequence[str] = (),
    stdin_data: Optional[bytes] = None,
) -> R:
    argv = [_process.find_dam(dam_bin)] + args + list(extra_args or [])
    argv += ["--output", "json", "--events", "jsonl"]
    out = _process.run(
        argv,
        cwd=cwd,
        env=env,
        on_event=on_event,
        on_stderr=on_stderr,
        timeout=timeout,
        cancel=cancel,
        grace_period=grace_period,
        stdin_data=stdin_data,
        command=command,
    )
    return _finish(cls, command, out, reports)


def version(
    *,
    dam_bin: Optional[str] = None,
    on_event: Optional[EventCallback] = None,
    on_stderr: Optional[StderrCallback] = None,
    timeout: Optional[float] = None,
    cancel: Optional[CancelToken] = None,
    grace_period: float = DEFAULT_GRACE_PERIOD,
) -> VersionResult:
    """``dam version``: its version and the API schema versions it speaks
    (``result.api.result``, ``result.api.event``)."""
    return _call(
        VersionResult, "version", ["version"], dam_bin=dam_bin, cwd=None, env=None,
        on_event=on_event, on_stderr=on_stderr, timeout=timeout, cancel=cancel,
        grace_period=grace_period, extra_args=None,
    )


class Stack:
    """One stack: its file, working directory, workspace, inputs and environment.

    ``file`` is the stack file. ``dir`` is where dam runs (it keeps ``.dam/`` there);
    without it, the stack file's directory. With ``dir``, a relative ``file`` is
    relative to ``dir``. ``vars`` (JSON-able values) go to dam as ``--vars-json``;
    ``env`` is added to this process's environment; ``workspace`` sets
    ``DAM_WORKSPACE``; ``state`` is passed as ``--state``; ``dam_bin`` is the dam
    binary (else ``$DAM_BIN``, else ``dam`` on PATH); ``grace_period`` is how long a
    cancelled dam gets between SIGINT and SIGKILL (``DAM_INTERRUPT_GRACE`` and
    ``DAM_INTERRUPT_CLEANUP_GRACE`` are each set to it less 6 seconds unless the
    environment sets them, so a cancelled ``dam test`` stops its cleanup before
    SIGKILL; what the cleanup had not destroyed by then is left behind, so give a
    test a grace period long enough for its teardown).

    Every method takes, keyword-only: ``on_event`` (called with each
    :class:`~dam_automation.events.Event` while dam runs), ``on_stderr`` (each line
    dam writes to stderr), ``timeout`` (seconds), ``cancel`` (a
    :class:`threading.Event` or anything with ``is_set()``), ``grace_period`` and
    ``extra_args`` (more dam arguments).
    """

    def __init__(
        self,
        file: Optional[Union[str, "os.PathLike[str]"]] = None,
        *,
        dir: Optional[Union[str, "os.PathLike[str]"]] = None,
        workspace: Optional[str] = None,
        vars: Optional[Mapping[str, Any]] = None,
        env: Optional[Mapping[str, str]] = None,
        dam_bin: Optional[str] = None,
        state: Optional[Union[str, "os.PathLike[str]"]] = None,
        grace_period: float = DEFAULT_GRACE_PERIOD,
    ) -> None:
        f = os.fspath(file) if file is not None else None
        if dir is not None:
            self.dir = os.path.abspath(os.fspath(dir))
            self.file = f
        elif f is not None:
            self.dir = os.path.dirname(os.path.abspath(f))
            self.file = os.path.basename(f)
        else:
            self.dir = os.getcwd()
            self.file = None
        self.workspace = workspace
        self.vars: Dict[str, Any] = dict(vars or {})
        self.env: Dict[str, str] = dict(env or {})
        self.dam_bin = dam_bin
        self.state = os.fspath(state) if state is not None else None
        self.grace_period = grace_period

    def __repr__(self) -> str:
        return "Stack(file=%r, dir=%r, workspace=%r)" % (self.file, self.dir, self.workspace)

    # -- plumbing ---------------------------------------------------------------

    def _stack(self) -> str:
        if not self.file:
            raise ValueError("this command needs a stack file: Stack(file=...)")
        return _reject_flag("file", self.file)

    def _env(self) -> Dict[str, str]:
        env = dict(os.environ)
        env.update(self.env)
        if self.workspace:
            env["DAM_WORKSPACE"] = self.workspace
        return env

    def _state(self) -> List[str]:
        return ["--state", _reject_flag("state", self.state)] if self.state else []

    def _vars(self, extra: Optional[Mapping[str, Any]]) -> Tuple[List[str], Optional[bytes]]:
        merged = dict(self.vars)
        merged.update(extra or {})
        if not merged:
            return [], None
        return ["--vars-json", "-"], json.dumps(merged, allow_nan=False).encode("utf-8")

    def _run(
        self,
        cls: Type[R],
        command: str,
        args: List[str],
        on_event: Optional[EventCallback],
        on_stderr: Optional[StderrCallback],
        timeout: Optional[float],
        cancel: Optional[CancelToken],
        grace_period: Optional[float],
        extra_args: Optional[Sequence[str]],
        reports: Sequence[str] = (),
        stdin_data: Optional[bytes] = None,
    ) -> R:
        return _call(
            cls, command, args, dam_bin=self.dam_bin, cwd=self.dir, env=self._env(),
            on_event=on_event, on_stderr=on_stderr, timeout=timeout, cancel=cancel,
            grace_period=self.grace_period if grace_period is None else grace_period,
            extra_args=extra_args, reports=reports, stdin_data=stdin_data,
        )

    # -- commands ---------------------------------------------------------------

    def plan(
        self,
        *,
        out: Optional[Union[str, "os.PathLike[str]"]] = None,
        targets: Paths = None,
        replace: Paths = None,
        refresh: bool = True,
        policy: Paths = None,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> PlanResult:
        """``dam plan --detailed-exitcode``. Changes are not a failure: ``ok`` is True
        and ``has_changes`` tells. ``out`` saves the plan, for
        ``apply(plan_file=...)``."""
        args = ["plan", self._stack(), "--detailed-exitcode"]
        if out is not None:
            args += ["--out", _reject_flag("out", os.fspath(out))]
        args += _repeat("--target", targets, name="targets")
        args += _repeat("--replace", replace, name="replace")
        if not refresh:
            args.append("--refresh=false")
        var_args, stdin_data = self._vars(vars)
        args += _repeat("--policy", policy, name="policy") + self._state() + var_args
        return self._run(PlanResult, "plan", args, on_event, on_stderr, timeout, cancel,
                         grace_period, extra_args, stdin_data=stdin_data)

    def apply(
        self,
        *,
        plan_file: Optional[Union[str, "os.PathLike[str]"]] = None,
        targets: Paths = None,
        replace: Paths = None,
        policy: Paths = None,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> ApplyResult:
        """``dam apply STACK``, or ``dam apply PLAN_FILE`` for a saved plan (which
        records its inputs, targets and replacements: the Stack's ``vars`` are not
        passed then, and ``vars``, ``targets`` or ``replace`` are refused)."""
        stdin_data: Optional[bytes] = None
        if plan_file is not None:
            if vars or targets or replace:
                raise ValueError(
                    "a saved plan records its inputs, targets and replacements; "
                    "plan again to change them"
                )
            args = ["apply", _reject_flag("plan_file", os.fspath(plan_file))]
        else:
            args = ["apply", self._stack()]
            args += _repeat("--target", targets, name="targets")
            args += _repeat("--replace", replace, name="replace")
            var_args, stdin_data = self._vars(vars)
            args += var_args
        args += _repeat("--policy", policy, name="policy") + self._state()
        return self._run(ApplyResult, "apply", args, on_event, on_stderr, timeout, cancel,
                         grace_period, extra_args, stdin_data=stdin_data)

    def destroy(
        self,
        *,
        targets: Paths = None,
        policy: Paths = None,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> DestroyResult:
        """``dam destroy``: everything in the state, or ``targets``."""
        args = ["destroy", self._stack()] + _repeat("--target", targets, name="targets")
        var_args, stdin_data = self._vars(vars)
        args += _repeat("--policy", policy, name="policy") + self._state() + var_args
        return self._run(DestroyResult, "destroy", args, on_event, on_stderr, timeout,
                         cancel, grace_period, extra_args, stdin_data=stdin_data)

    def refresh(
        self,
        *,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> RefreshResult:
        """``dam refresh``: read the real resources back into the state."""
        var_args, stdin_data = self._vars(vars)
        args = ["refresh", self._stack()] + self._state() + var_args
        return self._run(RefreshResult, "refresh", args, on_event, on_stderr, timeout,
                         cancel, grace_period, extra_args, stdin_data=stdin_data)

    def output(
        self,
        *,
        stack_name: Optional[str] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> OutputResult:
        """``dam output``: the whole result (``outputs`` and ``items``)."""
        args = ["output"]
        if stack_name:
            args += ["--stack", _reject_flag("stack_name", stack_name)]
        args += self._state()
        return self._run(OutputResult, "output", args, on_event, on_stderr, timeout,
                         cancel, grace_period, extra_args)

    def outputs(
        self,
        *,
        stack_name: Optional[str] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> Dict[str, Any]:
        """``dam output``: name -> value (a sensitive value is ``"<sensitive>"``)."""
        return self.output(
            stack_name=stack_name, on_event=on_event, on_stderr=on_stderr,
            timeout=timeout, cancel=cancel, grace_period=grace_period,
            extra_args=extra_args,
        ).outputs

    def state_list(
        self,
        *,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> StateListResult:
        """``dam state list``: the resources in the state (of this workspace)."""
        args = ["state", "list"] + self._state()
        return self._run(StateListResult, "state list", args, on_event, on_stderr,
                         timeout, cancel, grace_period, extra_args)

    def drift(
        self,
        *,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> DriftResult:
        """``dam drift``. Drift is not a failure: ``ok`` is True and ``drifted``
        tells."""
        var_args, stdin_data = self._vars(vars)
        args = ["drift", self._stack()] + self._state() + var_args
        return self._run(DriftResult, "drift", args, on_event, on_stderr, timeout, cancel,
                         grace_period, extra_args, stdin_data=stdin_data)

    def policy_check(
        self,
        policy: Paths,
        *,
        plan_file: Optional[Union[str, "os.PathLike[str]"]] = None,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> PolicyCheckResult:
        """``dam policy check``. A denial is returned, not raised: ``ok`` False,
        ``exit_code`` 3, ``denies`` > 0."""
        policies = _paths(policy, name="policy")
        if not policies or any(not p for p in policies):
            raise ValueError("policy_check needs at least one policy file")
        args = ["policy", "check", self._stack()]
        for p in policies:
            args += ["--policy", p]
        if plan_file is not None:
            args += ["--plan", _reject_flag("plan_file", os.fspath(plan_file))]
        var_args, stdin_data = self._vars(vars)
        args += self._state() + var_args
        return self._run(PolicyCheckResult, "policy check", args, on_event, on_stderr,
                         timeout, cancel, grace_period, extra_args,
                         reports=("denies", "violations"), stdin_data=stdin_data)

    def cost(
        self,
        prices: Union[str, "os.PathLike[str]"],
        *,
        ceiling: Ceiling = None,
        approved: Optional[Union[str, "os.PathLike[str]"]] = None,
        phase: Optional[str] = None,
        max_ceiling: Optional[Union[int, float, str]] = None,
        plan_file: Optional[Union[str, "os.PathLike[str]"]] = None,
        vars: Optional[Mapping[str, Any]] = None,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> CostResult:
        """``dam cost``. ``ceiling`` is a number (all clouds), ``"cloud=N"``, a
        sequence of those, or a mapping cloud -> N. A failed gate is returned,
        not raised: ``ok`` False."""
        prices_path = os.fspath(prices)
        if not prices_path:
            raise ValueError("cost needs a prices file")
        args = ["cost", self._stack(), "--prices", _reject_flag("prices", prices_path)]
        if isinstance(ceiling, Mapping):
            for cloud, n in ceiling.items():
                _reject_flag("ceiling", str(cloud))
                _reject_flag("ceiling", str(n))
                args += ["--ceiling", "%s=%s" % (cloud, n)]
        elif isinstance(ceiling, (str, int, float)):
            args += ["--ceiling", _reject_flag("ceiling", str(ceiling))]
        elif ceiling is not None:
            for item in ceiling:
                args += ["--ceiling", _reject_flag("ceiling", str(item))]
        if approved is not None:
            args += ["--approved", _reject_flag("approved", os.fspath(approved))]
        if phase:
            args += ["--phase", _reject_flag("phase", phase)]
        if max_ceiling is not None:
            args += ["--max-ceiling", _reject_flag("max_ceiling", str(max_ceiling))]
        if plan_file is not None:
            args += ["--plan", _reject_flag("plan_file", os.fspath(plan_file))]
        var_args, stdin_data = self._vars(vars)
        args += self._state() + var_args
        return self._run(CostResult, "cost", args, on_event, on_stderr, timeout, cancel,
                         grace_period, extra_args, reports=("currency", "clouds"),
                         stdin_data=stdin_data)

    def test(
        self,
        paths: Paths = None,
        *,
        filter: Optional[str] = None,
        allow_real: bool = False,
        on_event: Optional[EventCallback] = None,
        on_stderr: Optional[StderrCallback] = None,
        timeout: Optional[float] = None,
        cancel: Optional[CancelToken] = None,
        grace_period: Optional[float] = None,
        extra_args: Optional[Sequence[str]] = None,
    ) -> TestResult:
        """``dam test [PATH...]`` in the stack's directory. Failed tests are returned,
        not raised: ``ok`` False, ``failed`` > 0."""
        args = ["test"] + _paths(paths, name="paths")
        if filter:
            args += ["--filter", _reject_flag("filter", filter)]
        if allow_real:
            args.append("--allow-real")
        return self._run(TestResult, "test", args, on_event, on_stderr, timeout, cancel,
                         grace_period, extra_args, reports=("passed", "failed"))


# -- the generator form ----------------------------------------------------------

_DONE = object()


class _Either:
    def __init__(self, *tokens: Optional[CancelToken]) -> None:
        self.tokens = [t for t in tokens if t is not None]

    def is_set(self) -> bool:
        return any(t.is_set() for t in self.tokens)


class EventStream(Generic[T]):
    """Iterates the events of one call while it runs (in a worker thread). When the
    events end, ``result`` holds the call's return value, or the iteration raises
    the call's error. Leaving early (``close()``, or the ``with`` block) cancels the
    call and waits for dam to stop."""

    def __init__(self, fn: Callable[..., T], args: Sequence[Any], kwargs: Dict[str, Any]) -> None:
        if "on_event" in kwargs:
            raise TypeError("stream() delivers the events: do not pass on_event")
        self._stop = threading.Event()
        kwargs["cancel"] = _Either(self._stop, kwargs.get("cancel"))
        self._q: "queue.Queue[Any]" = queue.Queue()
        self.result: Optional[T] = None
        self.error: Optional[BaseException] = None
        self._finished = False

        def work() -> None:
            try:
                self.result = fn(*args, on_event=self._q.put, **kwargs)
            except BaseException as e:  # handed to the iterating thread
                self.error = e
            finally:
                self._q.put(_DONE)

        self._thread = threading.Thread(target=work, name="dam-stream", daemon=True)
        self._thread.start()

    def __iter__(self) -> Iterator[Event]:
        return self

    def __next__(self) -> Event:
        if self._finished:
            raise StopIteration
        item = self._q.get()
        if item is _DONE:
            self._finished = True
            self._thread.join()
            if self.error is not None:
                raise self.error
            raise StopIteration
        return item  # type: ignore[no-any-return]

    def close(self) -> None:
        """Cancel the call if it still runs, and wait for it to end."""
        self._stop.set()
        self._thread.join()
        self._finished = True

    def __enter__(self) -> "EventStream[T]":
        return self

    def __exit__(self, *exc: Any) -> None:
        self.close()


def stream(fn: Callable[..., T], *args: Any, **kwargs: Any) -> EventStream[T]:
    """Run ``fn`` (a :class:`Stack` method or :func:`version`) in a worker thread and
    iterate its events::

        with stream(stack.apply, vars={"msg": "hi"}) as run:
            for ev in run:
                print(ev.seq, ev.type)
        print(run.result.outputs)
    """
    return EventStream(fn, args, dict(kwargs))
