# State, Locking & Secrets

Dam tracks every provisioned resource, its provider ID, normalized properties, outputs, and apply history in an ACID SQLite state store — with built-in PostgreSQL remote state sync and exclusive locking for teams.

## Local SQLite State

By default Dam stores state in `.dam/state.db` (or the path declared in `state { path = ".dam/dev.db" }` / `--state PATH`).

Inspect or manipulate state entries directly:

```bash
dam state list
dam state show postgres
dam state mv old_bucket uploads
dam state rm stale_resource
dam history
dam rollback --list
dam rollback            # restore latest automatic pre-apply snapshot
```

Every `dam apply` and `dam destroy` automatically records a lossless pre-change state snapshot inside SQLite (`state_snapshots`) so you can roll back state in one command.

## Team Remote State & Locking (`s3`, `--pg-url`) & Workspaces

Isolate environment states cleanly with workspaces (`default`, `staging`, `prod`):

```bash
dam workspace new staging
dam workspace list
```

Share state safely across laptops and CI runners using either **S3-compatible object storage** (AWS S3, Cloudflare R2, MinIO — pure-Dyn AWS SigV4 with `.lock` concurrency locking) or **PostgreSQL advisory locking**:

```dcf
state {
  driver = s3
  bucket = acme-dam-state
  key = "prod/state.db"
  region = us-east-1
}
```

```bash
dam apply infra/prod.dcf --pg-url "$DAM_PG_URL"
```

Dam acquires an exclusive lock, pulls the latest state snapshot, runs the plan/apply/destroy, pushes the updated state atomically, and releases the lock.

## AEAD-Encrypted Secrets

Store sensitive values encrypted at rest inside the state store and reference them via `${secret.<name>}`:

```bash
dam secret set db_master_password "s3cr3t-value" --state .dam/prod.db
dam secret list --state .dam/prod.db
dam secret get db_master_password --state .dam/prod.db
dam secret rm db_master_password --state .dam/prod.db
```

Secrets are decrypted only in memory when dispatching provider requests and are never emitted in plaintext by `dam plan` or stored unencrypted in state snapshots.

### Ephemeral Outputs & Provider-Agnostic Secret Injection

- **Taint-tracked ephemeral outputs**: Sensitive outputs returned by providers (such as `dial.token`, `dial.pki_cert.key_pem`, or `dial.kv_secret`) are passed to downstream `${ref.<res>.<attr>}` resources in RAM during `dam apply`, and masked as `<ephemeral>` before persisting either the producer or downstream consumer into `.dam/state.db`.
- **Encrypted carry-over**: The real ephemeral values, and the unmasked props of any resource whose state row was redacted, are kept AEAD-encrypted in the secrets table under `dam-internal:` names. Later plans resolve the same values, so consumers show no perpetual diff. Destroy and replace send the real props, so providers can still authenticate. `dam secret list` hides these entries, and `dam state mv` and resource removal keep them in step.
- **What gets redacted**: Only tainted values are masked in state rows: `sensitive = true` inputs, `${secret.*}` references, and ephemeral outputs. A plain literal input such as `token = "abc"` is stored as-is. Declare tokens and passwords as `{ default = "...", sensitive = true }` or use `${secret.*}`.
- **Universal `${secret.*}` resolution**: When a secret isn't in `.dam/state.db`, Dam automatically falls back to `env://`, `file://`, `--secrets-file` (SOPS `.dcf`), `DAM_SECRETS_DIR` / systemd `CREDENTIALS_DIRECTORY`, live `dial` KV, or injected environment variables (`dial run`, `op run`, `doppler run`).

## Importing Existing Resources & Drift Repair

Adopt pre-existing cloud or local resources into Dam state without recreating them:

```bash
dam import infra/prod.dcf uploads acme-pulse-prod-uploads
```

Detect out-of-band external changes at any time with `dam refresh infra/prod.dcf` or `dam plan infra/prod.dcf`, then repair drift with `dam apply infra/prod.dcf`.
