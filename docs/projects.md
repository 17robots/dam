# Projects: several stacks as one

A stack is one state file and one DAG. Infrastructure that grows in stages (a network first,
then hosts that live in it, then services on those hosts) is easier to review, apply and tear
down as several stacks, but then something has to run them in order and carry each stack's
outputs into the next. A **project** does that natively: one `project.dcf` names the stacks,
a stack reads another one's outputs with `${stack.<key>.<output>}`, and `dam project ...` runs
the stacks in dependency order, reading those outputs from the upstream stack's state.

```bash
dam project validate                     # every stack, the references between them, the order
dam project plan                         # each stack against its state, in order
dam project apply                        # cost gate, then each stack in order
dam project apply access workloads       # just these stacks; upstream outputs come from state
dam project destroy                      # in reverse order
dam project state pull --redact --out snaps   # trusted job: snapshots + redacted vars
dam project plan --state-dir snaps            # pull request: no credentials at all
```

Single-stack commands still work: `dam plan stacks/app/stack.dcf` runs one stack, with the
stack references passed by hand (`--var stack.net.vpc_id=...`, or a vars file from
`dam project output --dcf`), and with the project's named types and state backend when the
project lists the stack (see [How a stack finds its project](#how-a-stack-finds-its-project)).

## The project file

```dcf
//@schema $dam/project
name = cloudlab
// Read by every stack, in order, before any --vars-file (keys a stack doesn't declare are ignored).
vars_files = [config/site.vars.dcf]
// Policy files every stack is checked against (plan, apply, destroy, policy).
policy = [policy/guardrails.dcf]
// The cost gate over the whole project, run before every plan and apply.
cost {
  prices = policy/prices.dcf
  approved = policy/approved.dcf
  phase = "stage-3"            // optional: a phase of the approved file
  max_ceiling = 60
}
// Input types every stack may name (`type = port`).
types {
  port { validation { condition { regex = "[0-9]+", min = 1024, max = 65535 }, message = "must be a TCP port from 1024 to 65535" } }
}
// The state backend of every stack without a state block of its own.
state {
  driver = s3
  bucket = cloudlab-state
  endpoint = "https://tor1.digitaloceanspaces.com"
  key = "cloudlab/${stack.key}.db"     // the default: "<name>/<stack key>.db"
  access_key = "${secret.state_access_key_id}"
  secret_key = "${secret.state_secret_access_key}"
  encryption_key = "${secret.dam_state_key}"
}
stacks {
  foundation {
    path = stacks/00-foundation/stack.dcf
    // Stand-in outputs for validate, policy and cost, which read no state.
    mock_outputs { vpc_id = "00000000-0000-4000-8000-000000000000", vpc_ip_range = "10.78.0.0/24" }
    // This stack's state object keeps its old name.
    state { key = "cloudlab/00-foundation.db", path = ".dam/00-foundation.db" }
  }
  access { path = stacks/10-access/stack.dcf }
  edge   { path = stacks/50-edge/stack.dcf, enabled = "${var.edge_enabled}" }
  report { path = stacks/90-report/stack.dcf, after = [access] }
}
```

| Field | Meaning |
| --- | --- |
| `name` | The project's name (required). |
| `vars_files` | Vars files every stack reads, in order; `--vars-file` adds more after them. They must exist. |
| `policy` | Policy files passed to every stack (`--policy` adds more). |
| `cost` | `prices` (required in the block), `approved`, `phase` and `max_ceiling`: the [cost gate](#the-cost-gate). |
| `types` | Named input types every stack may use: [Named input types](#named-input-types). |
| `state` | The state backend of every stack that has no `state` block: [Shared state backend](#shared-state-backend). |
| `stacks.<key>.path` | The stack file. |
| `stacks.<key>.after` | Stacks this one runs after although it reads none of their outputs. |
| `stacks.<key>.enabled` | `true` (default), `false`, or `"${var.NAME}"`: see [Switching stacks off](#switching-stacks-off). |
| `stacks.<key>.mock_outputs` | Placeholder outputs for the commands that read no state. |
| `stacks.<key>.state` | Fields over the project's `state` block for this stack (typically a fixed `key` and `path`). |

Paths are relative to the project file. A stack key is letters, digits and `_`; it is how
references name the stack (the stack's own `name` is what its state records). The stacks of a
project need distinct names. `$dam/project` is the schema (`dam schemas` installs it), so
`dcf check project.dcf` and the editor catch a misspelled field.

State paths in the stacks (`state { path = ".dam/x.db" }`) are relative to the working
directory, as for every dam command: run `dam project` from the directory the stacks expect,
usually the project's. `--project FILE` picks another project file (default `project.dcf`).

## Named input types

A project's `types` block declares input types once for all its stacks, exactly like a
stack's own [`types` block](stacks.md#named-input-types):

```dcf
// project.dcf
types {
  port {
    validation {
      condition { regex = "[0-9]+", min = 1024, max = 65535 }
      message = "must be a TCP port from 1024 to 65535"
    }
  }
  reserved_ranges {
    type = list
    default = []
    description = "CIDRs the VPC must not overlap"
    validation { condition { cidr = any }, message = "every reserved_ranges entry must be a CIDR" }
  }
}
```

```dcf
// stacks/20-telemetry/stack.dcf
inputs {
  siem_events_port { type = port, default = "1514" }
  reserved_ranges { type = reserved_ranges }
}
```

The named type gives the input its base type, its default, description and sensitivity
unless the input sets its own, and its validations before the input's own. A stack's own
`types` (often `types { use ../lib/types.dcf }`) win over the project's of the same name. An
unknown name is an error naming the input (`input 'siem_events_port': unknown type 'prot'
(built-in types: ...; named types: port, reserved_ranges)`).

## Shared state backend

A project's `state` block is the state backend of every stack that declares none, with the
object key (and the local file) derived per stack:

```dcf
state {
  driver = s3
  bucket = cloudlab-state
  region = us-east-1
  endpoint = "https://tor1.digitaloceanspaces.com"
  access_key = "${secret.state_access_key_id}"
  secret_key = "${secret.state_secret_access_key}"
  encryption_key = "${secret.dam_state_key}"
}
stacks {
  foundation { path = stacks/00-foundation/stack.dcf, state { key = "cloudlab/00-foundation.db" } }
  access     { path = stacks/10-access/stack.dcf }   // s3://cloudlab-state/cloudlab/access.db
  scratch    { path = stacks/99-scratch/stack.dcf }  // has its own state block: that one is used
}
```

- The block takes the fields of a stack's [`state` block](state.md#project-level-state-backend)
  (`driver`, `path`, `url`, `bucket`, `key`, `region`, `endpoint`, `encrypt`, `access_key`,
  `secret_key`, `encryption_key`). Strings may use `${stack.key}` (the stack's key in the
  project), `${stack.name}` (its `name`) and `${project.name}`.
- `key` defaults to `"<project name>/<stack key>.db"` (S3) and `path` (the local state file,
  or the S3 backend's local copy) to `".dam/<stack key>.db"`. A `key` or `path` written in the
  project's block must hold `${stack.key}` or `${stack.name}`, so two stacks never share an
  object by accident.
- `stacks.<key>.state { ... }` sets fields for one stack over the project's (a fixed `key`
  for a state object that already exists under another name, a different bucket). It may be
  given without a project `state` block.
- A stack's own `state` block wins whole: the project's is not merged into it.

The block is put into the stack as if the stack had written it, so everything about state
works unchanged: `--backend-config` and `DAM_STATE_S3_*` override it, the credentials are
`${secret.*}` references resolved when the backend opens (a literal credential is refused),
`dam project state lock-test` tests its endpoint, and snapshots record the stack as usual.

### How a stack finds its project

`dam project ...` hands its project to every stack it runs. A single-stack command (`dam plan
stacks/10-access/stack.dcf`, `dam state pull`, `dam state lock-test`, `dam apply plan.json`,
...) looks for the project itself, so a stack that relies on the project's state or types
still works on its own and never silently falls back to a local `.dam/state.db`:

1. `--project FILE`: that project, which must list the stack file;
2. otherwise the nearest `project.dcf` in the stack file's directory or above it, up to the
   repository root (the directory holding `.git` or `.jj`), whose `stacks` list the stack file
   (paths are compared after resolving them against the working directory).

A stack no project lists runs as a plain stack. A `project.dcf` on the way that does not parse
is an error (`... (the project file above stack 'stacks/net/stack.dcf'; fix it, or name another
with --project FILE)`): it might be the one holding the stack's state. When a single-stack
command uses the project's state block it says so on stderr:

```text
note: stack 'cloudlab-10-access' has no state block of its own: it uses the one of project 'cloudlab' (project.dcf, stack 'access'): s3://cloudlab-state/cloudlab/access.db
```

State paths stay relative to the working directory, so run single-stack commands from the
same directory as `dam project` (usually the project's).

## Stack references: `${stack.<key>.<output>}`

A stack reads another stack's output anywhere it can read an input:

```dcf
// stacks/10-access/stack.dcf
inputs {
  // An input whose default is a reference keeps its type and validation,
  // and can still be set by hand (--var vpc_id=...).
  vpc_id {
    default = "${stack.foundation.vpc_id}"
    use ../lib/inputs/uuid.dcf
  }
}
resources {
  connector {
    kind = do.droplet
    vpc_uuid = "${input.vpc_id}"
    tags = ["${stack.foundation.baseline_tag}", "${stack.foundation.connector_tag}"]
  }
}
```

References work as whole props, inside strings, as operands (`${input.on ?
stack.access.tag : ''}`), in validation conditions, and as an input's whole default. The key
must name a stack of the project and the output one that stack declares; anything else (a
typo, a missing output, a reference to itself, `${stack.a.b.c}`) fails `dam project validate`
and every other project command, naming the stack, the file and the reference.

A stack depends on every stack whose outputs it reads, and on the ones in its `after`. The
project runs stacks in that order (declaration order among stacks that are ready together),
and destroys them in reverse. A cycle is an error that names the stacks on it:

```text
error: project 'lab': the project's stacks depend on each other in a cycle: loop (after extra), extra (after loop)
```

Where the values come from:

| Command | Stack references read from |
| --- | --- |
| `validate`, `policy`, `cost` | the upstream stack's `mock_outputs` (no state is read) |
| `plan`, `apply`, `destroy`, `output`, `state pull` | the upstream stack's state: its S3 or postgres remote (read under its lock, released at once), else its local state file |
| `plan --state-dir DIR` | the upstream stack's snapshot in `DIR` (`<redacted>` values are unknown) |

`--var stack.KEY.OUTPUT=VALUE` overrides any of them. A reference with no value is an error
only where the stack needs it (an input default that is used, a prop of a resource that is
on), and it says why:

```text
error: stack 'app': input 'region' (default ${stack.net.region}): ${stack.net.region} has no value: stack 'net' has no state yet (s3://st/proj/net.db); apply it first (dam project apply net)
```

The other causes: the upstream stack is disabled; the output is **absent** (it names a resource
switched off by `when`, `count` or `for_each`; use a fallback, or switch the reader off too);
the output is **sensitive** (a stack reference never carries a sensitive value, in state, plans
or snapshots: read the secret where it is kept, e.g. `${secret.*}`); the upstream state
predates the output (apply the upstream again); no `mock_outputs` entry, for the commands that
use them.

Each reference is a hidden input of the stack named `stack.KEY.OUTPUT` (type `any`), so saved
plans record the values a plan read, and single-stack commands take them from `--var` or a
vars file. A declared input may not be named `stack`.

## Running

Every command takes stack keys to work on a subset (`dam project plan access`); without any,
it takes every stack. A subset runs in project order, and its stacks read the outputs of the
stacks outside it from their state. Each command prints a `==> KEY: ...` header before a stack
and a summary at the end:

```text
project cloudlab: plan
==> foundation: no changes
==> access: changes
==> edge: skipped (disabled: edge_enabled is false)
```

| Command | What it does |
| --- | --- |
| `dam project validate` | `dam validate` on every stack (with `mock_outputs`), and the references and order. |
| `dam project graph [--dot]` | The stacks in run order with what each reads from which. |
| `dam project policy [--json]` | `dam policy check` on every stack with the project's policy and `--policy`. Exit 3 on a denial. |
| `dam project cost [--approved F\|--ceiling N] [--phase NAME] [--max-ceiling N] [--json]` | The cost gate over the enabled stacks (below). |
| `dam project plan [--out DIR] [--detailed-exitcode] [--refresh=false] [--lock-test]` | The cost gate, then `dam plan --policy` per stack, continuing past a failed one. `--out DIR` saves `DIR/<key>.plan.json`. Exit 1 when a plan failed, 3 when policy denied one, 2 with `--detailed-exitcode` when any has changes. |
| `dam project plan --state-dir DIR` | Plans from redacted snapshots, with no credentials (below). |
| `dam project apply [--plans DIR] [--lock-test]` | The cost gate, then `dam apply --policy` per stack in order, each reading the outputs its upstream stacks just wrote. Stops at the first failure. |
| `dam project destroy [--lock-test]` | `dam destroy --policy` per stack in reverse order; stops at the first failure or denial. Refuses to destroy a stack while a stack outside the selection that reads it still has resources. |
| `dam project output [--dcf] [--state-dir DIR]` | Every stack's outputs. `--dcf` writes them as `stack.KEY.OUTPUT = value`: a vars file for single-stack commands. Sensitive outputs are not shown. |
| `dam project state pull [--redact --out DIR]` | Without `--redact`, copies each stack's remote state to its local copy. With it, writes the snapshots and redacted vars for `plan --state-dir`. |
| `dam project state lock-test` | `dam state lock-test` once per S3 endpoint and bucket the project's stacks use. |

Flags: `--var [KEY:]name=value` (`KEY:` scopes it to one stack, by key or stack name; an
unscoped one goes to every stack declaring the input; one nothing declares, and no `enabled`
reads, is an error), `--vars-file F` (repeatable, after the project's), `--policy F`,
`--backend-config K=V` (passed to the S3 stacks), `--pg-url`, `--policy-json`, and the
secret-source flags (`--secrets-file`, `--key-file`, `--key`). `--lock-test` runs the S3 lock
test before anything is planned, applied or destroyed.

### Reviewed plans

`dam project plan KEY --out DIR` saves the stack's plan, with the upstream outputs it read.
`dam project apply KEY --plans DIR` applies exactly those plans (with the project's policy
checked again, as `dam apply plan.json --policy` does). Each plan is applied only while the
upstream outputs it read are still what its upstream stacks output now; a plan made before an
upstream was applied again is refused:

```text
apply aborted: the saved plan of stack 'app' read ${stack.net.tier} = silver, and it is gold now (stack 'net' was applied since); plan again (dam project plan --out)
```

Saved plans already record their inputs, so `--plans` takes no `--var` or `--vars-file`, and
neither the vars files nor the cost gate are read again (the gate ran when the plans were made).

### Switching stacks off

`enabled = false` leaves a stack out of `cost`, `plan`, `apply`, `destroy`, `output` and
`state pull` (it is still validated and policy-checked, so it doesn't rot). `enabled =
"${var.NAME}"` reads `NAME` from `--var NAME=...`, then the vars files, then the default of
an input `NAME` some stack of the project declares; it must be `true` or `false`. A stack
reading a disabled stack's outputs gets the error above where it needs them. To destroy a
stack you switched off, switch it on for that run (`--var NAME=true`), or run
`dam destroy` on it.

## The cost gate

With a `cost` block, `dam project plan` and `dam project apply` first run `dam project cost`
over **every enabled stack** (the approval is per cloud, not per stack), and stop when it
fails. It is `dam cost` with every enabled stack, `cost.prices`, `cost.approved` (or
`--approved F` / `--ceiling N` for this run), the vars files, and the stack references from
`mock_outputs` (prices never depend on IDs). A disabled stack is not priced: it would not be
applied.

`cost.phase` names one of the approved file's [phases](policy.md#phases-several-approvals-in-one-file)
(`phases { NAME { ceiling, clouds { ... } } }`): the gate enforces that phase instead of the
file's top level, and says so (`cost gate PASSED (approved phase stage-3)`). `--phase NAME`
picks another one for a run (`dam project cost --phase edge` prices the proposal); `--approved
F` without `--phase` reads that file's top level, so the older one-file-per-phase layout
(`--approved policy/phases/edge.dcf`) keeps working.

`max_ceiling` is the hard limit on the approval itself (`--max-ceiling N` lowers it for a run,
never raises it): the gate fails
when the approved file's `ceiling` (or, without one, the sum of its active clouds' amounts) is
above it, so raising spend past it takes a reviewed change to the project file, not just to
`approved.dcf`. `dam cost --max-ceiling N` does the same for single stacks. See
[the cost gate](policy.md#the-cost-gate-dam-cost).

## Plans in pull requests: `state pull --redact` and `plan --state-dir`

The trusted job (it has the state credentials) writes, for every enabled stack that has state,
a redacted snapshot `DIR/<key>.snapshot.json` (as `dam state pull --redact`; data sources read
with the stack's vars and upstream outputs), and `DIR/vars.dcf`: the project's vars files
merged, holding only the keys some stack declares as an input or an `enabled` reads, each
`<redacted>` when any stack declares it sensitive or its name marks a secret (`password`,
`secret`, `token`, `api_key`, `private_key`). A stack with no state yet gets no snapshot.

```bash
dam project state pull --redact --out "$RUNNER_TEMP/dam-snapshots"   # trusted
dam project plan --state-dir dam-snapshots                           # pull request
```

`plan --state-dir` reads `DIR/vars.dcf` instead of the project's vars files (plus any
`--vars-file`), each stack's snapshot, and the upstream outputs from the upstream snapshots. It
contacts no state backend, provider, dial or secret source, and writes nothing under `.dam/`.
A stack without a snapshot, or whose upstream has none, is reported as skipped. Everything in
[snapshot plans](state.md#plans-in-pull-requests-redacted-state-snapshots) applies: they are
not authoritative, `dam apply` refuses their saved files, and redacted values never show as a
diff.

## Errors

| Situation | Error |
| --- | --- |
| A cycle of references or `after` | `the project's stacks depend on each other in a cycle: a (after b), b (after a)` |
| A reference to a stack the project lacks | `stack 'app' (stacks/app.dcf) reads ${stack.nett.net_id}, but the project has no stack 'nett' (its stacks: ...)` |
| An output the upstream doesn't declare | `... but stack 'net' (stacks/net.dcf) declares no output 'netid'` |
| Upstream never applied | `${stack.net.region} has no value: stack 'net' has no state yet (...); apply it first` |
| Absent / sensitive upstream output | `output 'off_id' of stack 'net' is absent (...)` / `output 'db_pw' of stack 'net' is sensitive, ...` |
| A saved plan older than its upstream | `the saved plan of stack 'app' read ${stack.net.tier} = silver, and it is gold now ...` |
| Destroying what another stack still reads | `stack 'app' depends on 'net' and still has resources; destroy it first` |
