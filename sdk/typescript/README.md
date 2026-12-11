# @17robots/dam: TypeScript / JavaScript SDK

A thin client for dam's [Automation API](../../docs/automation.md). It runs the `dam`
binary with `--output json --events jsonl`, hands you each `dam.event/v1` event while
dam runs, and returns the `dam.result/v1` result as a typed object. Your stacks stay
in DCF.

- Node 18 or newer, no dependencies (Node built-ins only), plain ESM JavaScript with a
  hand-written `index.d.ts` for TypeScript.
- Speaks `dam.result/v1` and `dam.event/v1` (any dam that lists them in
  `dam version --output json`).
- Not published to npm: install it from this directory.

## Install (from a path)

```bash
npm install /path/to/dam/sdk/typescript      # or: pnpm add / bun add / yarn add file:...
```

or in `package.json`: `"@17robots/dam": "file:../dam/sdk/typescript"`. Nothing needs
building. The SDK runs `dam` from `PATH` unless you pass `damBin` or set `DAM_BIN`.

## Quick start

```ts
import { Stack, isEvent } from '@17robots/dam';

const stack = new Stack({ file: 'infra/web.dcf', vars: { env: 'prod', replicas: 3 } });

const plan = await stack.plan();
if (plan.has_changes) {
  const applied = await stack.apply({
    onEvent: (ev) => {
      if (isEvent(ev, 'resource_op_end')) console.log(ev.op, ev.address, ev.ok, `${ev.duration_ms} ms`);
    },
    timeoutMs: 30 * 60_000,
  });
  console.log(applied.outputs);          // sensitive outputs read "<sensitive>"
}
```

[`examples/local-file.js`](examples/local-file.js) plans, applies, reads outputs and
destroys a local file, printing the events:

```bash
DAM_BIN=../../build/dam node examples/local-file.js
```

## The Stack

```ts
new Stack({
  file: 'web.dcf',        // the stack file
  dir: undefined,         // working directory (where .dam/ lives); default: the file's directory
  workspace: 'staging',   // sets DAM_WORKSPACE (per-workspace state)
  vars: { n: 2, tags: ['a', 'b'] },   // inputs, sent as --vars-json
  env: { AWS_PROFILE: 'ci' },         // added to the parent's environment
  damBin: '/usr/local/bin/dam',       // else DAM_BIN, else dam on PATH
  statePath: 'state.db',  // --state PATH on every command that takes it
  graceMs: 10_000,        // SIGINT -> SIGKILL grace period on cancellation
});
```

dam runs in `dir`. With `dir` given, `file` is relative to it (as dam sees it);
without, `dir` is the file's directory.

| Method | dam command | Returns |
| --- | --- | --- |
| `plan({out, targets, replace, refresh, policy})` | `dam plan STACK --detailed-exitcode ...` | `PlanResult`; changes (exit 2) are `ok` |
| `apply({planFile, targets, replace, policy})` | `dam apply STACK` or `dam apply PLANFILE` | `ApplyResult` with `outputs` |
| `destroy({targets, policy})` | `dam destroy STACK` | `DestroyResult` |
| `refresh()` | `dam refresh STACK` | `RefreshResult` |
| `outputs({stackName})` | `dam output [--stack NAME]` | name -> value |
| `stateList()` | `dam state list` | `StateListResult` (`resources`) |
| `drift()` | `dam drift STACK` | `DriftResult`; drift (exit 2) is `ok`, `drifted: true` |
| `policyCheck({policy, planFile})` | `dam policy check STACK --policy P...` | `PolicyCheckResult`; a denial (exit 3) is returned, `ok: false` |
| `cost({prices, ceiling, approved, phase})` | `dam cost STACK --prices P ...` | `CostResult`; a failed gate (exit 1) is returned, `ok: false` |
| `test({paths, filter, allowReal})` | `dam test [PATH...]` (in `dir`) | `TestResult`; failed tests are returned, `ok: false` |
| `stream(method, options)` | any of the above | a `DamRun` (below) |

Module functions: `version()` (`dam version`: `{version, api: {result, event}}`) and
`run(args, options)`, which runs any dam command (`run(['project', 'plan'])`) and
returns its result whether `ok` or not.

Every method also takes the call options:

| Option | Meaning |
| --- | --- |
| `vars` | Inputs merged over the Stack's (methods that take inputs; not with `planFile`). |
| `onEvent(ev)` | Each event as dam writes it. If it throws (or its promise rejects), dam is stopped and the call rejects with that error. |
| `onStderr(line)` | Each line dam writes to stderr (the human log). |
| `signal` | An `AbortSignal` that cancels the call. |
| `timeoutMs` | Cancel after this long. |
| `graceMs` | SIGINT -> SIGKILL grace period for this call. |
| `extraArgs` | More arguments, after the SDK's own. |

