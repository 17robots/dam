# dam

**DCF-native Infrastructure as Code engine** written in pure **Dyn**.

`dam` provisions and tracks infrastructure using typed, composable [DCF 0.5](https://17robots.github.io/dcf/) stacks (`use` / `extend` + `.schema.dcf` validation), an automatic dependency DAG, SQLite state locking, live drift detection, and a clean HTTP provider plugin protocol — compiled into a single native binary.

## Features (Phase 1 MVP)

- **DCF-first stacks:** Typed `inputs`, `providers`, `resources`, and `outputs` validated against embedded `schemas/*.schema.dcf`, composable across environments with `use` & `extend`.
- **Typed inputs & interpolation:** Pass inputs via `--vars-file <file.dcf>` or `--var key=value` (validated against `string | int | float | bool | duration | size`), plus `${input.*}`, `${ref.<res>.<attr>}`, and `${secret.*}` resolution.
- **Automatic DAG & reverse-DAG destroy:** Builds the dependency graph from both implicit `${ref.*}` references and explicit `depends_on`, detects cycles statically, applies in deterministic topological order, and destroys in reverse order.
- **SQLite state + locking + drift detection:** Exclusive state lock (`state_lock`), `dam refresh`, live out-of-band drift detection in `dam plan`, and ChaCha20-Poly1305 AEAD-encrypted secrets (`dam secret`) never persisted in plaintext in state.
- **Built-in `local` provider + HTTP provider plugins:**
  - Built-in: `local.dir`, `local.file`, `local.template_dcf`, `local.exec`.
  - Out-of-process HTTP provider plugin protocol (`POST /read`, `/create`, `/update`, `/delete`) for cloud providers (AWS, GCP, Hetzner, Cloudflare, etc.).
- **First-class `desk` handoff:** `dam output --dcf` and `local.template_dcf` emit valid `.dcf` files that [`desk`](/home/mdray/17robots/desk) can import directly via `use`.

## Quick Start

```bash
# Validate schemas & examples
just schemas

# Run unit tests & build ./build/dam
just test
just build

# Inspect the dependency DAG
./build/dam graph examples/local_stack.dcf

# Plan & apply locally
./build/dam plan examples/local_stack.dcf --var env=dev
./build/dam apply examples/local_stack.dcf --var env=dev

# Export outputs as DCF for desk
./build/dam output --dcf

# Destroy cleanly in reverse DAG order
./build/dam destroy examples/local_stack.dcf
```

## CLI Reference

| Command | Description |
| --- | --- |
| `dam validate <stack.dcf>` | Validate DCF schemas, typed inputs, and DAG acyclicity |
| `dam graph <stack.dcf> [--dot]` | Print topological apply order or Graphviz DOT graph |
| `dam plan <stack.dcf>` | Refresh live state, detect drift, and show planned actions |
| `dam apply <stack.dcf>` | Acquire lock and apply resources in topological order |
| `dam refresh <stack.dcf>` | Query providers for live state and update drift status |
| `dam destroy <stack.dcf>` | Destroy all tracked resources in reverse DAG order |
| `dam output [name] [--dcf]` | Display stack outputs (or valid `.dcf` for `desk`) |
| `dam state list\|show\|rm` | Inspect or remove state entries |
| `dam history` | List apply / refresh / destroy run history |
| `dam secret set\|get\|list\|rm` | Manage ChaCha20-Poly1305 encrypted stack secrets |
