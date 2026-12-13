# CLI Reference

Every command also takes `--output json` (one `dam.result/v1` object on stdout; `--json`
is the same), `--events jsonl` / `--events-file PATH` (a `dam.event/v1` stream) and
`--vars-json JSON|@FILE|-` (inputs as JSON). Exit codes: 0 ok, 1 error, 2 a usage error
or (with `ok: true` in the result) changes found by `plan --detailed-exitcode` or
`drift`, 3 a policy denial. A flag the command does not take is an error (exit 1). See
[Automation API](automation.md).

## Core Workflow

| Command | Description |
| --- | --- |
| `dam init [infra.dcf] [--cloud podman\|aws\|gcp]` | Scaffold a starter stack (`//@schema $dam/stack`). |
| `dam modules get [stack.dcf] [--update]` | Fetch the stack's remote module sources (git, or archives pinned by sha256; the remote modules they use too) into `.dam/modules/` and pin them in `dam.lock` beside the stack. Without `--update`, git sources stay at their locked commits; `--update` moves each `ref` to its current commit. Stack loads never fetch; they refuse a remote module that is not locked and fetched. See [Remote module sources](CONFIG.md#remote-module-sources). |
| `dam validate <stack.dcf> [--var k=v] [--vars-file f.dcf]` | Validate DCF schemas, typed inputs, and DAG (rejects cycles). |
| `dam graph <stack.dcf> [--dot]` | Print topological dependency DAG (plain text or Graphviz DOT). |
| `dam plan <stack.dcf> [--destroy] [--out plan.json] [--detailed-exitcode] [--json] [--policy p.dcf] [--refresh=false]` | Detect drift, preview creates/updates/moves/destroys, and optionally save a verified plan file (any name: `dam apply` knows a saved plan by its content). With `--destroy`, plans destruction of every managed resource in state in reverse DAG order (honoring `prevent_destroy`, evaluating `--policy` change rules, exiting `2` with `--detailed-exitcode` when resources would be destroyed and `0` when state is empty, and writing `"destroy": true` to `--out` for exact execution via `dam apply <plan>`). With `--policy`, static rules run first and change rules check the plan (a denied plan is not saved; exit 3). `--refresh=false` diffs against state alone: no provider reads, no provider credentials, unresolvable secrets unknown; the plan is marked unrefreshed and `dam apply` refuses its saved file (see [Stacks](stacks.md#plans-from-state-alone---refreshfalse)). A failing precondition or postcondition fails the plan; failing `checks` print `Warning: check 'NAME': ...` and, with `--json`, a `warnings` list (see [Conditions](stacks.md#preconditions-postconditions-and-checks)). |
| `dam plan <stack.dcf> --state-file SNAPSHOT [--refresh=false] [--out plan.json] [--json]` | Plan against a redacted state snapshot written by `dam state pull --redact`, for jobs without backend credentials (pull requests). Implies `--refresh=false`; contacts no backend, provider or secret source (every `${secret.*}` is unknown) and writes nothing to `.dam/`. Values the snapshot redacted never show as a diff. The output says it is a snapshot plan from serial N; `dam apply` refuses its saved file (format `dam-plan/v2+snapshot`). See [State](state.md#plans-in-pull-requests-redacted-state-snapshots). |
| `dam apply <stack.dcf\|plan.json> [--target ADDR] [--replace ADDR] [--policy p.dcf]` | Provision and repair resources in topological DAG order (or apply an exact saved `plan.json` with drift verification). With `--policy`, change rules check the plan apply is about to run; nothing changes when one denies (exit 3). Preconditions are checked before each resource is changed and postconditions after it (a failure stops the apply; the object stays in state); `checks` warn after the apply. |
| `dam refresh <stack.dcf>` | Query live providers to update state and report drift. |
| `dam destroy <stack.dcf> [--target ADDR] [--var k=v] [--vars-file f.dcf] [--policy p.dcf]` | Tear down this stack's resources, dependents first (honoring `prevent_destroy`). The inputs let destroy expand `count`/`for_each` for ordering. With `--policy`, change rules (`destroy`, `teardown_stacks`) see every destroy first; one deny destroys nothing (exit 3). |
| `dam test [PATH...] [--filter TEXT] [--var k=v] [--vars-file f.dcf] [--allow-real] [--json]` | Run `*.test.dcf` files (a directory: its own and its `tests/`; default `.`): each file's runs plan or apply its stack against a throwaway state, with providers mocked as the file says, check their assertions, and destroy what they applied. `--filter` keeps the files whose path contains TEXT. An apply run that would reach a provider that is not mocked is refused unless `--allow-real` (or `allow_real = true` in the file). A failed cleanup keeps the state and prints the `dam destroy` command that finishes it. Exit 1 when a run fails, a file can't run or clean up, or no file is found. See [Testing stacks](testing.md). |
| `dam policy check <stack.dcf> --policy p.dcf [--plan plan.json] [--state PATH] [--json]` | Evaluate Policy-as-Code rules: static rules on the stack, change rules (destroy/replace guards) on a saved plan. Change rules with `when` read the props stored in the stack's state (or `--state`). Exit 3 when a rule denies. See [Policy as Code and the cost gate](policy.md). |
| `dam cost <stack.dcf>... --prices prices.dcf [--plan plan.json] [--ceiling N\|--ceiling CLOUD=N\|--approved approved.dcf [--phase NAME]] [--max-ceiling N] [--json]` | Price the stack's current (state) and planned resources per cloud; exit 1 when a planned total is over its ceiling or approved value, or a priced kind has no price for its value. `--phase NAME` enforces the approved file's phase `NAME` (`phases { NAME { ... } }`) instead of its top level. `--max-ceiling N` also fails when the approval itself (the `ceiling`, else the active clouds' sum) is above N. Needs no secrets: `${secret.*}` values are placeholders here. |
| `dam output [name] [--stack NAME] [--dcf] [--state-file SNAPSHOT]` | Print stack outputs (or valid `.dcf` consumable by `desk`); every stack's outputs in the state file unless `--stack` picks one (a stack the state does not record is an error). An output naming a switched-off resource or data source prints as `# NAME: absent (...)`; `--dcf` leaves its key out and writes a `//` comment instead (see [Stacks](stacks.md#switched-off-resources-and-outputs)). With `--state-file`, reads a redacted snapshot instead of state (redacted outputs read `<redacted>`), to feed another stack's snapshot plan. |

## Projects

A project (`project.dcf`) runs several stacks as one, in the order their `${stack.<key>.<output>}`
references and `after` lists give; see [Projects](projects.md). Every command takes stack keys
to work on a subset, `--project FILE` (default `project.dcf`), `--var [KEY:]name=value` and
`--vars-file F` (after the project's `vars_files`).

| Command | Description |
| --- | --- |
| `dam project validate [KEY...]` | Validate every stack (stack references from `mock_outputs`), the references between them and the order; a cycle, an unknown stack or output fail. |
| `dam project graph [--dot]` | The stacks in run order, with what each reads from which. |
| `dam project policy [KEY...] [--policy p.dcf] [--json]` | `dam policy check` on every stack with the project's `policy` files. Exit 3 on a denial. |
| `dam project cost [KEY...] [--approved F\|--ceiling N] [--phase NAME] [--max-ceiling N] [--json]` | The cost gate (`dam cost`) over the enabled stacks with the project's `cost` block (`--phase` replaces `cost.phase` for the run). |
| `dam project plan [KEY...] [--out DIR] [--detailed-exitcode] [--refresh=false] [--lock-test]` | The cost gate, then `dam plan --policy` per stack with upstream outputs read from state; `--out` saves `DIR/<key>.plan.json`. Prints `==> KEY: no changes\|changes\|DENIED\|FAILED\|skipped (...)` per stack. |
| `dam project plan --state-dir DIR [--detailed-exitcode]` | Plan every stack against the redacted snapshots and vars in `DIR` (`dam project state pull --redact`), contacting no backend, provider or secret source. |
| `dam project apply [KEY...] [--plans DIR] [--lock-test]` | The cost gate, then `dam apply --policy` per stack in order; `--plans` applies the saved plans of `plan --out`, refusing one whose upstream outputs changed since. |
| `dam project destroy [KEY...] [--lock-test]` | `dam destroy --policy` per stack in reverse order; refuses to strand a stack that still reads one being destroyed. |
| `dam project output [KEY...] [--dcf] [--state-dir DIR]` | Every stack's outputs; `--dcf` as `stack.KEY.OUTPUT = value`, a vars file for single-stack commands. |
| `dam project state pull [KEY...] [--redact --out DIR]` | Pull each stack's remote state to its local copy, or (`--redact`) write `DIR/<key>.snapshot.json` and the redacted shared vars `DIR/vars.dcf`. |
| `dam project state lock-test` | `dam state lock-test` once per S3 endpoint and bucket of the project's stacks. |

## State, Workspaces, Imports, Secrets & Plugins

| Command | Description |
| --- | --- |
| `dam state list\|show\|mv\|rm\|force-unlock [args]` | Inspect, rename/refactor (`mv`), or drop state entries; release a stale lock. |
| `dam state pull <stack.dcf> [--out FILE\|-]` | Copy the stack's remote state (S3 `state` block, or `--pg-url`) to FILE (default: the local state copy), or to stdout with `--out -`. |
| `dam state lock-test <stack.dcf> [--backend-config KEY=VALUE]` | Check that the stack's S3 state endpoint honours `If-None-Match: *` (the lock dam relies on): a conditional `PUT` of a temporary key must succeed, a second one must get `412`, and the key is deleted afterwards. The backend settings and credentials are resolved as for `plan`/`apply` (`--backend-config`, `DAM_STATE_S3_*`, `${secret.*}` in the `state` block). Prints each step; exit 0 when it passes, 1 when it fails (the endpoint ignored the header, or answered an error), 2 for a stack without an S3 `state` block. See [State](state.md#checking-the-lock-dam-state-lock-test). |
| `dam state pull <stack.dcf> --redact --out FILE\|- [--no-provider-info]` | Write a redacted snapshot of the stack's state (remote, or the local file for a stack without a remote backend) for `dam plan --state-file`: every sensitive value (sensitive keys, `sensitive = [...]` props, provider credential props, the state's secrets and the values behind masked props and ephemeral outputs, wherever a copy appears) reads `<redacted>`; the secrets table and rollback snapshots are left out. The header records stack, workspace, serial, lineage and a digest. Starts the stack's providers to read their credential props (`GET /info`) unless `--no-provider-info`. See [State](state.md#plans-in-pull-requests-redacted-state-snapshots). |
| `dam state push <stack.dcf> FILE [--force]` | Upload a state file to the stack's remote backend, with the remote lock held. Refused (unless `--force`) when the remote holds a run the file lacks: a newer or unrelated history. |
| `dam workspace show\|list\|new\|select\|delete [name]` | Isolate state cleanly per environment workspace (`default`, `staging`, `prod`). |
| `dam import <stack.dcf> <addr> <provider_id>` | Adopt an existing live resource into Dam state. |
| `dam convert <dir\|file.tf...> [--out stack.dcf] [--force] [--allow-partial]` | Convert an OpenTofu/Terraform configuration into a stack (to stdout without `--out`). Local modules become `<name>.dcf` beside `--out`, which they need. Notes and every construct dam has no form for go to stderr as `file:line: note: ...` / `file:line: unsupported: ...`; the unsupported ones are also `// dam convert: unsupported ...` comments in the stack, and make the exit status 1 unless `--allow-partial`. An existing output file needs `--force`. See [Migrating](migrating.md#converting-a-configuration). |
| `dam state import-tfstate <stack.dcf> <terraform.tfstate> [--dry-run]` | Adopt every managed object of an OpenTofu/Terraform state (format version 4) into dam's state without creating or changing anything, matched by address the way `dam convert` names resources; data sources are skipped. Prints one line per object (`adopted`, `would adopt` with `--dry-run`, `skipped`, `failed`, and `missing` for a stack resource the tfstate lacks); exit 1 when one failed. Takes `--var`, `--vars-file`, `--state` and `--pg-url`. See [Migrating](migrating.md#adopting-existing-state). |
| `dam history` | Show recent apply/refresh/destroy runs. |
| `dam rollback [id] [--list]` | List or restore automatic pre-apply/pre-destroy state snapshots (a restore replaces only the snapshot's stack's resources and outputs). |
| `dam secret set\|get\|list\|rm ...` | Manage AEAD-encrypted stack secrets (or inject via `dial run` / `--secrets-file`). |
| `dam plugin init <name> [dir]` | Scaffold a compilable pure-Dyn HTTP provider plugin. |
| `dam schemas [DIR]` | Reinstall `~/.dam/schemas` (or `DIR`) and register `$dam` in `~/.config/dcf/prefixes.dcf`. |
| `dam completions <bash\|zsh\|fish>` | Print a shell tab-completion script (`eval "$(dam completions bash)"`). |
| `dam self-update [VERSION] [--check] [--force]` | Upgrade `dam` and its providers to the latest signed release. |
| `dam version` (`--version`, `-V`) | Print the installed `dam` version. |

## Common Flags

- `--state PATH` — Override state SQLite database path.
- `--state-file SNAPSHOT` — `dam plan` and `dam output` only: read a redacted snapshot (`dam state pull --redact`) instead of state, with no backend access. Every other command refuses it.
- `--pg-url URL` — Sync state to PostgreSQL with exclusive advisory locking. TLS follows libpq: `sslmode` defaults to `PGSSLMODE`, else `prefer`, and the CA file is `PGSSLROOTCERT`, else `~/.postgresql/root.crt` (see [State](state.md#team-remote-state--locking-s3---pg-url--workspaces)).
- `--var key=val` — Override a typed stack input (repeatable). `--var stack.KEY.OUTPUT=val` sets a stack reference (`${stack.KEY.OUTPUT}`, see [Projects](projects.md)). Lists and maps use DCF syntax: `--var 'zones=[a, b]'`, `--var 'tags={ team = web }'`. `--var STACK:key=val` applies only to the stack named `STACK` (other stacks ignore it). With several stacks, `dam cost` gives an unscoped `--var` to each stack that declares that input, and fails when none does.
- `--vars-file path.dcf` — Load input overrides from a DCF file (repeatable: a key in a later file overrides the same key in an earlier one; `--var` overrides both). Keys a stack does not declare are ignored.
- `--target ADDR` / `--replace ADDR` — Scope plan/apply/destroy or force replacement (repeatable). Unknown addresses are errors.
- `--policy p.dcf` — Policy file for `policy check`, `plan`, `apply` and `import` (repeatable; `DAM_POLICY_FILE` adds one). `--policy-json` prints the plan/apply policy report as JSON.
- `--project FILE` — Single-stack commands: the project the stack belongs to, for its named input types and state block. Without it, dam looks for the nearest `project.dcf` above the stack file (up to the repository root) that lists the stack (see [Projects](projects.md#how-a-stack-finds-its-project)).
- `--backend-config KEY=VALUE` — Override the S3 state backend's `endpoint`, `bucket`, `region` or `key` (repeatable). Precedence: this flag, then `DAM_STATE_S3_ENDPOINT|BUCKET|REGION|KEY`, then the stack's `state` block. Credentials are not accepted here (see [State](state.md#backend-settings-from-outside-the-stack)).
- `--allow-other-stacks` — Treat state rows recorded by other stacks in the same state file as this stack's (see [State](state.md)).
