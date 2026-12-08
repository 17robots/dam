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

Each state row also records the stack that last applied it and the addresses it depended on. `dam state list` shows the stack (`stack=`), and `dam state show` shows both. State files written by older releases are upgraded in place the first time this release opens them (two columns are added; older releases can still read the file).

- **Dependency-ordered deletes**: resources that drop out of the stack (including `count`/`for_each` instances that are scaled away) are deleted dependents first, using the recorded edges, and `dam destroy` combines those edges with the stack's expanded graph. Rows from older releases have no edges until the next apply records them; until then `dam destroy` orders them by the stack's graph.
- **Several stacks, one state file**: a stack only plans, applies, refreshes and destroys the rows it recorded. Rows from older releases have no stack recorded: a stack claims the ones it declares on its next apply. If only one stack has ever used the file, its undeclared legacy rows are orphans as before; if other stacks have used it too (per the run history), undeclared legacy rows are left alone, since dam cannot tell whose they are. Rows left alone are counted in a note under the plan. Declaring an address another stack recorded is refused; pass `--allow-other-stacks` to take such rows over (they are then treated as this stack's, so undeclared ones become orphans and are deleted). A separate `--state` per stack is still the clearest layout.
- **Deposed objects**: when a `create_before_destroy` replacement creates the new object but cannot delete the old one, apply fails with the provider's error and keeps the old object as `<address>#deposed-<hash>` (status `deposed`). Later applies retry the delete and `dam destroy` cleans it up.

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

- The state is pushed after every apply and destroy that reached the providers, **including ones that failed part-way**: whatever was already created, changed or deleted is in the pushed state, so the next run does not duplicate or orphan it.
- Only a definite "no state yet" starts from an empty state: an S3 `404`. Any other answer to the state GET (`403`, `5xx`, a network error), or a failing PostgreSQL query, stops the command instead of planning every resource as new.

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
- **Policy messages**: `dam policy check` and `--policy` evaluate rules against the real values but print values from sensitive inputs, secrets, `sensitive = [...]` props and secret-looking keys as `<sensitive>`.
- **Universal `${secret.*}` resolution**: When a secret isn't in `.dam/state.db`, Dam automatically falls back to `env://`, `file://`, `--secrets-file` (SOPS `.dcf`), `DAM_SECRETS_DIR` / systemd `CREDENTIALS_DIRECTORY`, live `dial` KV, or injected environment variables (`dial run`, `op run`, `doppler run`).

## Importing Existing Resources & Drift Repair

Adopt pre-existing cloud or local resources into Dam state without recreating them:

```bash
dam import infra/prod.dcf uploads acme-pulse-prod-uploads
```

`dam import` takes the state lock and stores props the same way apply does: values from sensitive inputs and secrets are redacted in the state row, with the real values kept in the encrypted internal copy; `--generate` prints the redacted form.

Detect out-of-band external changes at any time with `dam refresh infra/prod.dcf` or `dam plan infra/prod.dcf`, then repair drift with `dam apply infra/prod.dcf`. `dam refresh` takes the state lock, sends providers the real (unredacted) props, and only updates each row's status and outputs, and only while the row still tracks the object it read.

A provider read that fails (provider unreachable, HTTP error, API outage) fails `dam plan`, `dam apply` and `dam refresh` with a non-zero exit and the provider's error. A resource is only reported as missing when the provider says so definitely (for the bundled cloud plugins: an HTTP 404 or the API's "not found" error code).
