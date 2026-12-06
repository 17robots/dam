# CLI Reference

## Core Workflow

| Command | Description |
| --- | --- |
| `dam init [infra.dcf] [--cloud podman\|aws\|gcp]` | Scaffold a starter stack (`//@schema $dam/stack`). |
| `dam validate <stack.dcf> [--var k=v] [--vars-file f.dcf]` | Validate DCF schemas, typed inputs, and DAG (rejects cycles). |
| `dam graph <stack.dcf> [--dot]` | Print topological dependency DAG (plain text or Graphviz DOT). |
| `dam plan <stack.dcf> [--detailed-exitcode] [--json]` | Detect drift and preview creates/updates/destroys (`--detailed-exitcode`: `0` clean, `2` changes, `1` error). |
| `dam apply <stack.dcf> [--target ADDR] [--replace ADDR]` | Provision and repair resources in topological DAG order. |
| `dam refresh <stack.dcf>` | Query live providers to update state and report drift. |
| `dam destroy <stack.dcf> [--target ADDR]` | Tear down resources in reverse DAG order (honoring `prevent_destroy`). |
| `dam output [name] [--dcf]` | Print stack outputs (or valid `.dcf` consumable by `desk`). |

## State, Imports, Secrets & Plugins

| Command | Description |
| --- | --- |
| `dam state list\|show\|mv\|rm [args]` | Inspect, rename/refactor (`mv`), or drop state entries. |
| `dam import <stack.dcf> <addr> <provider_id>` | Adopt an existing live resource into Dam state. |
| `dam history` | Show recent apply/refresh/destroy runs. |
| `dam secret set\|get\|list\|rm ...` | Manage AEAD-encrypted stack secrets. |
| `dam plugin init <name> [dir]` | Scaffold a compilable pure-Dyn HTTP provider plugin. |
| `dam schemas` | Reinstall `~/.dam/schemas` and register `$dam` in `~/.config/dcf/prefixes.dcf`. |

## Common Flags

- `--state PATH` — Override state SQLite database path.
- `--pg-url URL` — Sync state to PostgreSQL with exclusive advisory locking.
- `--var key=val` — Override a typed stack input (repeatable).
- `--vars-file path.dcf` — Load input overrides from a DCF file.
- `--target ADDR` / `--replace ADDR` — Scope plan/apply/destroy or force replacement (repeatable).
