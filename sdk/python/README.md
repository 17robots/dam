# dam-automation (Python)

A thin client for dam's [Automation API](../../docs/automation.md). It runs the
`dam` binary with `--output json --events jsonl`, streams its `dam.event/v1` events
to you while it runs, and returns the `dam.result/v1` result as a typed object.

Python 3.9+, standard library only, typed (`py.typed`). Not published to PyPI.

## Install

From a checkout of dam:

```bash
pip install /path/to/dam/sdk/python          # or: pip install -e /path/to/dam/sdk/python
```

or without installing, put `sdk/python/src` on `sys.path` / `PYTHONPATH`.

The SDK needs a `dam` binary: pass `dam_bin=`, or set `DAM_BIN`, or have `dam` on
`PATH`. A relative path is taken from your working directory.

## Quick start

```python
import dam_automation as dam

stack = dam.Stack("infra/web.dcf", vars={"env": "prod", "replicas": 3})

plan = stack.plan(on_event=lambda ev: print(ev.seq, ev.type))
if plan.has_changes:
    for r in plan.resources:
        print(r.action, r.address, r.diffs)
    result = stack.apply(timeout=600)
    print(result.created, result.outputs)
```

`examples/local_file.py` plans, applies, reads outputs and destroys a local file,
printing the events (`DAM_BIN=../../build/dam python3 examples/local_file.py`).

## API

### `Stack(file=None, *, dir=None, workspace=None, vars=None, env=None, dam_bin=None, state=None, grace_period=10.0)`

