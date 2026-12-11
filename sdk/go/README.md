# dam Go SDK

A thin Go client for dam's [Automation API](../../docs/automation.md). It runs the
`dam` binary with `--output json --events jsonl`, streams its events while it runs,
and decodes the result into typed values. Standard library only; Go 1.21+.

## Install

The module is `github.com/17robots/dam/sdk/go` (package `dam`). Use it from a
checkout of the dam repository with a `replace` directive:

```
require github.com/17robots/dam/sdk/go v0.0.0
replace github.com/17robots/dam/sdk/go => /path/to/dam/sdk/go
```

It needs a `dam` binary: the `Bin` option or `Stack.Bin`, else `$DAM_BIN`, else
`dam` on `PATH`.

## Quick start

```go
s := dam.NewStack("infra/web.dcf") // runs in infra/, where .dam/state.db lives
s.Vars = map[string]any{"env": "prod", "replicas": 3, "zones": []string{"a", "b"}}

plan, err := s.Plan(ctx, dam.PlanOptions{})
if err != nil { return err }
if plan.HasChanges {
	res, err := s.Apply(ctx, dam.ApplyOptions{},
		dam.OnEvent(func(e dam.Event) { fmt.Println(e.Seq, e.Type, e.Address) }),
		dam.Timeout(10*time.Minute))
	if err != nil { return err }
	fmt.Println(res.Outputs["url"])
}
```

`examples/lifecycle` plans, applies, reads the outputs of and destroys a local file,
printing the events: `DAM_BIN=../../build/dam go run ./examples/lifecycle`.

## API

`Stack` fields: `File` (the stack, relative to `Dir` or absolute), `Dir` (the working
directory, default the directory of `File`, which is then passed by its base name),
`Workspace` (sent as `DAM_WORKSPACE`), `Vars` (sent as `--vars-json`), `Env` (added to
the parent's environment), `Bin` and `StatePath` (`--state`, on every command that
takes it). Relative paths in options (plan files, policies, prices) are relative to
`Dir`.

| Method | dam command | Returns |
| --- | --- | --- |
| `Plan(ctx, PlanOptions{Out, Targets, Replace, NoRefresh, Policy})` | `plan --detailed-exitcode` | `*PlanResult`; changes (exit 2) are `OK` |
| `Apply(ctx, ApplyOptions{PlanFile, Targets, Replace, Policy})` | `apply STACK` or `apply PLANFILE` | `*ApplyResult` with `Outputs` |
| `Destroy(ctx, DestroyOptions{Targets, Policy})` | `destroy` | `*DestroyResult` |
| `Refresh(ctx)` | `refresh` | `*RefreshResult` |
| `Outputs(ctx, stackName)` | `output [--stack NAME]` | `*OutputResult`: `Outputs` (name -> value), `Items` |
| `StateList(ctx)` | `state list` | `*StateListResult` |
| `Drift(ctx)` | `drift` | `*DriftResult`; drift (exit 2) is `OK` |
| `PolicyCheck(ctx, policies, planFile)` | `policy check --policy P... [--plan F]` | `*PolicyCheckResult`; a denial (exit 3) is returned, not an error |
| `Cost(ctx, CostOptions{Prices, Ceiling, Approved, Phase, MaxCeiling, PlanFile})` | `cost` | `*CostResult`; a failed gate (exit 1 with a report) is returned |
| `Test(ctx, TestOptions{Paths, Filter, AllowReal})` | `test` (in `Dir`) | `*TestResult`; failing tests are returned |
| `dam.Version(ctx)` | `version` | `*VersionResult` (`API.Result`, `API.Event`, `SpeaksV1()`) |

Every method takes per-call options: `OnEvent(fn)`, `EventChannel(ch)`,
`OnStderr(fn)` (stderr lines), `Timeout(d)`, `GracePeriod(d)`, `ExtraArgs(...)`,
`ExtraVars(map)` (merged over `Stack.Vars`) and `Bin(path)`.

