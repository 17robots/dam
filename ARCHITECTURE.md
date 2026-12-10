# Dam Architecture

`dam` is a pure-Dyn, single-binary Infrastructure as Code engine designed to compose cleanly alongside `desk` via shared DCF schemas:

1. **Schema & Stack Loader (`schemas/`, `core/spec.dyn`)**
   - Canonical `.schema.dcf` schemas (`input`, `provider`, `resource`, `stack`) are embedded via `schemas/embed.dyn`.
   - Environments compose via DCF `use` / `extend` (e.g. `prod_stack.dcf` extending `local_stack.dcf`) plus typed `--vars-file` DCF overlays.
   - `core/include.dyn` replaces `${file('p')}`, `${template('p')}` and `${locals.NAME}` while the stack loads. The loader tags each DCF file's include tokens with the file's index, so a path resolves relative to the file that holds it, and reads are confined to the project root (the nearest directory with `.git`/`.jj`), with no symbolic links.
2. **Expression & Input Engine (`core/expr.dyn`)**
   - Resolves typed inputs (`CLI --var` > `--vars-file` > stack default) with strict type validation (`string | int | float | bool | duration | size`).
   - Evaluates `${input.*}`, `${ref.<resource>.<attr>}`, and `${secret.*}` across arbitrary nested DCF trees, preserving exact DCF scalar types on single-token expressions and redacting sensitive values in plan/state snapshots.
   - `core/fallback.dyn` resolves `${ref.<resource>.<attr> ?? <fallback>}` chains during expansion, once `when`/`count`/`for_each` have decided what is switched off, so the graph and evaluation only see the chosen operand. `core/cond.dyn` does the same for `${COND ? THEN : ELSE}` once the condition is known, and a whole-value token that resolves to a list (a list input, a `?? []` fallback, a list branch) becomes a typed list. `core/deferred_schema.dyn` holds back schema problems on props whose whole value is a token and checks them against the resolved values (validate, plan, apply).
   - `core/cloud_config.dyn` renders a `{ cloud_config = ..., max_bytes = ... }` prop: it merges the fragments, emits `#cloud-config` YAML (quoting per YAML 1.1) after the tokens resolve, so masked values stay masked, and checks `max_bytes`; with `compress = gzip` it stays readable in plans and state, and `wire_props` gzips it (deterministically) only for the provider call. `core/replace.dyn` checks the per-prop size `limits` and `binary` props providers declare in `GET /info`, counting gzip bytes for a compressed prop.
   - `core/validate.dyn` checks input `validation` predicates (regex, `in`, ranges, CIDR, `distance` between numbers or HH:MM times).
3. **Dependency Graph (`core/graph.dyn`)**
   - Extracts implicit `${ref.<resource>.<attr>}` edges + explicit `depends_on` edges.
   - Validates every reference target statically and runs deterministic Kahn's topological sort (`apply_order` + reverse `destroy_order`) with cycle reporting.
   - Projects (`core/project.dyn`, `core/stackref.dyn`, `cli/project*.dyn`): `project.dcf` names several stacks; `${stack.<key>.<output>}` is rewritten at load time to a hidden input `stack.<key>.<output>`, the references and `after` lists order the stacks (Kahn's again, cycles named), and `dam project ...` runs the single-stack commands per stack with the upstream outputs (from state, redacted snapshots or `mock_outputs`) handed over as vars. `core/input_types.dyn` replaces an input's named `type` (a `types` block of the stack or its project) with the declaration it stands for before the schema check; `core/project_state.dyn` gives a stack without a `state` block the project's, with its key derived per stack, and finds a stack's project from the stack file for single-stack commands.
4. **State Store & Secrets (`core/store.dyn`, `core/crypto.dyn`)**
   - Embedded SQLite (`vendor/sqlite`, WAL mode) with exclusive state locking (`state_lock`), tracked resource props/hashes/outputs, stack outputs, run audit history, and ChaCha20-Poly1305 AEAD-encrypted secrets (`0600` `master.key`).
   - Redacted state snapshots (`core/snapshot.dyn`): `dam state pull --redact` writes the state as a digest-checked JSON document with every sensitive value `<redacted>`; `dam plan --state-file` loads it into an in-memory store and plans with no backend, provider or secret access (never applied). Format v2 also records the data sources' values (redacted, keyed by a hash of their props), which the snapshot plan uses in place of reads; a value it can't use is not compared.
5. **Provider Engine (`core/provider.dyn`)**
   - Built-in `local` provider (`local.dir`, `local.file`, `local.template_dcf`, `local.exec`) with SHA-256 content drift detection.
   - Out-of-process HTTP provider plugin protocol (`kind = http`, `POST /read`, `/create`, `/update`, `/delete`) exchanging JSON `{ address, kind, provider_id, props }` ↔ `{ exists, drifted, provider_id, outputs }`.
6. **Reconciliation Engine (`core/engine.dyn`)**
   - `plan_stack`, `apply_stack`, `refresh_stack`, `destroy_stack` with live provider reads, automatic drift repair, orphan cleanup, and clean `.dcf` output generation.
