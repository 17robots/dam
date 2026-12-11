# Automation API

Programs drive dam through its command line: they run the `dam` binary, read one
JSON result per command and, if they like, a stream of JSON events while it runs.
Stacks stay in DCF. The interface is versioned (`dam.result/v1`, `dam.event/v1`) and
described by JSON Schemas in [`schemas/api/`](../schemas/api/). Thin clients for Go,
TypeScript and Python live in [`sdk/`](../sdk/); anything else can speak the
protocol directly.

```bash
dam apply infra.dcf --vars-json '{"env": "prod", "replicas": 3}' --output json --events jsonl
```

```json
{"schema":"dam.event/v1","seq":1,"time":"2026-12-10T20:08:49Z","elapsed_ms":0,"type":"run_start","command":"apply","dam_version":"0.30.0"}
{"schema":"dam.event/v1","seq":2,"time":"2026-12-10T20:08:49Z","elapsed_ms":5,"type":"resource_planned","stack":"web","address":"f","kind":"local.file","action":"create","summary":"create local.file (1d241be0b4c2fcda)","unknown_values":false,"sensitive":false,"diffs":["+ path = ./f.txt"]}
{"schema":"dam.event/v1","seq":3,"time":"2026-12-10T20:08:49Z","elapsed_ms":5,"type":"resource_op_start","stack":"web","address":"f","kind":"local.file","op":"create"}
{"schema":"dam.event/v1","seq":4,"time":"2026-12-10T20:08:49Z","elapsed_ms":6,"type":"resource_op_end","stack":"web","address":"f","kind":"local.file","op":"create","ok":true,"duration_ms":1,"provider_id":"./f.txt"}
...
{"schema":"dam.event/v1","seq":9,"time":"2026-12-10T20:08:49Z","elapsed_ms":6,"type":"run_end","command":"apply","ok":true,"exit_code":0,"duration_ms":6}
{"schema":"dam.result/v1","command":"apply","ok":true,"exit_code":0,"dam_version":"0.30.0","duration_ms":6,"stack":"web","run_id":1,"created":1,"updated":0,"destroyed":0,"plan_file":"","resources":[...],"outputs":{"path":"./f.txt"},"diagnostics":[]}
```

## The flags

Every command takes these; they are taken out of the arguments before the command
sees them.

| Flag | Meaning |
| --- | --- |
| `--output json` | Print one `dam.result/v1` object on stdout when the command ends, and nothing else there: human text goes to stderr. `--json` (which several commands took before) is the same. `--output text` is the default. |
| `--events jsonl` | Write `dam.event/v1` objects, one per line, to stdout as things happen. Implies `--output json`: the result is the stream's last line. |
| `--events-file PATH` | Append the events to `PATH` instead (implies `--events jsonl`). `/dev/fd/N` names a descriptor the caller passed down. stdout then follows `--output`. |
| `--vars-json JSON` | Inputs as a JSON object: inline, `@FILE`, or `-` for stdin. Strings, numbers, booleans, lists and objects map to DCF values; `null` leaves an input unset. It sits over every `--vars-file` and under `--var`. |

Under `--output json`, text a command would print to stdout goes to stderr; that
includes data some commands print there (`dam output --dcf`, `dam convert` without
`--out`, `state pull --out -`), so give those a file.

`--var k=v`, `--vars-file F`, `--state PATH`, `--target ADDR` and the rest work as
in [the CLI reference](cli.md). The workspace comes from `DAM_WORKSPACE` (else
`.dam/workspace`, else `default`).

## The result: `dam.result/v1`

One object, on one line, always last on stdout, also when the command failed early
(a stack that does not parse, a bad flag). Every result has:

