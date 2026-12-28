# dam

**DCF-native Infrastructure as Code engine** written in pure [Dyn](https://github.com/17robots/dyn).

Fast native binary + pure-Dyn provider plugins (`podman`, `aws`, `gcp`, `do` (DigitalOcean), `cloudflare`, `ssh`, and `dam-operator-bridge`) with typed inputs, parallel DAG waves, colored attribute-level plan diffs (`--json` for CI), external drift detection & repair, AEAD-encrypted secrets, resource `import`, shared PostgreSQL remote state locking, and full `dcf lsp` autocomplete.

> Works **100% standalone** as a Terraform replacement — and integrates cleanly with [`desk`](https://github.com/17robots/desk) via `local.template_dcf` or `dam-operator-bridge` whenever you want both. See [`starter-stack`](https://github.com/17robots/starter-stack) for a 7-stage progressive walkthrough (including AWS + Cloudflare + SSH).

---

## Highlights

- **Typed Per-Kind DCF Stacks + `dcf lsp`:** Discriminated table union schemas across 11 providers (60+ typed resource kinds + `GenericResource` fallback), dynamic `dam-provider-* --schema` PATH discovery via `dam schemas`, `locals`, rich `for_each`, wildcard `${ref.x[*].attr}` splats, parameterized `modules { ... }` (local, or from git and sha256-pinned archives via `dam modules get` and `dam.lock`), and static `${ref.<res>.<attr>}` output validation.
- **Auto-Launched Provider Plugins:** Any `dam-provider-<name>` binary on `PATH` is auto-discovered and managed cleanly (or explicitly pinned in `providers { ... }`).
- **Parallel DAG Engine & CI Drift Detection:** Level-by-level Kahn topological waves execute independent creates/updates/destroys concurrently with property-level `+`/`~`/`-` plan diffs, saved verified plans (`--out plan.json`), and read-only `dam drift --json` (exit `2` on drift).
- **Real Cloud, Image & Workload Providers (Pure Dyn):**
  - **`dam-provider-aws`** (pure-Dyn **AWS Signature V4**, real in-place updates): `aws.vpc`, `aws.subnet`, `aws.security_group`, `aws.internet_gateway`, `aws.nat_gateway`, `aws.route_table`, `aws.iam_role`, `aws.iam_role_policy`, `aws.ecr_repository`, `aws.alb`, `aws.s3_bucket`, `aws.ec2_instance` (with `cloud-init`), `aws.rds_instance`, `aws.route53_record`, and `data` `aws.ami`.
  - **`dam-provider-gcp`** (in-place PATCH / `setLabels`): `gcp.network`, `gcp.firewall`, `gcp.storage_bucket`, `gcp.compute_instance`, `gcp.sql_instance`.
  - **`dam-provider-do`** (DigitalOcean API + Spaces SigV4, in-place updates with gated resize): `do.project`, `do.project_resources`, `do.vpc`, `do.tag`, `do.firewall`, `do.droplet`, `do.reserved_ip`, `do.reserved_ip_assignment`, `do.spaces_bucket`, `do.spaces_key`, and `data` `do.ssh_key`.
  - **`dam-provider-cloudflare`** (in-place PUT): `cloudflare.dns_record`, `cloudflare.r2_bucket`.
  - **`dam-provider-draw`** (`draw.image`), **`dam-provider-desk`** (`desk.apply`, `desk.secret`), **`dam-provider-deck`** (`deck.server`, `deck.worker`, `deck.stack`), **`dam-provider-podman`** (`podman.*`), **`dam-provider-ssh`** (`ssh.exec`, `ssh.desk_agent`), and **`dam-operator-bridge`**.
- **Projects:** one `project.dcf` runs several stacks in dependency order (`dam project plan|apply|destroy|cost`), each reading the others' outputs as `${stack.<key>.<output>}` from their state, with one cost gate over all of them (named spend phases in one approved file), one shared state backend with a key per stack, named input types shared by every stack, and credential-free pull request plans from redacted snapshots (`dam project plan --state-dir`).
- **Terraform / OpenTofu Provider Bridge (`dam-provider-tf`)**: any Terraform/OpenTofu Registry provider as `kind = tf.<resource_type>` (resources and data sources), planned by tofu itself (replacements, drift, sensitive attributes as encrypted ephemeral outputs, `dam import` by import id), its tofu state kept encrypted in dam's state, with typed DCF schemas from `dam tf-schema <provider>`; see [Providers](docs/providers.md#terraform--opentofu-providers-dam-provider-tf).
- **Preconditions, postconditions and checks:** `lifecycle { precondition, postcondition }` on resources and data sources (`${self.ATTR}` in a postcondition), preconditions on outputs, and stack-wide `checks` that only warn, written with the predicates of input validation (no expression language); plan fails on what it can already tell, apply on the rest; see [Conditions](docs/stacks.md#preconditions-postconditions-and-checks).
- **Migrating from OpenTofu / Terraform (`dam convert`, `dam state import-tfstate`):** HCL becomes a typed stack (registry providers through the tf bridge, local modules converted beside it), everything dam can't express is reported with its file and line, and a tofu state is adopted so the next `dam plan` changes nothing; see [Migrating](docs/migrating.md#from-terraform--opentofu).
- **Policy as Code and the cost gate (`dam policy check`, `--policy`, `dam cost`)**: deny/warn guardrails on props and planned changes, enforced by `dam plan` / `dam apply`, and per-cloud spend approvals.
- **Automation API**: every command can print one versioned JSON result (`--output json`, schema `dam.result/v1`) and stream JSON events (`--events jsonl`, `dam.event/v1`) with stable exit codes, so programs drive dam as Pulumi's Automation API drives Pulumi; thin clients for Go, TypeScript and Python are in [`sdk/`](sdk/). See [Automation API](docs/automation.md).
- **Stack tests (`dam test`)**: `*.test.dcf` files plan and apply a stack against a throwaway state and check its outputs, attributes and planned actions with the predicates of input validation, with providers mocked in-process (no account, network or plugin) and resources or data sources given fixed outputs; an apply that would reach a real provider needs `--allow-real`; see [Testing stacks](docs/testing.md).
- **External KMS envelope encryption (`DAM_KMS_KEY`)**: HashiCorp Vault Transit, AWS KMS and GCP Cloud KMS, with `dam secret rewrap`.
- **Team-Ready Encrypted Remote State & Adoption:** Local SQLite state with workspaces, **S3/R2/MinIO remote state** with conditional `If-None-Match: *` locking + **client-side ChaCha20-Poly1305 AEAD encryption** (`state.encrypt = true` / `DAM_STATE_KEY`), `dam state force-unlock`, PostgreSQL remote state (`--pg-url`; TLS when the server offers it and certificate checks as libpq: `sslmode`, `PGSSLMODE`, `PGSSLROOTCERT` or `~/.postgresql/root.crt`), declarative `moved` blocks, and **`dam import --generate`** emitting ready-to-paste typed DCF.

---

## Install

```bash
# Homebrew (macOS Apple Silicon & Linux)
brew tap 17robots/tap && brew install dam

# Or mise (pinned & SLSA-attested)
mise use -g github:17robots/dam@latest

# Or verified one-shot installer (no brew or mise required)
curl -fsSL https://17robots.github.io/install.sh | sh -s -- dam
```

## Quickstart

### 5-Line Bare-Minimum Quickstart

Zero cloud accounts or plugins needed — write `stack.dcf`:

```dcf
//@schema $dam/stack
name = hello
resources {
  hello { kind = local.file, path = "./hello.txt", content = "hello from dam\n" }
}
```

Plan, apply, and tear down with an exact saved destroy plan:

```bash
dam plan stack.dcf --out plan.json && dam apply plan.json
dam plan stack.dcf --destroy --out destroy.plan && dam apply destroy.plan
```

### Full Workflow

```bash
# Register $dam schemas for dcf lsp autocomplete
dam schemas

# Check dam version, provider plugins, $dam schema prefix, Dial config, and tools
dam doctor                 # or: dam doctor --json

# Upgrade later to the newest release (signature and SHA-256 verified; mise/brew use their managers)
dam self-update            # or: dam self-update --check, dam self-update 1.2.3

# Scaffold a starter stack (podman | aws | gcp)
dam init infra.dcf --cloud podman
# or: dam init aws-infra.dcf --cloud aws

# Validate, inspect parallel DAG, plan, apply & inspect outputs
dam validate infra.dcf
dam graph infra.dcf
dam plan infra.dcf          # or: dam plan infra.dcf --json
dam apply infra.dcf
dam output --dcf

# Adopt an existing cloud/Podman resource without recreating it
dam import infra.dcf app_net existing_net_name

# Team / CI shared state with PostgreSQL advisory locking
dam apply infra.dcf --pg-url postgres://user:pass@host:5432/damstate

# Clean reverse-DAG teardown
dam destroy infra.dcf
```

---

## Documentation

- [Getting started](docs/getting-started.md) (install: `curl -fsSL https://raw.githubusercontent.com/17robots/dam/main/scripts/install.sh | bash`)
- [Stacks](docs/stacks.md), [Providers](docs/providers.md), [State](docs/state.md), [Projects](docs/projects.md), [Policy and the cost gate](docs/policy.md), [Testing stacks](docs/testing.md)
- [Migrating from Terraform / OpenTofu](docs/migrating.md)
- Reference: [CLI](docs/cli.md), [configuration schema](docs/CONFIG.md), [architecture](ARCHITECTURE.md)

## Verifying a release

Releases from v0.32.2 on publish, beside the archives, `SHA256SUMS.txt`, its Ed25519
signature `SHA256SUMS.txt.minisig`, and GitHub build provenance attestations for every
archive and `SHA256SUMS.txt`.

- `dam self-update` checks the signature against the 17robots release keys built into the
  binary before it trusts `SHA256SUMS.txt`, and refuses a release from v0.32.2 on whose
  signature is missing, does not verify, names another release or comes from an unknown key.
  `scripts/install.sh` does the same with `minisign` or OpenSSL 3; with neither (a stock
  Mac has only LibreSSL, which cannot) it refuses such a release: `brew install minisign`. mise (`github:17robots/dam`) checks the attestations on install.
- By hand, next to the downloaded archive, `SHA256SUMS.txt` and `SHA256SUMS.txt.minisig`:

  ```sh
  minisign -Vm SHA256SUMS.txt -P RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix
  sha256sum -c --ignore-missing SHA256SUMS.txt
  gh attestation verify dam-VERSION-linux-x86_64.tar.gz -R 17robots/dam \
    --signer-workflow 17robots/kit/.github/workflows/release.yml
  ```

The release key is `13081604649E754A`; [kit](https://github.com/17robots/kit#release-signing) holds
the trusted keys and describes the format and key rotation. In an emergency (say, a release
signed by a key this binary does not know yet) `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` skips the
signature check; the archive is still checked against `SHA256SUMS.txt`.

## Development

```bash
deck run check       # Typecheck all Dyn packages (native + aarch64-macos)
deck run vet         # Run Dyn static analyzer (dyn vet)
deck run test        # Validate DCF schemas + run all unit tests
deck run site-check  # Build & validate the static docs site
deck run smoke       # Build + the offline smoke suites (what CI runs)
deck run verify      # Full verification suite (check + vet + test + site-check + smoke)
deck run install     # Build optimized release binaries and install to ~/.local/bin
```

The smoke suites in `scripts/` run the built binaries end to end, each against local
mocks in `tests/` unless noted. Each takes the dam binary as its first argument (default
`build/dam`; the provider plugins are looked up beside it) and shares its setup through
`scripts/lib/common.sh`.

| Suite | Covers |
| --- | --- |
| `smoke.sh` | The core lifecycle: validate, graph, secrets, plan/apply/drift/destroy, outputs, cloud-init user data. Needs only dam and python3; release builds run it. |
| `smoke_engine.sh` | Engine behaviour: provider read failures, replacements and deposed objects, orphans, saved plans, `moved`, import, ephemeral outputs, nested references, `when`, `??`, conditionals, input validation, `--refresh=false`, preconditions, postconditions and checks. |
| `smoke_state.sh` | Workspaces, the S3 backend (push/pull, locking, `lock-test`, `--backend-config`). |
| `smoke_policy.sh` | Policy rules, change rules and the cost gate. |
| `smoke_api.sh` | The machine interface: `--output json` results and `--events jsonl` streams of plan, apply, output, state list, drift, refresh, destroy, policy, cost, test and project commands, all checked against `schemas/api`; masked sensitive values, exit codes, `--events-file` and `--vars-json`. Needs python3. |
| `smoke_interrupt.sh` | Cancelling and the state lock, on local state and the S3 backend (a mock): SIGINT and SIGTERM mid-apply and mid-destroy (exit 130/143, `run_interrupted`, what finished is in state, the lock released, a re-plan shows only the rest), a second signal, SIGKILL and the next run taking over the dead run's lock, a live lock refused, two runs racing, another host's lease (on S3, expired and not; on a local file, refused), a lock from an older release, lease renewal, a holder stopped past its lease and taken over (starts nothing and pushes nothing once resumed), takeovers on an endpoint that ignores If-Match, under clock skew and without a Date header, an endpoint that rejects conditional requests and `DAM_S3_CONDITIONAL=off`, a fenced holder whose slow upload never lands after the takeover, a state that takes longer than the fence to upload, sent in parts, the 5 MiB part floor, S3 errors that are not about conditions, an endpoint whose CompleteMultipartUpload ignores If-Match (one PUT instead), a holder's write that S3 commits late (the taker waits, after a lease expiry or a dead holder on this host, and starts nothing on a state that changed after its pull), a holder killed mid-upload (its body never lands), a push longer than the fence (an error with a lease to set, which then works), the wave check riding out transient HEAD errors and stopping at the fence, the state changed by hand mid-run (the run stops), an upload whose answer was lost, pushed states without the lock row, one result when the command and a forced stop race, exit codes a signal did not cause. Needs python3. |
| `smoke_test_cmd.sh` | `dam test`: the example's tests, failed assertions, mocked providers and overrides that reach no provider, shared state and cleanup, vars precedence, discovery, the guard on real providers, real deletes of real objects, a failed cleanup that keeps its state. |
| `smoke_project.sh` | Projects: order, stack references, cost, saved plans, shared state, named types, phases; redacted snapshots of a stack and of a project (`state pull --redact`, `plan --state-file`, `project plan --state-dir`). |
| `smoke_modules.sh` | Remote module sources from local git repositories and a served archive: `dam modules get` (a tag, a commit, a branch, a subdir module, a nested remote module), plan/apply through them, the checks on every load (not locked, edited, missing, another sha256), `--update`, offline use, refused archives (links, `..`, absolute paths, wrong bytes), and git trees read without the user's git filters (git-lfs) or eol settings. Needs git. |
| `smoke_providers.sh` | The plugin contract (API errors, not-found, deletes, secrets out of curl's argv) and the schemas for `dcf` (`dam schemas`, `dcf check`, `dcf lsp`). Needs dcf. |
| `smoke_aws.sh`, `smoke_digitalocean.sh` | `dam-provider-aws` and `dam-provider-do` against stateful API mocks. |
| `smoke_podman_and_desk.sh` | Real Podman resources handed off to desk (`deck run verify`). |
| `smoke_tools.sh` | dial, door, desk and draw resources and tool versions (`deck run smoke-tools`; downloads releases). |
| `smoke_door_connectors.sh` | door connectors and TLS against a real door (`deck run smoke-door`). |
| `smoke_pg.sh` | PostgreSQL remote state (`--pg-url`: a percent-encoded password, each `sslmode` and the libpq defaults (`prefer`, `PGSSLMODE`, `~/.postgresql/root.crt`) against a TLS-only server with a private CA; the lock after SIGINT and SIGKILL, a live run, a stuck session, a run whose session the server ends, a 16 MB state pulled over a slowed link while the heartbeat runs) in throwaway postgres:16 podman containers (`deck run smoke-pg`; CI runs it). Needs podman and openssl. |
| `smoke_tf.sh` | `dam-provider-tf` with the hashicorp/random, null, tls, local and time providers run by OpenTofu: import, create, no-change plans (also without the bridge's work directories), in-place updates, replacements, drift, data sources, sensitive values, nested blocks, lists, sets and maps, provider configuration, destroy (`deck run smoke-tf`; CI runs it). Needs tofu or terraform, openssl and the registry. |
| `smoke_convert.sh` | `dam convert` against golden stacks (a round-trip configuration and one full of what dam can't express, every item reported with its file and line), then the OpenTofu round trip: tofu applies the configuration (count, for_each, a local module, data sources, sensitive values, nested blocks, pre/postconditions and a check), `dam state import-tfstate` adopts all of it, `dam plan --detailed-exitcode` has nothing to change (and a converted precondition still fails a plan), a state with `registry.terraform.io` providers too, and `dam destroy` (`deck run smoke-convert`; CI runs it; `deck run smoke` runs the offline part). Needs tofu or terraform and the registry for the round trip. |
| `smoke_ssh.sh` | Remote SSH/systemd hosts in a throwaway podman container (`deck run smoke-ssh`). |
