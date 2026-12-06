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
```

## Team Remote State & Locking (`--pg-url`)

Share state safely across laptops and CI runners with PostgreSQL advisory locking:

```bash
dam apply infra/prod.dcf --pg-url "$DAM_PG_URL"
```

Dam acquires an exclusive Postgres advisory lock for the stack name, pulls the latest state snapshot, runs the plan/apply/destroy, pushes the updated state transactionally, and releases the lock.

## AEAD-Encrypted Secrets

Store sensitive values encrypted at rest inside the state store and reference them via `${secret.<name>}`:

```bash
dam secret set db_master_password "s3cr3t-value" --state .dam/prod.db
dam secret list --state .dam/prod.db
dam secret get db_master_password --state .dam/prod.db
dam secret rm db_master_password --state .dam/prod.db
```

Secrets are decrypted only in memory when dispatching provider requests and are never emitted in plaintext by `dam plan` or stored unencrypted in state snapshots.

## Importing Existing Resources & Drift Repair

Adopt pre-existing cloud or local resources into Dam state without recreating them:

```bash
dam import infra/prod.dcf uploads acme-pulse-prod-uploads
```

Detect out-of-band external changes at any time with `dam refresh infra/prod.dcf` or `dam plan infra/prod.dcf`, then repair drift with `dam apply infra/prod.dcf`.
