# dam

**DCF-native Infrastructure as Code engine** written in pure [Dyn](https://github.com/17robots/dyn).

Fast native binary + pure-Dyn provider plugins (`podman`, `aws`, `gcp`, `cloudflare`, `ssh`, and `dam-operator-bridge`) with typed inputs, parallel DAG waves, colored attribute-level plan diffs (`--json` for CI), external drift detection & repair, AEAD-encrypted secrets, resource `import`, shared PostgreSQL remote state locking, and full `dcf lsp` autocomplete.

> Works **100% standalone** as a Terraform replacement — and integrates cleanly with [`desk`](../desk) via `local.template_dcf` or `dam-operator-bridge` whenever you want both.

---

## Highlights

- **Typed DCF Stacks + `dcf lsp`:** Embedded `.schema.dcf` validation, static `${ref.<res>.<attr>}` output validation at `dam validate`, and provider schemas installed via `dam schemas` for live editor autocomplete.
- **Auto-Launched Provider Plugins (`kind = plugin`):** Declare `{ kind = plugin, name = aws, binary = "dam-provider-aws" }` and `dam` manages the plugin lifecycle automatically.
- **Parallel DAG Engine:** Level-by-level Kahn topological waves execute independent creates/destroys concurrently across POSIX threads.
- **Real Cloud & Container Providers (Pure Dyn):**
  - **`dam-provider-aws`** (pure-Dyn **AWS Signature V4**): `aws.s3_bucket`, `aws.ec2_instance` (with `cloud-init`), `aws.rds_instance`, `aws.route53_record`.
  - **`dam-provider-gcp`**: `gcp.storage_bucket`, `gcp.compute_instance` (with `startup-script`), `gcp.sql_instance`.
  - **`dam-provider-podman`**: `podman.network`, `podman.volume`, `podman.image` (recursive SHA-256 context hashing + `push = true`), `podman.container`.
  - **`dam-provider-cloudflare`** (`cloudflare.dns_record`) & **`dam-provider-ssh`** (`ssh.exec`, `ssh.desk_agent`).
  - **`dam-operator-bridge`**: Exposes any `dam` provider as a Crossplane-style `desk` CRD operator.
- **Team-Ready State & Adoption:** Local SQLite state with git-style upward discovery, optional shared **PostgreSQL remote state + advisory locking** (`--pg-url`), and **`dam import`** to adopt existing live resources without recreation.

---

## Quickstart

```bash
# Build & install dam + all 6 plugins to ~/.local/bin (+ install schemas for dcf lsp)
just install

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

- **Configuration & Provider Reference:** [docs/CONFIG.md](docs/CONFIG.md)
- **Architecture:** [ARCHITECTURE.md](ARCHITECTURE.md)

## Development

```bash
just check    # Typecheck all Dyn packages
just test     # Validate DCF schemas + run all unit tests
just verify   # Build + live smoke + Podman/desk E2E integration suite
just install  # Build optimized release binaries and install to ~/.local/bin
```
