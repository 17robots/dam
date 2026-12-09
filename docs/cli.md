# CLI Reference

## Core Workflow

| Command | Description |
| --- | --- |
| `dam init [infra.dcf] [--cloud podman\|aws\|gcp]` | Scaffold a starter stack (`//@schema $dam/stack`). |
| `dam validate <stack.dcf> [--var k=v] [--vars-file f.dcf]` | Validate DCF schemas, typed inputs, and DAG (rejects cycles). |
| `dam graph <stack.dcf> [--dot]` | Print topological dependency DAG (plain text or Graphviz DOT). |
| `dam plan <stack.dcf> [--out plan.json] [--detailed-exitcode] [--json] [--policy p.dcf] [--refresh=false]` | Detect drift, preview creates/updates/moves/destroys, and optionally save a verified plan file. With `--policy`, static rules run first and change rules check the plan (a denied plan is not saved; exit 3). `--refresh=false` diffs against state alone: no provider reads, no provider credentials, unresolvable secrets unknown; the plan is marked unrefreshed and `dam apply` refuses its saved file (see [Stacks](stacks.md#plans-from-state-alone---refreshfalse)). |
| `dam plan <stack.dcf> --state-file SNAPSHOT [--refresh=false] [--out plan.json] [--json]` | Plan against a redacted state snapshot written by `dam state pull --redact`, for jobs without backend credentials (pull requests). Implies `--refresh=false`; contacts no backend, provider or secret source (every `${secret.*}` is unknown) and writes nothing to `.dam/`. Values the snapshot redacted never show as a diff. The output says it is a snapshot plan from serial N; `dam apply` refuses its saved file (format `dam-plan/v2+snapshot`). See [State](state.md#plans-in-pull-requests-redacted-state-snapshots). |
| `dam apply <stack.dcf\|plan.json> [--target ADDR] [--replace ADDR] [--policy p.dcf]` | Provision and repair resources in topological DAG order (or apply an exact saved `plan.json` with drift verification). With `--policy`, change rules check the plan apply is about to run; nothing changes when one denies (exit 3). |
| `dam refresh <stack.dcf>` | Query live providers to update state and report drift. |
| `dam destroy <stack.dcf> [--target ADDR] [--var k=v] [--vars-file f.dcf] [--policy p.dcf]` | Tear down this stack's resources, dependents first (honoring `prevent_destroy`). The inputs let destroy expand `count`/`for_each` for ordering. With `--policy`, change rules (`destroy`, `teardown_stacks`) see every destroy first; one deny destroys nothing (exit 3). |
| `dam policy check <stack.dcf> --policy p.dcf [--plan plan.json] [--state PATH] [--json]` | Evaluate Policy-as-Code rules: static rules on the stack, change rules (destroy/replace guards) on a saved plan. Change rules with `when` read the props stored in the stack's state (or `--state`). Exit 3 when a rule denies. See [Policy as Code and the cost gate](policy.md). |
| `dam cost <stack.dcf>... --prices prices.dcf [--plan plan.json] [--ceiling N\|--ceiling CLOUD=N\|--approved approved.dcf] [--json]` | Price the stack's current (state) and planned resources per cloud; exit 1 when a planned total is over its ceiling or approved value, or a priced kind has no price for its value. Needs no secrets: `${secret.*}` values are placeholders here. |
| `dam output [name] [--stack NAME] [--dcf] [--state-file SNAPSHOT]` | Print stack outputs (or valid `.dcf` consumable by `desk`); every stack's outputs in the state file unless `--stack` picks one. An output naming a switched-off resource or data source prints as `# NAME: absent (...)`; `--dcf` leaves its key out and writes a `//` comment instead (see [Stacks](stacks.md#switched-off-resources-and-outputs)). With `--state-file`, reads a redacted snapshot instead of state (redacted outputs read `<redacted>`), to feed another stack's snapshot plan. |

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
| `dam history` | Show recent apply/refresh/destroy runs. |
| `dam rollback [id] [--list]` | List or restore automatic pre-apply/pre-destroy state snapshots (a restore replaces only the snapshot's stack's resources and outputs). |
| `dam secret set\|get\|list\|rm ...` | Manage AEAD-encrypted stack secrets (or inject via `dial run` / `--secrets-file`). |
| `dam plugin init <name> [dir]` | Scaffold a compilable pure-Dyn HTTP provider plugin. |
| `dam schemas` | Reinstall `~/.dam/schemas` and register `$dam` in `~/.config/dcf/prefixes.dcf`. |

## Common Flags

- `--state PATH` — Override state SQLite database path.
- `--state-file SNAPSHOT` — `dam plan` and `dam output` only: read a redacted snapshot (`dam state pull --redact`) instead of state, with no backend access. Every other command refuses it.
- `--pg-url URL` — Sync state to PostgreSQL with exclusive advisory locking.
- `--var key=val` — Override a typed stack input (repeatable). Lists and maps use DCF syntax: `--var 'zones=[a, b]'`, `--var 'tags={ team = web }'`. `--var STACK:key=val` applies only to the stack named `STACK` (other stacks ignore it). With several stacks, `dam cost` gives an unscoped `--var` to each stack that declares that input, and fails when none does.
- `--vars-file path.dcf` — Load input overrides from a DCF file (repeatable: a key in a later file overrides the same key in an earlier one; `--var` overrides both). Keys a stack does not declare are ignored.
- `--target ADDR` / `--replace ADDR` — Scope plan/apply/destroy or force replacement (repeatable). Unknown addresses are errors.
- `--policy p.dcf` — Policy file for `policy check`, `plan`, `apply` and `import` (repeatable; `DAM_POLICY_FILE` adds one). `--policy-json` prints the plan/apply policy report as JSON.
- `--backend-config KEY=VALUE` — Override the S3 state backend's `endpoint`, `bucket`, `region` or `key` (repeatable). Precedence: this flag, then `DAM_STATE_S3_ENDPOINT|BUCKET|REGION|KEY`, then the stack's `state` block. Credentials are not accepted here (see [State](state.md#backend-settings-from-outside-the-stack)).
- `--allow-other-stacks` — Treat state rows recorded by other stacks in the same state file as this stack's (see [State](state.md)).
