# CLI Reference

## Core Workflow

| Command | Description |
| --- | --- |
| `dam init [infra.dcf] [--cloud podman\|aws\|gcp]` | Scaffold a starter stack (`//@schema $dam/stack`). |
| `dam validate <stack.dcf> [--var k=v] [--vars-file f.dcf]` | Validate DCF schemas, typed inputs, and DAG (rejects cycles). |
| `dam graph <stack.dcf> [--dot]` | Print topological dependency DAG (plain text or Graphviz DOT). |
| `dam plan <stack.dcf> [--out plan.json] [--detailed-exitcode] [--json]` | Detect drift, preview creates/updates/moves/destroys, and optionally save a verified plan file. |
| `dam apply <stack.dcf\|plan.json> [--target ADDR] [--replace ADDR]` | Provision and repair resources in topological DAG order (or apply an exact saved `plan.json` with drift verification). |
| `dam refresh <stack.dcf>` | Query live providers to update state and report drift. |
| `dam destroy <stack.dcf> [--target ADDR] [--var k=v] [--vars-file f.dcf]` | Tear down this stack's resources, dependents first (honoring `prevent_destroy`). The inputs let destroy expand `count`/`for_each` for ordering. |
| `dam output [name] [--stack NAME] [--dcf]` | Print stack outputs (or valid `.dcf` consumable by `desk`); every stack's outputs in the state file unless `--stack` picks one. |

## State, Workspaces, Imports, Secrets & Plugins

| Command | Description |
| --- | --- |
| `dam state list\|show\|mv\|rm\|pull\|push [args]` | Inspect, rename/refactor (`mv`), sync, or drop state entries. |
| `dam workspace show\|list\|new\|select\|delete [name]` | Isolate state cleanly per environment workspace (`default`, `staging`, `prod`). |
| `dam import <stack.dcf> <addr> <provider_id>` | Adopt an existing live resource into Dam state. |
| `dam history` | Show recent apply/refresh/destroy runs. |
| `dam rollback [id] [--list]` | List or restore automatic pre-apply/pre-destroy state snapshots (a restore replaces only the snapshot's stack's resources and outputs). |
| `dam secret set\|get\|list\|rm ...` | Manage AEAD-encrypted stack secrets (or inject via `dial run` / `--secrets-file`). |
| `dam plugin init <name> [dir]` | Scaffold a compilable pure-Dyn HTTP provider plugin. |
| `dam schemas` | Reinstall `~/.dam/schemas` and register `$dam` in `~/.config/dcf/prefixes.dcf`. |

## Common Flags

- `--state PATH` — Override state SQLite database path.
- `--pg-url URL` — Sync state to PostgreSQL with exclusive advisory locking.
- `--var key=val` — Override a typed stack input (repeatable).
- `--vars-file path.dcf` — Load input overrides from a DCF file.
- `--target ADDR` / `--replace ADDR` — Scope plan/apply/destroy or force replacement (repeatable). Unknown addresses are errors.
- `--allow-other-stacks` — Treat state rows recorded by other stacks in the same state file as this stack's (see [State](state.md)).