| Field | Meaning |
| --- | --- |
| `schema` | `"dam.result/v1"`. |
| `command` | `plan`, `apply`, `state list`, `project plan`, ... (with the subcommand). |
| `ok` | The command did what was asked: exit code 0, or 2 when the command reports changes (`plan --detailed-exitcode`, `drift`, `project plan --detailed-exitcode`). |
| `exit_code` | The process exit code (below). |
| `dam_version` | The dam that answered. |
| `duration_ms` | How long the command ran. |
| `diagnostics` | `[{severity, message, address?}]`: every message dam wrote to stderr, `severity` `error`, `warning` or `info`. `address` is the resource a message names, when it names one. |
| `interrupted` | Only when a signal stopped the command: `{signal, forced}`, `signal` `SIGINT` or `SIGTERM`, `forced` true when a second signal or the end of the grace period cut running operations off (see [Cancelling](#cancelling)). |

and, when it ran, the command's own fields:

| Command | Fields |
| --- | --- |
| `version` | `version`, `api` (`{result: [...], event: [...]}`: the schema versions this dam speaks). |
| `plan` | `stack`, `create`, `update`, `move`, `drift`, `destroy`, `unchanged`, `has_changes`, `refreshed`, `plan_file` (`--out`, or ""), `resources` (planned resources, below), `warnings` (failing `checks`), and `snapshot*` for a plan against a snapshot. |
| `apply` | `stack`, `run_id`, `created`, `updated`, `destroyed`, `plan_file` (the saved plan applied, or ""), `resources` (what the run planned), `outputs` (name -> value), `warnings`. |
| `destroy` | `stack`, `run_id`, `destroyed`. |
| `refresh` | `stack`, `checked`, `drifted`, `missing`. |
| `drift` | `stack`, `drifted`, `drift_count`, `create`, `update`, `destroy`, `unchanged`, `resources`. |
| `output` | `outputs` (name -> value), `items` (`[{stack, name, value, sensitive}]`). |
| `state list` | `resources` (`[{address, kind, status, provider_id, props_hash, stack}]`). |
| `policy check` | The policy report: `stack`, `denies`, `warns`, `violations`, ... |
| `cost` | The cost report: `currency`, `clouds`, `resources`, `stacks`, ... |
| `test` | `passed`, `failed`, `files` (`[{path, stack, ok, error, runs: [{name, command, ok, failures}], kept_dir?, retry?, leaked?}]`). |
| `project *` | `stacks`: one entry per stack run, `{key, ok, exit_code}` plus that stack's own fields (as `plan`, `apply`, ... give them). |

A planned resource (in `resources`) is `{address, kind, action, summary,
unknown_values, sensitive, diffs}`; `action` is `create`, `update`, `replace`, `move`,
`repair` (drift dam puts back), `destroy` or `none`. `diffs` are the lines dam's text
plan shows. Any command run with `--policy` adds `policy`, the report of the rules it
checked.

**Sensitive values never appear** in a result or an event: sensitive outputs read
`"<sensitive>"`, and diffs of sensitive props show `<sensitive>`, as in dam's text
output.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Done. |
| 1 | An error: the stack, a provider, the state, a failed test or cost gate. |
| 1 | Also: a flag the command does not take (`error: dam plan: unknown flag '--bogus'`), and `--flag=value` for a flag that takes its value apart (`--var k=v`, not `--var=k=v`); only `--refresh=false` and the flags above take `=`. |
| 2 | A usage error (a missing argument, a bad flag value), or, with `ok: true`, changes: `plan --detailed-exitcode` and `project plan --detailed-exitcode` found changes, `drift` found drift. |
| 3 | A policy rule denied (`policy check`, `plan`/`apply`/`destroy --policy`, `project policy`). |
| 130, 143 | Stopped by `SIGINT` (130) or `SIGTERM` (143), as a shell reports it: see [Cancelling](#cancelling). |

These are the codes dam has always used; `ok` tells the two meanings of 2 apart.

## Events: `dam.event/v1`

Each line is one object with `schema` (`"dam.event/v1"`), `seq` (1, 2, 3, ... in the
order written), `time` (UTC, seconds), `elapsed_ms` (since the command started) and
`type`:

| Type | Fields | When |
| --- | --- | --- |
| `run_start` | `command`, `dam_version` | First. |
| `resource_planned` | `stack`, `address`, `kind`, `action`, `summary`, `unknown_values`, `sensitive`, `diffs` | Per resource, once a plan is made (`plan`, `drift`, and `apply` before it changes anything). |
| `check_warning` | `stack`, `message` | A failing `checks` assertion. |
| `summary` | `stack`, `phase` and counts | After a plan (`phase` `plan`, `drift`, `apply`: `create`, `update`, `move`, `drift`, `destroy`, `unchanged`, `has_changes`), after an apply (`applied`: `run_id`, `created`, `updated`, `destroyed`; `interrupted`: the same counts without `run_id`, when a signal stopped it), `refresh` (`checked`, `drifted`, `missing`) and `destroy` (`destroyed`). |
| `resource_op_start` | `stack`, `address`, `kind`, `op` | A provider call begins: `op` is `create`, `update`, `replace` or `delete`. Operations on independent resources run in parallel, so their events interleave. |
| `resource_op_progress` | `stack`, `address`, `kind`, `op`, `message` | Reserved for providers that report progress; none do yet. |
| `resource_op_end` | `stack`, `address`, `kind`, `op`, `ok`, `duration_ms`, `provider_id`?, `error`? | The call returned. |
| `diagnostic` | `severity`, `message`, `address`? | As it is written to stderr (the result lists them all again). |
| `policy_result` | `report` | A policy check ran (`policy check`, or `--policy` on another command). |
| `cost_result` | `report` | `dam cost` priced the stacks. |
| `outputs` | `stack`, `outputs` | After an apply. |
| `test_result` | `file`, `ok`, `run`?, `command`?, `failures`?, `error`? | Per run of a test file, and for a file that failed as a whole. |
| `run_interrupted` | `signal`, `stage`, `grace_ms`? | A signal arrived: `stage` `stopping` for the first (no new operation starts; the running ones get `grace_ms`), `forced` for a second one or when the grace ran out. |
| `run_end` | `command`, `ok`, `exit_code`, `duration_ms` | Last, just before the result. |

A `dam test` run also streams the events of the plans and applies its runs make.

## Versioning and compatibility

The `v1` in `dam.result/v1` and `dam.event/v1` is the contract. While it stays
`v1`, dam may:

- add fields to a result, an event or a nested object;
- add event types, `command` values, `action` and `op` values, and `diagnostic`
  severities;
- change the wording of messages, summaries and diffs (they are for people);
- change the order of fields and the timing and number of events of a kind
  (`diagnostic`, `resource_op_*`).

It may not, without a `v2`: remove or rename a field, change a field's type or
meaning, stop emitting `run_start`, `run_end` or the result, change the exit codes,
or put anything but events and the result on stdout under `--output json`.

A client should therefore ignore unknown fields and event types, compare `schema` to
the versions it knows, and read `dam version --output json` (its `api` field) to see
which versions a dam speaks. A dam that moves to `v2` will keep answering `v1` for at
least one minor release, behind a flag.

The schemas in [`schemas/api/`](../schemas/api/) are checked against dam's real
output by `scripts/smoke_api.sh` (part of `just smoke`), with the stdlib-only
checker `scripts/lib/api_check.py`, which other tools can use too:

```bash
dam plan infra.dcf --output json --events jsonl | python3 scripts/lib/api_check.py schemas/api --result-last
```

## Cancelling

Send dam `SIGINT` or `SIGTERM` (what CI runners send on a cancel or timeout) to stop
a `plan`, `apply`, `destroy`, `refresh`, `import`, `drift`, `test` or `project`
command. On the first signal dam:

1. emits `run_interrupted` (`stage` `stopping`) and starts no new resource operation;
2. lets the operations in flight finish, for up to `DAM_INTERRUPT_GRACE` seconds
   (default 20; `0` stops at once);
3. records what finished in the state and pushes it to the remote backend, releases
   the state lock, and ends with `run_end` and a result with `ok: false`, the
   `interrupted` field and the counts so far (an `apply` result has `stack`,
   `created`, `updated`, `destroyed`), exiting 130 (`SIGINT`) or 143 (`SIGTERM`).

The exit code becomes 130 or 143, and the result carries `interrupted`, only when
the signal cut the command short. A command that had already done all its work (the
signal came during its last operation, or after it) keeps its own code (1 for an
apply whose last operation failed, 2 for changes, 3 for a policy denial) and its own
result, without `interrupted`; the `run_interrupted` event still reports the signal.

`dam test` destroys what its runs made even after a signal: that cleanup may run
until `DAM_INTERRUPT_CLEANUP_GRACE` seconds after the signal (default 120, never less
than `DAM_INTERRUPT_GRACE`). Then, or on a second signal, dam stops at once as below,
and what the cleanup had not destroyed yet is left behind.

A second signal, or the grace running out, stops at once (`run_interrupted` with
`stage` `forced`, and `interrupted.forced` true). The guarantees then:

- dam exits within **5 seconds**. It waits up to a second for a state write in
  progress, then pushes what the state records and releases the lock with the time
  that is left. A backend that does not answer in time keeps the lock until the next
  run takes it over; the state pushed after the last finished wave is there.
- the provider calls still running are abandoned, and an object one of them was
  creating may exist without being in the state (`dam import` adopts it).
- there is exactly one `run_end` event and one result: the command and the forced
  stop never both write them.

The next `plan` shows only what is left to do.

Only `SIGKILL` (or a crash) leaves the lock behind. Each operation is committed to
the state as it finishes, and S3 and PostgreSQL state is pushed after every wave, so
little is lost; the next run takes the lock over (at once on the same machine, after
its lease elsewhere): see [the lock](state.md#the-lock-who-holds-it-stale-locks-cancelling).
`dam state force-unlock` is needed only for a lock an older dam release left.

A run that loses its lock stops the same way, with exit code 1. This happens when it
was stopped or cut off for most of its lease and another run took the lock over. It
starts nothing more and pushes nothing, so it never overwrites the newer state. Its
error says where its own copy of the state is.

**Whatever sends SIGKILL** should allow `DAM_INTERRUPT_GRACE` plus 5 seconds after
the first signal, and for `dam test` `DAM_INTERRUPT_CLEANUP_GRACE` plus 5 (the
larger of the two). The SDKs do: on cancellation or timeout they send `SIGINT`, wait
a grace period (10 seconds by default) for the clean result above, and only then
send `SIGKILL`. Unless they are set already, they set both `DAM_INTERRUPT_GRACE` and
`DAM_INTERRUPT_CLEANUP_GRACE` to their grace minus 6 seconds (4 by default), so dam
stops, a test's cleanup included, before `SIGKILL`. To let a cancelled `test` finish
its teardown, give it a grace period long enough for that (or set
`DAM_INTERRUPT_CLEANUP_GRACE` and a grace period at least 6 seconds longer).

## The SDKs

| SDK | Where | Needs |
| --- | --- | --- |
| Go | [`sdk/go`](../sdk/go/), `github.com/17robots/dam/sdk/go` | Go 1.21+ |
| TypeScript | [`sdk/typescript`](../sdk/typescript/) | Node 18+, no dependencies |
| Python | [`sdk/python`](../sdk/python/) | Python 3.9+, no dependencies |

Each wraps one stack (its file, working directory, workspace, inputs and
environment) and offers `plan`, `apply` (also of a saved plan), `destroy`,
`refresh`, `outputs`, `state list`, `drift`, `policy check`, `cost` and `test`,
with an event callback (or iterator), a timeout and cancellation. A failed command
raises (or returns) an error carrying the result and its diagnostics. They find
`dam` on `PATH` unless given a path (`DAM_BIN`). See each SDK's README.