Results are the objects dam printed, with dam's field names (`has_changes`,
`exit_code`, `run_id`, ...), so fields a newer dam adds are there too; `index.d.ts`
types the ones [the contract](../../docs/automation.md) lists. Each result and event
also has a non-enumerable `raw` (the same object). Every result has `ok`,
`exit_code`, `dam_version`, `duration_ms` and `diagnostics`, and `interrupted` when a
signal stopped dam.

## Events

Each event has `schema`, `seq` (1, 2, 3, ...), `time`, `elapsed_ms` and `type`
(`run_start`, `resource_planned`, `summary`, `resource_op_start`, `resource_op_end`,
`diagnostic`, `policy_result`, `cost_result`, `outputs`, `test_result`,
`run_interrupted`, `run_end`, ...). Unknown types and fields are passed on as they are. `isEvent(ev, type)` narrows
an event to its typed form.

With a callback:

```ts
await stack.apply({ onEvent: (ev) => console.log(ev.seq, ev.type) });
```

or as an async iterator: `stream()` starts the call at once and buffers its events.

```ts
const run = stack.stream('apply', { timeoutMs: 600_000 });
for await (const ev of run) console.log(ev.seq, ev.type);   // throws if the call failed
const result = await run.result;                            // ApplyResult
```

Breaking out of the loop does not stop dam; `run.cancel()` does.

## Errors

A command whose result is not `ok` (outside the returned-report cases above) rejects
with a `DamError`:

```ts
import { DamError } from '@17robots/dam';

try {
  await stack.apply();
} catch (e) {
  if (e instanceof DamError) {
    e.command;      // 'apply'
    e.exitCode;     // 1 (null if killed by a signal)
    e.result;       // the dam.result/v1 object, or null
    e.diagnostics;  // [{severity, message, address?}]
    e.stderr;       // the last 64 KiB of stderr
  }
}
```

`DamError` is also what you get when dam cannot start or ends without a result (a
crash). Its subclasses:

- `DamCancelledError` (`reason: 'abort'`): the `signal` fired or `run.cancel()` was
  called; `DamTimeoutError` (`reason: 'timeout'`), a subclass, for `timeoutMs`. Its
  `result` is dam's interrupted result (see Cancellation).
- `DamProtocolError`: dam printed a schema this SDK does not speak (say
  `dam.result/v2`): the dam is newer than the SDK.

Argument mistakes (no stack file, `policyCheck` without a policy, `apply` with both
`planFile` and `vars`) reject with a `TypeError`.

## Cancellation

On `signal` abort or `timeoutMs`, the SDK sends dam `SIGINT`. dam starts nothing new,
lets the operations in flight finish, records them, releases the state lock and prints
its result: exit 130, `ok: false` and `interrupted: {signal, forced}`. The call rejects
with `DamCancelledError` (or `DamTimeoutError`) once dam is gone, its `result` that
result (null if dam was killed). If dam is still running after `graceMs` (default
10 s), it gets `SIGKILL`. Unless the environment sets `DAM_INTERRUPT_GRACE` (dam's own
wait for the operations in flight), the SDK sets it to `graceMs` less 6 s (dam's forced stop takes at most 5 s), so dam has
time to unlock. It sets `DAM_INTERRUPT_CLEANUP_GRACE` (how long after the signal a
cancelled `dam test` may go on destroying what its runs made) the same way, so dam
stops that cleanup before `SIGKILL`; what it had not destroyed by then is left behind,
so give `test()` a `graceMs` long enough for its teardown. See
[Cancelling](../../docs/automation.md#cancelling).

```ts
const ac = new AbortController();
setTimeout(() => ac.abort(), 5_000);
await stack.plan({ signal: ac.signal });   // DamCancelledError after 5 s
```

## Compatibility

The SDK speaks `dam.result/v1` and `dam.event/v1`. Under `v1` dam may add fields,
event types and command values; the SDK passes them on. A different schema version
is a `DamProtocolError`. Check what a dam speaks with
`(await version()).api`.

## Tests

From this directory, against the real dam (`DAM_BIN`, else `../../build/dam`; the
tests that need it are skipped when it is missing):

```bash
node --test test/
```

They use temp directories, the `local` provider and a 127.0.0.1 socket (for a command
that hangs), and take about two seconds.