Every result type embeds `dam.Result`, the envelope: `OK`, `ExitCode`, `DamVersion`,
`DurationMS`, `Diagnostics` (`Severity`, `Message`, `Address`), `Policy` (the report
when `--policy` ran), `Interrupted` (set when a signal stopped dam), and `Raw`, the
whole line. `Lookup(name, &v)` reads a field the SDK does not model. Sensitive outputs
read `"<sensitive>"`.

Saved plans: `Plan` with `Out`, then `Apply` with `PlanFile`. Applying a saved plan
passes no inputs (the plan records them), and `ExtraVars` is then an error.

## Events

`OnEvent` gets each `dam.Event` as dam writes it, in order, on the goroutine reading
dam's stdout (dam waits while the callback runs). `EventChannel(ch)` sends each event
on `ch`, blocking until it is received or the context ends. The SDK never closes `ch`:
close it yourself after the call returns.

`Event` has the base fields (`Schema`, `Seq`, `Time`, `ElapsedMS`, `Type`), the common
ones (`Command`, `Stack`, `Address`, `Kind`, `Action`, `Op`, `OK`, `DurationMS`,
`Severity`, `Message`, `Outputs`, `Signal`, `Stage`, ...) and `Raw`. `Decode(&v)` reads
the whole event; `PolicyReport()` and `CostReport()` decode the report of
`policy_result` and `cost_result` events. Event types are constants (`dam.EventResourceOpEnd`, ...).
Unknown event types and fields are passed through.

## Errors

A failed command returns a `*dam.DamError`. It carries `Command`, `ExitCode`, `Result`
(the envelope, nil when dam printed none), `Diagnostics`, `Stderr` (the last 64 KiB)
and `Err`, the cause beyond the result. When dam printed a result, the typed result
is returned alongside the error. `errors.Is` sees through it:

- `context.Canceled` / `context.DeadlineExceeded`: the call was cancelled or timed out;
- `dam.ErrNoResult`: dam ended without a result (crashed, killed, not dam);
- `dam.ErrUnsupportedSchema`: dam answered `dam.result/v2` or another version this SDK
  does not speak (dam is newer than the SDK);
- the `exec` error when the binary could not start.

```go
var de *dam.DamError
if errors.As(err, &de) {
	for _, d := range de.Diagnostics { log.Printf("%s: %s", d.Severity, d.Message) }
}
```

## Cancellation

Cancel the call's context, or pass `Timeout(d)`. The SDK sends dam `SIGINT`. dam
starts nothing new, lets the operations in flight finish, records them, releases the
state lock and prints its result: exit code 130, `OK` false and `Interrupted`
(`Signal`, `Forced`) set. The call returns that result with a `*DamError` wrapping
`context.Canceled` (or `context.DeadlineExceeded`). If dam is still running after the
grace period (`GracePeriod`, default 10 s), it gets `SIGKILL`. Unless the environment
sets `DAM_INTERRUPT_GRACE` (dam's own wait for the operations in flight), the SDK sets
it to the grace period less 6 seconds (dam's forced stop takes at most 5), so dam has
time to push the state and unlock. It sets `DAM_INTERRUPT_CLEANUP_GRACE` (how long
after the signal a cancelled `dam test` may go on destroying what its runs made) the
same way, so dam stops that cleanup before `SIGKILL`; what it had not destroyed by
then is left behind, so give `Test` a `GracePeriod` long enough for its teardown. On
Windows the
process is killed right away. See [Cancelling](../../docs/automation.md#cancelling).

## Compatibility

This SDK speaks `dam.result/v1` and `dam.event/v1`. It ignores unknown fields and event
types, and refuses other schema versions with `ErrUnsupportedSchema`. `dam.Version`
lists the versions a dam speaks.

## Tests

```
go test ./...
```

The tests run the real binary (`$DAM_BIN`, else `../../build/dam`; they skip without
one), each in its own temp directory, with the `local` provider and a 127.0.0.1
socket that never answers (for the timeout tests). `examples/testing` of the dam
repository is the `dam test` fixture.