| Argument | Meaning |
| --- | --- |
| `file` | The stack file. Without `dir`, dam runs in its directory. With `dir`, a relative `file` is relative to `dir`. |
| `dir` | Where dam runs; dam keeps `.dam/state.db` there. |
| `workspace` | Sets `DAM_WORKSPACE` (dam keeps state per workspace). |
| `vars` | Inputs, JSON-able values (lists, ints, objects ...), passed as `--vars-json`. |
| `env` | Added to this process's environment for dam. |
| `state` | `--state PATH`, on every command that takes it. |
| `grace_period` | Seconds between SIGINT and SIGKILL on cancel or timeout (see [Cancelling](#cancelling-and-timeouts)). |

| Method | dam command | Returns |
| --- | --- | --- |
| `plan(*, out=None, targets=None, replace=None, refresh=True, policy=None, vars=None)` | `plan STACK --detailed-exitcode ...` | `PlanResult`: `create`, `update`, `move`, `drift`, `destroy`, `unchanged`, `has_changes`, `refreshed`, `plan_file`, `resources`, `warnings`. Changes are not a failure (`ok` True, exit code 2). |
| `apply(*, plan_file=None, targets=None, replace=None, policy=None, vars=None)` | `apply STACK` or `apply PLAN_FILE` | `ApplyResult`: `run_id`, `created`, `updated`, `destroyed`, `plan_file`, `resources`, `outputs`, `warnings`. A saved plan records its inputs: the Stack's `vars` are not passed, and `vars`/`targets`/`replace` raise `ValueError`. |
| `destroy(*, targets=None, policy=None, vars=None)` | `destroy STACK` | `DestroyResult`: `run_id`, `destroyed`. |
| `refresh(*, vars=None)` | `refresh STACK` | `RefreshResult`: `checked`, `drifted`, `missing`. |
| `outputs(*, stack_name=None)` | `output [--stack NAME]` | `dict` name -> value (sensitive: `"<sensitive>"`). |
| `output(*, stack_name=None)` | `output` | `OutputResult`: `outputs`, `items` (`stack`, `name`, `value`, `sensitive`). |
| `state_list()` | `state list` | `StateListResult`: `resources` (`address`, `kind`, `status`, `provider_id`, `props_hash`, `stack`). |
| `drift(*, vars=None)` | `drift STACK` | `DriftResult`: `drifted`, `drift_count`, `create`, `update`, `destroy`, `unchanged`, `resources`. Drift is not a failure (`ok` True, exit code 2). |
| `policy_check(policy, *, plan_file=None, vars=None)` | `policy check STACK --policy P... [--plan F]` | `PolicyCheckResult`: `denies`, `warns`, `violations`. A denial is **returned** (`ok` False, `exit_code` 3). |
| `cost(prices, *, ceiling=None, approved=None, phase=None, vars=None)` | `cost STACK --prices P ...` | `CostResult`: `currency`, `total`, `clouds`, `resources`, `stacks`. `ceiling` is a number, `"cloud=N"` or `{"cloud": N}`. A failed gate is **returned** (`ok` False, exit code 1). |
| `test(paths=None, *, filter=None, allow_real=False)` | `test [PATH...]` (in `dir`) | `TestResult`: `passed`, `failed`, `files` (with `runs`). Failed tests are **returned** (`ok` False). |
| module `version(*, dam_bin=None)` | `version` | `VersionResult`: `version`, `api.result`, `api.event` (the schema versions dam speaks). |

`targets`, `replace` and `policy` take one path/address or a list. Every method also
takes, keyword-only:

| Option | Meaning |
| --- | --- |
| `on_event` | `Callable[[Event], None]`, called with each event as dam writes it. |
| `on_stderr` | `Callable[[str], None]`, called with each line dam writes to stderr (its human log). |
| `timeout` | Seconds for the whole call. |
| `cancel` | A `threading.Event` (anything with `is_set()`); set it to cancel. |
| `grace_period` | Overrides the Stack's. |
| `extra_args` | More dam arguments (`["--lock-timeout", "30"]`). |

Callbacks run on the calling thread. An exception raised by a callback stops dam
(as a cancel does) and propagates.

### Results

Every result has the envelope `schema`, `command`, `ok`, `exit_code`,
`dam_version`, `duration_ms`, `diagnostics` (`Diagnostic(severity, message,
address)`), `policy` (the report, when run with `policy=`), `interrupted` (set when a
signal stopped dam), and `raw`, the object dam printed: fields the SDK does not model are in `result.raw` / `result.get(name)`.
Planned resources are `PlannedResource(address, kind, action, summary,
unknown_values, sensitive, diffs)`.

Sensitive values never appear in a result or an event: sensitive outputs read
`"<sensitive>"`, sensitive diffs show `<sensitive>`.

## Events

Each event is an `Event` (`schema`, `seq`, `time`, `elapsed_ms`, `type`, `raw`) or,
for the known types, a subclass with typed fields: `RunStart`, `RunEnd`,
`ResourcePlanned`, `ResourceOpStart`, `ResourceOpProgress`, `ResourceOpEnd`,
`DiagnosticEvent`, `CheckWarning`, `Summary` (`phase`, `counts`),
`PolicyResultEvent`, `CostResultEvent` (`report`), `OutputsEvent`,
`TestResultEvent`, `RunInterrupted` (`signal`, `stage`, `grace_ms`). Event types the SDK does not know arrive as a plain `Event`.
(`ResourceOpProgress` and `ResourceOpEnd` subclass `ResourceOpStart`: test
`ev.type` to tell them apart.)

The generator form runs the call in a worker thread and yields its events:

```python
with dam.stream(stack.apply, vars={"msg": "hi"}, timeout=300) as run:
    for ev in run:
        print(ev.seq, ev.type)
print(run.result.outputs)       # the call's return value
```

If the call fails, the iteration raises its error after the last event. Leaving the
`with` block early (or `run.close()`) cancels the call and waits for dam to stop.

## Errors

| Error | When |
| --- | --- |
| `DamError` | The result says `ok: false` (except the returned reports above), or dam printed no result (it crashed or was killed). Carries `command`, `argv`, `exit_code` (negative: the signal that ended dam), `result` (or None), `diagnostics`, `stderr` (the last 64 KiB) and `pid`. |
| `PolicyDeniedError(DamError)` | `plan`/`apply`/`destroy` with `policy=` and a rule denied (exit code 3); the report is `e.result.policy`. |
| `DamCancelledError(DamError)` | `cancel` was set; `result` is dam's interrupted result (None if it was killed). |
| `DamTimeoutError(DamCancelledError)` | `timeout` ran out. |
| `DamVersionError(DamError)` | dam answered with a schema the SDK does not speak (`dam.result/v2`): the dam is newer than the SDK. |
| `ValueError` | A call the SDK refuses before running dam (a stack command without a stack file, inputs with a saved plan). |
| `OSError` | The dam binary could not be started. |

## Cancelling and timeouts

On cancel or timeout the SDK sends dam `SIGINT`. dam starts nothing new, lets the
operations in flight finish, records them, releases the state lock and prints its
result: exit code 130, `ok` False and `interrupted` (`Interrupted(signal, forced)`).
The SDK raises `DamCancelledError` / `DamTimeoutError` carrying that result and the
stderr tail. If dam is still running after `grace_period` seconds (default 10), it
gets `SIGKILL` and `result` is None. Unless the environment sets
`DAM_INTERRUPT_GRACE` (dam's own wait for the operations in flight), the SDK sets it
to `grace_period` less 6 seconds (dam's forced stop takes at most 5), so dam has time
to push the state and unlock. It sets `DAM_INTERRUPT_CLEANUP_GRACE` (how long after
the signal a cancelled `dam test` may go on destroying what its runs made) the same
way, so dam stops that cleanup before `SIGKILL`; what it had not destroyed by then is
left behind, so give `test()` a `grace_period` long enough for its teardown (see
[Cancelling](../../docs/automation.md#cancelling)). If dam had already printed an
`ok` result when the cancel arrived, that result is returned.

## Compatibility

This SDK speaks `dam.result/v1` and `dam.event/v1`. It ignores fields and event
types it does not know (dam may add them within v1) and raises `DamVersionError` on
a schema version it does not know. `dam.version().api` lists what a dam speaks.

## Tests

From this directory, against `$DAM_BIN` or else `../../build/dam` (skipped if
neither exists):

```bash
python -m unittest discover -s tests -v
```
