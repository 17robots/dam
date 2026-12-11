# State, Locking & Secrets

Dam tracks every provisioned resource, its provider ID, normalized properties, outputs, and apply history in an ACID SQLite state store — with built-in PostgreSQL remote state sync and exclusive locking for teams.

## Local SQLite State

By default Dam stores state in `.dam/state.db` (or the path declared in `state { path = ".dam/dev.db" }` / `--state PATH`, or the [project's state block](#project-level-state-backend) for a stack of a project that declares none).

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

The URL is `postgres://[user[:password]@]host[:port][/database][?sslmode=MODE]`. As with libpq, the user, password, database and query values are percent-decoded, so write a reserved character in them as `%XX`: a password `p@ss/w%rd` is `p%40ss%2Fw%25rd`. A malformed escape (`%4`, `%zz`) or `%00` is an error that names the part, never its text.

`sslmode` takes the libpq values dam honours; anything else, including `allow`, is an error. Without one in the URL, dam uses `PGSSLMODE`, and without that `prefer`, as libpq does: TLS when the server offers it, else plaintext. Add `?sslmode=disable` to connect in plaintext only, or `?sslmode=require` (or stricter) to refuse plaintext.

| `sslmode` | Connection | Certificate check |
| --- | --- | --- |
| `disable` | plaintext | none |
| `prefer` (the default) | TLS when the server takes it, else plaintext | none |
| `require` | TLS | none; with a CA file, the chain (as `verify-ca`) |
| `verify-ca` | TLS | the chain against the CA file (required), not the host name |
| `verify-full` | TLS | the chain and the host name, against the CA file, or the system roots when there is none or `PGSSLROOTCERT=system` |

The CA file is found as libpq finds it: `PGSSLROOTCERT` when it is set, else `~/.postgresql/root.crt` when that file exists. It is then the only trust anchor. Like libpq, `require` checks the chain whenever there is a CA file, `~/.postgresql/root.crt` included; `prefer` never checks the certificate. `PGSSLROOTCERT=system` is accepted with `verify-full` only (without the host name check any publicly trusted certificate would pass). Unlike libpq, `verify-full` without a CA file checks against the system roots instead of failing. On macOS (TLS 1.3 only), `verify-ca` sends no SNI, and `prefer` falls back to plaintext against a server that offers only TLS 1.2.

Dam acquires an exclusive lock, pulls the latest state snapshot, runs the plan/apply/destroy, pushes the updated state atomically, and releases the lock.

- The state is pushed after every apply and destroy that reached the providers, **including ones that failed part-way**: whatever was already created, changed or deleted is in the pushed state, so the next run does not duplicate or orphan it.
- **S3 permissions**: the minimum IAM policy is `s3:GetObject`, `s3:PutObject` and `s3:DeleteObject` on the state key and its `.lock` object (`arn:aws:s3:::BUCKET/KEY` and `arn:aws:s3:::BUCKET/KEY.lock`, plus the workspace keys if you use workspaces), and on `KEY.lock.probe`, where taking over a stale lock first checks `If-Match` (one object per lock, overwritten by each check and deleted after it; a versioned bucket keeps its old versions, as it does the lock's). `s3:ListBucket` on the bucket is optional. The lock is the conditional `PUT` of `KEY.lock` with `If-None-Match: *`, which fails when another run holds it; the `GET` before it names the holder, and taking over a stale lock is a `PUT` with `If-Match` on its ETag (see [the lock](#the-lock-who-holds-it-stale-locks-cancelling)). Without `s3:ListBucket`, S3 answers `403` instead of `404` for a missing object, so a `403` on the lock check is not an error. The state object is different: without `s3:ListBucket`, dam cannot tell a missing state object from a denied one, so the first run against a new key needs `s3:ListBucket` (or an existing state object). After that, `GetObject`/`PutObject`/`DeleteObject` are enough, plus `s3:AbortMultipartUpload` on the state key and on `KEY.lock.probe` once a state outgrows one upload part (see [the lock](#the-lock-who-holds-it-stale-locks-cancelling), on pushes). An upload that dam aborts is gone, but one whose run was killed mid-upload leaves its parts stored (and billed) until they are aborted, so give the bucket a lifecycle rule that aborts incomplete multipart uploads, for example after a day:

  ```json
  {
    "Rules": [
      {
        "ID": "abort-incomplete-dam-state-uploads",
        "Status": "Enabled",
        "Filter": { "Prefix": "" },
        "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 1 }
      }
    ]
  }
  ```

  (`aws s3api put-bucket-lifecycle-configuration --bucket BUCKET --lifecycle-configuration file://lifecycle.json`; narrow `Prefix` to the state keys if the bucket holds other data.)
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

### Project-level state backend

The stacks of a [project](projects.md) usually share one backend and differ only in the
object key. Declare it once in `project.dcf` instead of in every stack:

```dcf
// project.dcf
name = cloudlab
state {
  driver = s3
  bucket = cloudlab-state
  region = us-east-1
  endpoint = "https://tor1.digitaloceanspaces.com"
  key = "cloudlab/${stack.key}.db"      // this is also the default
  access_key = "${secret.state_access_key_id}"
  secret_key = "${secret.state_secret_access_key}"
  encryption_key = "${secret.dam_state_key}"
}
stacks {
  foundation { path = stacks/00-foundation/stack.dcf, state { key = "cloudlab/00-foundation.db", path = ".dam/00-foundation.db" } }
  access     { path = stacks/10-access/stack.dcf }
}
```

Which block a stack uses, first match wins:

1. its own `state` block (or `state = "s3://..."` / a path), whole: nothing is merged in;
2. the project's `state` block with `stacks.<key>.state` fields over it, `${stack.key}`,
   `${stack.name}` and `${project.name}` replaced, `key` defaulting to `<project
   name>/<stack key>.db` and `path` to `.dam/<stack key>.db`;
3. the default, `.dam/state.db`.

The project's block applies under `dam project ...` and to single-stack commands on a stack
file the project lists (`--project FILE`, or the nearest `project.dcf` above the stack, up
to the repository root; see [How a stack finds its project](projects.md#how-a-stack-finds-its-project)),
so `dam plan stacks/10-access/stack.dcf` and `dam state pull stacks/10-access/stack.dcf` open
the same backend `dam project plan access` does, and say so on stderr. The block then behaves
exactly as if the stack had written it: `--backend-config` and `DAM_STATE_S3_*` override its
`endpoint`, `bucket`, `region` and `key`; its credentials must be `${secret.NAME}` references,
resolved only when the backend opens; `dam state lock-test`, `dam state pull --redact` and
`dam plan --state-file` work as for any S3 stack. A project-level `key` or `path` must contain
`${stack.key}` or `${stack.name}`; a fixed one goes in `stacks.<key>.state`.

### The lock: who holds it, stale locks, cancelling

Every backend keeps one lock per stack (and workspace): local state a row in the state file's `state_lock` table, S3 the `KEY.lock` object, PostgreSQL a session advisory lock plus a row in `dam_state_locks`. `apply`, `destroy`, `refresh`, `import` and `state pull|push` take it; `plan` reads without it. The lock names its **owner**: the host name, the boot ID and PID namespace (Linux) or boot time (macOS), the process ID and its start time, a random token, when it was taken and a **lease** (`lease_until`, a Unix time by the backend's clock: S3's `Date` header, PostgreSQL's `now()`, this machine's for a local file). A run renews its lease every sixth of it while it works, each kind of lock on its own thread, so a slow S3 request or a long PostgreSQL push never holds up another lock's renewal, and at least two renewals can fail before the fence below passes.

A run also **fences** itself. Once three quarters of the lease have passed since its last successful renewal began, it counts the lock as lost. That is counted on the monotonic clock, which keeps running while the process is stopped, and on the wall clock, which keeps running while the machine sleeps, whichever runs out first. Another host can take the lock over only after the whole lease, so a run that was suspended (Ctrl-Z, a sleeping laptop, a lost network) always finds its fence passed before it can be taken over. It then starts no new operation and pushes nothing. It also stops when a renewal finds the lock taken over, or when its PostgreSQL session has ended. It fails with exit code 1, and its error names the local copy that holds what it did.

A run that finds the lock held decides from the owner, and never breaks a live lock:

| The owner | Then |
| --- | --- |
| On this machine (same host, boot and PID namespace), its process gone or its PID reused (another start time) | Taken over at once: `note: took over the state lock of dam-pid-4242 on host ci-7 since ...: process 4242 on this host is no longer running`. |
| On this machine, still running | Refused, whatever its lease says: `state is locked by another dam process: dam-pid-4242 on host ci-7 since ... (process 4242 is still running on this host); a later run takes it over once that process has ended`. |
| Elsewhere (or this machine cannot be proven), lease expired | On S3 and PostgreSQL, taken over: `... its lease expired at ...`. On S3 only when the endpoint sends a `Date` header (the lease is judged by its clock, never this machine's) and honours `If-Match`. On a local state file (a shared filesystem), refused when the lock was taken on another host: its lease is by that host's clock, which this one cannot judge, so `dam state force-unlock` clears it once no run is active. |
| Elsewhere, lease running | Refused, with the time the lease runs until (and, on a local state file, the `force-unlock` hint). |
| A lock an older dam release took (no owner recorded) | Refused: `dam state force-unlock` clears it once no run is active. |

The takeover itself is safe against two runs racing for it, and against a renewal racing it:

- On local state, it replaces the row only if it still has the token and lease it judged.
- On S3, it is a `PUT` of the lock with `If-Match` on the ETag it read, so the second run gets `412`. Before any takeover, dam proves that the endpoint honours `If-Match` on the probe object `KEY.lock.probe`. A takeover by an expired lease is refused on an endpoint that fails the probe or denies it. It also waits before it takes the lock, and so before it pulls: a quarter of the lease, at least 15 seconds (`note: the lease of ... expired; waiting 15s for a state write it may still have in flight to land`). The old holder sent nothing after its fence, but S3 may still be committing a request it had fully received (a `PutObject`, or a `CompleteMultipartUpload`, which S3 goes on processing after the client has gone); the wait lets that land first, so the pull sees it. A dead owner's lock on this machine (that process cannot renew) is taken over after a short wait of 5 seconds (`note: dam-pid-... is no longer running; waiting 5s for a state write it may have left in flight`): the dead process sends nothing more, since dam's state writes reset their connection on any close, the kernel's at the process's death included, so a body still queued is dropped rather than delivered late; the wait covers a write S3 had fully received and was still committing. Such a lock is refused when the endpoint ignores `If-Match`; when the probe is only denied (`403`), dam warns that the endpoint's `If-Match` support is unverified, takes the lock over, and reads it back again after 2 seconds before it counts it as its own. Every lock write is read back, and a run that does not find its own token there lost the race.
- On PostgreSQL, it locks the owner row (`SELECT ... FOR UPDATE`, matching the token and lease it judged), ends that session (`pg_terminate_backend`, only when it is the one the row names), and takes the advisory lock.

Exactly one run wins, and the others report the lock as held.

**Pushes never overwrite newer state.** An S3 push first renews the lock (which confirms its token), then uploads the state with `If-Match` on the ETag it last read or wrote. Every write request is bounded so that it ends, by the client's own deadline (the connection is reset, not just left to time out), before the run's fence: the request never outlives the moment another host could take the lock over. The fence is the only limit, however long the lease. A push that cannot finish in time fails with why, the rate the upload reached and a lease to set: `the state upload (101.3 KiB) could not be sent before the lease fence: it had 14s, ... (DAM_LOCK_LEASE=20); at the 6.4 KiB/s it reached, it needs about 16s, so set DAM_LOCK_LEASE=50 or more`. When the state went up in a single `PUT` because the endpoint failed the conditional multipart check, the error also names the other way out: an endpoint that passes the multipart check of `dam state lock-test`. A state larger than one part (`DAM_S3_PART_SIZE`, default 8 MiB, at least 5 MiB, the smallest part S3 takes; a smaller value is raised to that with a warning, unless `DAM_S3_PART_SIZE_UNSAFE=1`, which is for tests against a mock) goes up as a multipart upload: each part has its own deadline, the lock goes on being renewed between parts, the fence is checked before each part and before `CompleteMultipartUpload` (which carries the `If-Match`), and an upload that stops is aborted. So a large state may take longer than the lease to push, but no part of it is sent after the fence. Before its first multipart upload, a run checks that the endpoint refuses a `CompleteMultipartUpload` with a stale `If-Match` (a one-part upload to `KEY.lock.probe`, then aborted or deleted); where it does not, or the check cannot be made, dam warns and pushes the state in a single `PUT` instead, whose deadline then bounds the whole upload. `dam state lock-test` reports the same check. Before each wave of operations, and so right before the first, a run with an S3 lock also checks (a `HEAD`) that the remote state is still the one it pulled or last pushed; when it is not, it starts nothing and fails as below. A failed check (no answer, a `5xx`) is retried, backing off from a quarter second to 4 seconds, until the fence the check began under: a wave never starts without the ETag confirmed, and the run stops only at that fence (`cannot confirm that the remote state ... is still the copy this run has: no answer to N tries over Ns, up to the lease fence`) or on a changed state. A `412` stops the run, with an error naming the local copy, unless it is the run's own earlier upload. An upload whose answer was lost (no answer, or a `5xx`) may have landed anyway: dam reads the state back, and if it is what it sent, carries on from there; if it finds its own earlier upload behind a later `412`, it pushes over it. Any other change to the state while the run held the lock (`dam state push`, or another tool) is left alone: the run starts no further operation and fails (`the remote state s3://... was changed by something other than this run while it held the lock`) with the local copy named. A PostgreSQL push goes over the session holding the advisory lock, which a takeover ends first; that session is never shared between the pull, the pushes and the renewals at once. Every pushed state leaves out the run's own lock row, so a run that pulls it never finds a live-looking lock in it.

**S3 endpoints without conditional requests.** An endpoint that rejects `If-None-Match` or `If-Match` (`501`, or the S3 error code `NotImplemented`) gets an error naming the request it rejected, with the hint below; other errors (a `400 EntityTooSmall`, say) are reported with their S3 code and message; only the release falls back to a plain `DELETE` (after the token is checked), and only on `501`. `DAM_S3_CONDITIONAL=off` makes dam send none, and every run says so with a warning: the lock is then a plain `PUT` read back after a second, a push and a release are unconditional (after the token is checked), a dead owner's lock on this machine is read back again after 2 seconds, and another host's lock is never taken over by its lease (`dam state force-unlock` clears it). Two runs that start within about a second of each other can then both take the lock: use it only where runs are serialized some other way.

`DAM_LOCK_LEASE` sets the lease in seconds (default 120, at least 20). Each request that renews or checks the lock may take an eighth of it. The fence leaves a quarter of the lease (5 seconds at the minimum) between a run's last chance to write and another host's first chance to take over; after a renewal a state write has the rest of three quarters, less that renewal (about 12 seconds at the minimum lease), and dam starts no write with less than 2 seconds left. A part, or a single `PUT`, that cannot be sent in that time fails the push: on a slow uplink, raise `DAM_LOCK_LEASE` rather than lower `DAM_S3_PART_SIZE` (parts cannot be smaller than 5 MiB). Keep it well above the longest pause a run may see (a suspended laptop, a stopped container): a run whose lease lapsed can be taken over from another host. On PostgreSQL the session also carries `idle_session_timeout` set to the lease, so the server ends the session (and frees the lock) of a run that stops renewing; the lock of a run that died ends with its session anyway, and the next run takes over the row it left (`note: took over the PostgreSQL state lock of ...: its session has ended`). `dam state force-unlock` still clears a local or S3 lock by hand.

**Cancelling a run** (`SIGINT`, `SIGTERM`, Ctrl-C) is graceful (the exact guarantees are in [automation.md](automation.md#cancelling)). The first signal stops dam starting new resource operations; the ones in flight get `DAM_INTERRUPT_GRACE` seconds (default 20; `0` stops at once) to finish. dam then records what finished in the state, pushes it to the remote backend, releases the lock and exits 130 (`SIGINT`) or 143 (`SIGTERM`): `apply interrupted by SIGINT: created 2, updated 0, destroyed 0 before stopping; the state records them and the lock is released; run dam apply again to finish`. The next plan shows only what is left. A second signal (or the grace running out) stops at once, and dam exits within 5 seconds. It still records what finished, pushes and releases the lock (as far as the backend answers in that time), but the operations still running are abandoned, and an object one of them was creating may exist without being in the state (`dam import` adopts it). See [automation.md](automation.md#cancelling) for the events and result.

**After `SIGKILL` or a crash**, dam cannot clean up, but loses little: it commits each operation to the state as it finishes, and pushes the state to S3 or PostgreSQL after each wave of operations. The lock stays until the next run takes it over: at once on the same machine, after the lease elsewhere (on S3 and PostgreSQL; another host's lock on a local state file needs `dam state force-unlock`).

### Checking the lock: `dam state lock-test`

The lock is only as good as the endpoint's support for conditional writes. AWS S3 and Cloudflare R2 answer a conditional `PUT` of an existing key with `412 Precondition Failed`; some S3-compatible servers ignore `If-None-Match` (or `If-Match`) and overwrite, so two runs would both "hold" the lock, or both take over a stale one. Check an endpoint before you trust it:

```bash
$ dam state lock-test infra/prod.dcf
lock test on https://s3.us-east-1.amazonaws.com (prod/state.db.locktest-4242-1765300000)
  conditional PUT of a new object: HTTP 200 (created)
  conditional PUT of the existing object: HTTP 412 (refused, as a lock needs)
  read back: the object is unchanged
  conditional PUT with a stale If-Match: HTTP 412 (refused, as taking over a stale lock needs)
  conditional DELETE with a stale If-Match: HTTP 412 (refused, as releasing the lock needs)
  conditional DELETE with the current If-Match: HTTP 204 (deleted)
  deleted the temporary object: HTTP 204
  conditional CompleteMultipartUpload with a stale If-Match: HTTP 412 (refused, as a multipart state push needs)
  deleted the temporary object again: HTTP 204
lock test PASSED: the endpoint honours If-None-Match: * and If-Match on PUT and If-Match on DELETE, so dam's S3 state lock, its takeover of stale locks and its release work
multipart: CompleteMultipartUpload honours If-Match, so a state larger than DAM_S3_PART_SIZE goes up in parts
```

The backend is resolved exactly as for `plan` and `apply`: `--backend-config` and the `DAM_STATE_S3_*` variables override the stack's `endpoint`, `bucket`, `region` and `key`, and the credentials come from `DAM_STATE_S3_ACCESS_KEY_ID`/`_SECRET_ACCESS_KEY`, the `state` block's `${secret.NAME}` references (with `--secrets-file` and the other secret sources) or `AWS_*`, in that order. So `dam state lock-test infra/prod.dcf --backend-config bucket=acme-dam-state-staging` tests the endpoint and bucket a staging run would use.

It writes a temporary key next to the state key (`<key>.locktest-<pid>-<time>`, so it needs `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` there, like the lock itself), never touches the state or `.lock` objects, and deletes the key whatever the result (a warning names it if the delete fails). It also tries a `DELETE` with a stale `If-Match` (which must get `412`) and then deletes the key with its current ETag. Last, it writes the key again and completes a one-part multipart upload to it with a stale `If-Match` (`s3:AbortMultipartUpload` there too): an endpoint that refuses it gets the `multipart:` line above; one that completes it anyway (or cannot be checked) is reported, and dam pushes states larger than a part in a single `PUT` on it. That result does not change the exit code. It exits 0 when the second write, the stale `If-Match` write and the stale `If-Match` delete all get `412`, 1 when the endpoint overwrites (`2xx`) or answers anything else, and 2 when the stack has no S3 `state` block. `scripts/smoke_state.sh` runs it against `tests/mock_s3.py` in both modes.

Commands such as `dam output` read the local copy. To refresh it, or to copy the remote state elsewhere:

```bash
dam state pull infra/prod.dcf                      # into the stack's local state copy
dam state pull infra/prod.dcf --out prod-state.db  # or a file, or stdout with --out -
dam state push infra/prod.dcf prod-state.db        # upload a (repaired) state file
```

`pull` takes the lock for the moment it reads (so it fails while an apply holds it) and decrypts as a run would. `push` holds the lock while it uploads, and accepts only a dam state file. It refuses, unless you pass `--force`, a file that lacks the newest run recorded in the remote: the remote is newer than the file (another run happened since you pulled it) or comes from another history. A file identical to the remote is not pushed again.

### Plans in pull requests: redacted state snapshots

`dam plan --refresh=false` reads no provider, but it still reads the remote state, which needs
the backend's credentials and the state encryption key. A job that runs untrusted code (a pull
request from anyone) should have neither. Split the work in two:

1. A **trusted** job (on `main`, with the backend credentials) writes a redacted snapshot:

   ```bash
   dam state pull infra/prod.dcf --redact --out prod.snapshot.json
   ```

2. The **untrusted** job (no credentials, no `DIAL_*`, no state) plans against it:

   ```bash
   dam plan infra/prod.dcf --state-file prod.snapshot.json --refresh=false
   ```

`--state-file` implies `--refresh=false`, so the flag is optional; `--refresh=true`, `--state`,
`--pg-url` and `--backend-config` are refused with it. The snapshot must have been pulled for the
stack being planned (its `name`); the current workspace plays no part, since the snapshot is the
state (its header names the workspace it came from).

**What the snapshot holds.** A JSON document (`dam-state-snapshot/v2`) with the stack's resource
rows, stack outputs, run history, the providers' `GET /info` rules and the values its data sources
returned (see **Data sources** below), and a header recording the
stack, workspace, source (`s3://bucket/key`), **serial** (the newest run id, as `dam history`
numbers runs), **lineage** (a hash of the oldest run: snapshots with the same lineage share a
history), the time it was taken and a `sha256` **digest** over all of it. A snapshot that was
edited or truncated is refused (`digest mismatch`). Every sensitive value reads `<redacted>`:

- props and outputs under a sensitive key: the names plan diffs already mask (`password`,
  `secret`, `token`, `api_key`, `private_key`), a resource's `sensitive = [...]`, and the
  credential props its provider declares in `GET /info`;
- any string equal to a known secret value (6 bytes or more), or containing one (8 bytes or
  more), wherever it appears: the values found under sensitive keys, the state's secrets
  (`dam secret set`), and the real values behind props and ephemeral outputs that state already
  masks as `<sensitive>`/`<ephemeral>`;
- ephemeral outputs keep their names, with `<redacted>` values, so a reference to one is known
  to be redacted rather than missing;
- sensitive stack outputs stay `<sensitive>`, as in state.

The secrets table, rollback snapshots and the lock are left out. To read the real values behind
masked props and ephemeral outputs, the pull needs the state's master key (`.dam/master.key`
beside the local state copy, or `DAM_KMS_KEY`); without it, it warns that N secrets could not be
decrypted and redacts copies of them only where a key name marks them. To learn the credential
props, the pull starts the stack's providers as `dam plan` does (it reads `GET /info` only);
`--no-provider-info` skips that. `--redact` needs `--out FILE` (or `--out -` for stdout): a
snapshot never replaces the state. A stack without a remote backend is snapshotted from its local
state file.

Kept as they are, because a plan needs them: provider ids, non-sensitive props and outputs, and
each row's props hash (which every plan prints already). A hash of secret-bearing values (the
props hash, or an output such as a file's `sha256`) still lets someone holding the snapshot test
guesses of a low-entropy secret offline: use secrets with real entropy, and treat the artifact
like any other CI log. A value a stack received from another stack's outputs through an input
that is not `sensitive = true` looks like any other value to this state; declare such inputs
sensitive.

**Data sources.** A snapshot plan reads no provider, so the
pull reads the stack's data sources for it (with the credentials the trusted job has) and records
what they returned. Pass the stack's inputs as a plan would (`--var k=v`, `--vars-file f.dcf`), since
a data source's props and `when` may read them:

```bash
dam state pull infra/prod.dcf --redact --out prod.snapshot.json --vars-file prod.vars.dcf
```

- Only the attributes the stack reads (`${data.N.ATTR}` anywhere in it) are recorded, each data
  source with the hash of the props it was read with. An attribute is `<redacted>` when its name
  is a sensitive key, when a sensitive prop, a `sensitive = [...]` entry or a provider credential
  reads it, or when it holds a known secret (the secrets and credential props the lookup itself
  was read with included); its value is then also redacted wherever else it appears in the
  snapshot.
- The props hash leaves out the credential props the provider declares (`token` for `do.*`, the
  access keys for `aws.*`; recorded per provider in the snapshot), and counts any other
  `${secret.NAME}` by that reference text, not its value. So a lookup that carries its provider
  credential (`do.ssh_key { name = admin, token = "${secret.do_token}" }`) is recorded, and the
  snapshot plan, which has no secrets, computes the same hash: rotating a secret, or pointing the
  credential at another one, still matches, while another non-secret prop, or another secret in a
  non-credential prop, does not.
- A data source whose `when` is false is not read, as in a plan. One that can't be read (an input
  missing, a provider not started with `--no-provider-info`, a failed lookup), or that was read but
  can't be recorded (a sensitive input or ephemeral output in a non-credential prop, which has no
  hash without its value), is left out with a warning naming it and why
  (`warning: data source not recorded: data 'NAME' (KIND): ...`); the pull still succeeds.
- `--no-data` reads none.

The snapshot plan uses a recorded value only when the data source's props evaluate to the same
hash as when it was read (the same name, kind and props, credentials aside and secrets by name). Otherwise (not recorded, redacted, read
with other props, or a snapshot pulled with `--no-data`) the value is unknown, and a prop that reads
it is **not compared**: the plan neither shows it as a change nor lets it hide one in another prop.
A resource whose only differences are such values reads `web: unchanged (HASH; values redacted in
the snapshot or unknown without credentials not compared)`. So an unchanged stack plans clean from the snapshot, while a
change to a prop that doesn't read a data source still diffs. A snapshot in another format (an
earlier release's `dam-state-snapshot/v1`) is refused; pull it again with this dam.

**What the snapshot plan does.** It loads the snapshot into an in-memory state and plans as
`--refresh=false` does, with these differences:

- nothing outside the process is contacted: no backend (the `state` block's `${secret.*}`
  credentials and encryption key are never resolved), no provider (none is started, no `/info`,
  `/read` or data source; data source values come from the snapshot), and **no secret source**: every `${secret.*}` is unknown, without
  looking at dial, `--secrets-file`, mounted files or the environment. Nothing is written to
  `.dam/`. A `when`, `count` or `for_each` that reads a secret is an error here;
- the providers' credential and replacement rules come from the snapshot, so a credential stays
  out of the hash and diff, and a change the provider can't make in place plans as a replacement
  (`-/+`) when both sides of it are known;
- a value the snapshot redacted never shows as a diff, and neither does a desired value that
  reads one (a reference to a redacted output, an input fed `<redacted>`). A resource whose
  desired values are all known is compared through its props hash: unchanged when it matches,
  and when it doesn't and no visible prop changed, the plan says which redacted props may have
  (`~ api_token: <redacted> -> (changed; the snapshot redacts the old value)`). A resource with
  unknown values (secrets, redacted references) is unchanged unless a visible prop changed;
- the plan begins with `Snapshot plan: against a redacted state snapshot (stack 'x', workspace
  'default', serial 7, taken 2026-12-09T10:00:00Z), not the live state. Not authoritative; dam
  apply refuses it.` and ends with a note naming the serial; `--json` adds
  `"snapshot":true,"snapshot_serial":7,"snapshot_digest":"sha256:..."` (and `"refreshed":false`).

**Nothing made from a snapshot is applied.** `--out plan.json` writes format
`dam-plan/v2+snapshot` with a `snapshot` record (serial, lineage, digest); sensitive inputs are
written as `<redacted>` instead of sealed. `dam policy check --plan` and `dam cost --plan` accept
it; `dam apply` refuses it, refuses the snapshot itself, and every command but `dam plan` and
`dam output` refuses `--state-file`. `dam state push` refuses a snapshot. Older dam releases do
not know the plan format and refuse it too. Plan in the trusted job before applying.

**Stacks that read other stacks' outputs.** In a [project](projects.md), a stack reads another
one's outputs with `${stack.<key>.<output>}`, and `dam project plan --state-dir DIR` plans every
stack from the snapshots and redacted vars `dam project state pull --redact --out DIR` wrote,
reading each upstream stack's outputs from its snapshot. By hand, `dam output` reads snapshots
too, and its `--dcf` document is a vars file for the stack that reads them:

```bash
dam output --dcf --stack base --state-file base.snapshot.json > base.outputs.dcf
dam plan app.dcf --state-file app.snapshot.json --vars-file base.outputs.dcf
```

The document starts with a comment naming the snapshot; outputs it redacted read `<redacted>`,
and the plan treats an input holding `<redacted>` as unknown (an input typed other than `string`
fails its type check with that value). Pull a snapshot of each stack whose outputs are read.

**In GitHub Actions.** The trusted workflow (on pushes to `main`, or on a schedule) uploads the
snapshots as an artifact; the pull request workflow downloads the latest one and plans:

```yaml
# trusted: has the state credentials (e.g. from dial or repository secrets)
- run: dam state pull stacks/app/stack.dcf --redact --out snapshots/app.json
- uses: actions/upload-artifact@v4
  with: { name: dam-snapshots, path: snapshots/ }

# pull request: permissions { contents: read, actions: read }, no secrets
- env: { GH_TOKEN: "${{ github.token }}" }
  run: |
    run_id="$(gh run list --workflow snapshot.yml --branch main --status success -L 1 --json databaseId -q '.[0].databaseId')"
    gh run download "$run_id" -n dam-snapshots -D snapshots
- run: dam plan stacks/app/stack.dcf --state-file snapshots/app.json --refresh=false
```

The plan shows the serial it was made from; if `main` applied since, the snapshot is stale and
the plan says so only through that serial. `scripts/smoke_project.sh` (section 6) runs the
whole flow against `tests/mock_s3.py`: it greps the snapshot for every known secret, plans with
`env -i` (no credentials, `DIAL_ADDR` pointed at the mock so a lookup would be counted), and checks
that no S3, dial or provider request was made.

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
