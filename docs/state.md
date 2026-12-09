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

Each state row also records the stack that last applied it and the addresses it depended on. `dam state list` shows the stack (`stack=`), and `dam state show` shows both. State files written by older releases are upgraded in place the first time this release opens them (columns and tables are added; older releases can still read the file).

- **Dependency-ordered deletes**: resources that drop out of the stack (including `count`/`for_each` instances that are scaled away) are deleted dependents first, using the recorded edges, and `dam destroy` combines those edges with the stack's expanded graph. Rows from older releases have no edges until the next apply records them; until then `dam destroy` orders them by the stack's graph.
- **Several stacks, one state file**: a stack only plans, applies, refreshes and destroys the rows it recorded. Rows from older releases have no stack recorded: a stack claims the ones it declares on its next apply. If only one stack has ever used the file, its undeclared legacy rows are orphans as before; if other stacks have used it too (per the run history), undeclared legacy rows are left alone, since dam cannot tell whose they are. Rows left alone are counted in a note under the plan. Declaring an address another stack recorded is refused; pass `--allow-other-stacks` to take such rows over (they are then treated as this stack's, so undeclared ones become orphans and are deleted). A separate `--state` per stack is still the clearest layout.
- **Outputs per stack**: stack outputs are kept per stack (`stack_outputs`, keyed by stack and name), so stacks sharing a file can each declare an output of the same name. An apply rewrites only its own stack's outputs and a full `dam destroy` clears only its own. `dam output` shows every stack's outputs (under a `# stack:` line each when there are several); `dam output --stack NAME` shows one stack's. Outputs written by older releases have no stack recorded and are adopted by the next stack that writes an output of that name (or, when only one stack uses the file, cleared by its next apply). `dam output --dcf` refuses to print two stacks' outputs of the same name into one document; pick one with `--stack`.
- **Rollback per stack**: a snapshot records which stack's apply or destroy took it, and `dam rollback` restores only that stack's resources and outputs. Other stacks in the same file keep their current rows. Legacy rows with no stack recorded are restored with it only when no other stack uses the file.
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
- **S3 permissions**: the minimum IAM policy is `s3:GetObject`, `s3:PutObject` and `s3:DeleteObject` on the state key and its `.lock` object (`arn:aws:s3:::BUCKET/KEY` and `arn:aws:s3:::BUCKET/KEY.lock`, plus the workspace keys if you use workspaces). `s3:ListBucket` on the bucket is optional. The lock is the conditional `PUT` of `KEY.lock` with `If-None-Match: *`, which fails when another run holds it; the `GET` before it only names the holder. Without `s3:ListBucket`, S3 answers `403` instead of `404` for a missing object, so a `403` on the lock check is not an error. The state object is different: without `s3:ListBucket`, dam cannot tell a missing state object from a denied one, so the first run against a new key needs `s3:ListBucket` (or an existing state object). After that, `GetObject`/`PutObject`/`DeleteObject` are enough.
- Only a definite "no state yet" starts from an empty state: an S3 `404`. Any other answer to the state GET (`403`, `5xx`, a network error), or a failing PostgreSQL query, stops the command instead of planning every resource as new.

### Backend settings from outside the stack

Several environments can share one stack file and still keep their state apart. The S3
backend's `endpoint`, `bucket`, `region` and `key` come from, highest precedence first:

1. `--backend-config KEY=VALUE` (repeatable; a later flag for the same key wins);
2. `DAM_STATE_S3_ENDPOINT`, `DAM_STATE_S3_BUCKET`, `DAM_STATE_S3_REGION`, `DAM_STATE_S3_KEY`;
3. the stack's `state` block.

```bash
DAM_STATE_S3_ENDPOINT=https://tor1.digitaloceanspaces.com \
  dam apply stacks/10-access/stack.dcf --backend-config bucket=cloudlab-state-test
```

`--backend-config` works on every command that opens the backend (`plan`, `apply`, `destroy`,
`cost`, `state pull|push|force-unlock|lock-test`), and is an error on a stack whose state is not on S3;
the `DAM_STATE_S3_*` variables are ignored there. Credentials can't be passed with
`--backend-config`: on a command line they would show in `ps` and shell history.

The credentials, highest precedence first:

1. `DAM_STATE_S3_ACCESS_KEY_ID` and `DAM_STATE_S3_SECRET_ACCESS_KEY` (both set);
2. the `state` block's `access_key` and `secret_key`, written as `${secret.NAME}` (both, or neither);
3. `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`.

The state block's secrets win over the generic `AWS_*` variables, which an AWS provider in the
same run may need for another account. The encryption key comes from `DAM_STATE_KEY`, then the
block's `encryption_key = "${secret.NAME}"` (which turns encryption on), then
`.dam/master.key`.

```dcf
state {
  driver = s3
  bucket = cloudlab-state
  endpoint = "https://tor1.digitaloceanspaces.com"
  access_key = "${secret.state_access_key}"
  secret_key = "${secret.state_secret_key}"
  encryption_key = "${secret.state_key}"
}
```

These secrets resolve from `--secrets-file`, mounted secret files, dial (`DIAL_ADDR` +
`DIAL_TOKEN`) or `DAM_SECRET_<NAME>`; not from `dam secret set`, whose secrets live in the
state the credentials are needed to read. A literal value (`access_key = AKIA...`) is refused
when the stack loads. Resolved credentials stay in memory: they are never written to state,
plan files or logs, and errors name the secret, never its value.

### Checking the lock: `dam state lock-test`

The lock is only as good as the endpoint's support for conditional writes. AWS S3 and Cloudflare R2 answer a conditional `PUT` of an existing key with `412 Precondition Failed`; some S3-compatible servers ignore `If-None-Match` and overwrite, so two runs would both "hold" the lock. Check an endpoint before you trust it:

```bash
$ dam state lock-test infra/prod.dcf
lock test on https://s3.us-east-1.amazonaws.com (prod/state.db.locktest-4242-1765300000)
  conditional PUT of a new object: HTTP 200 (created)
  conditional PUT of the existing object: HTTP 412 (refused, as a lock needs)
  read back: the object is unchanged
  deleted the temporary object: HTTP 204
lock test PASSED: the endpoint honours If-None-Match: *, so dam's S3 state lock works
```

The backend is resolved exactly as for `plan` and `apply`: `--backend-config` and the `DAM_STATE_S3_*` variables override the stack's `endpoint`, `bucket`, `region` and `key`, and the credentials come from `DAM_STATE_S3_ACCESS_KEY_ID`/`_SECRET_ACCESS_KEY`, the `state` block's `${secret.NAME}` references (with `--secrets-file` and the other secret sources) or `AWS_*`, in that order. So `dam state lock-test infra/prod.dcf --backend-config bucket=acme-dam-state-staging` tests the endpoint and bucket a staging run would use.

It writes a temporary key next to the state key (`<key>.locktest-<pid>-<time>`, so it needs `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` there, like the lock itself), never touches the state or `.lock` objects, and deletes the key whatever the result (a warning names it if the delete fails). It exits 0 when the second write gets `412`, 1 when the endpoint overwrites (`2xx`) or answers anything else, and 2 when the stack has no S3 `state` block. `scripts/smoke_engine_fixes.sh` runs it against `tests/mock_s3.py` in both modes.

Commands such as `dam output` read the local copy. To refresh it, or to copy the remote state elsewhere:

```bash
dam state pull infra/prod.dcf                      # into the stack's local state copy
dam state pull infra/prod.dcf --out prod-state.db  # or a file, or stdout with --out -
dam state push infra/prod.dcf prod-state.db        # upload a (repaired) state file
```

`pull` takes the lock for the moment it reads (so it fails while an apply holds it) and decrypts as a run would. `push` holds the lock while it uploads, and accepts only a dam state file. It refuses, unless you pass `--force`, a file that lacks the newest run recorded in the remote: the remote is newer than the file (another run happened since you pulled it) or comes from another history. A file identical to the remote is not pushed again.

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
