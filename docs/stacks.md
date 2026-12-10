# Stacks, DAGs & Lifecycle

A Dam stack declares typed `inputs`, `providers`, `resources`, and `outputs` in a single schema-validated DCF file (`//@schema $dam/stack`).

## Expressions & Implicit DAG Ordering

Reference inputs, secrets, and upstream resource outputs directly inside string properties:

- `${input.<name>}` — typed stack input (overridable via `--var k=v` or `--vars-file f.dcf`)
- `${secret.<name>}` — decrypted AEAD secret from state (never written in plaintext to state snapshots)
- `${data.<name>.<attr>}` — attribute from a read-only `data` source (queried live, never owned or destroyed)
- `${ref.<resource>.<attr>}` — output attribute from another resource (automatically adds a DAG edge!)
- `${stack.<key>.<output>}` — an output of another stack of the same [project](projects.md) (`dam project` reads it from that stack's state and runs that stack first; by hand, `--var stack.<key>.<output>=VALUE`)
- `${ref.<resource>.<attr> ?? <fallback>}` — the reference, or the fallback while the resource is switched off (see [Fallbacks](#reference-fallbacks))
- `${<cond> ? <then> : <else>}` — one of two values, picked by a bool (see [Conditionals](#list-values-and-conditionals))
- `${each.index}`, `${each.key}`, `${each.value}` — dynamic expansion variables inside `count` / `for_each` resources
- `${locals.<name>}` — a local's value inside a string, `${file('rel/path')}` — a file's text, verbatim, and `${template('rel/path')}` — a file's text with live tokens; all three are replaced when the stack loads (see [Cloud-init User Data](#cloud-init-user-data))

A literal `${` is written `$${`: `"echo $${HOME}"` renders as `echo ${HOME}`, which keeps shell
variables in `user_data` and templates intact. An escaped `$${ref.x.y}` is text, not a
reference, so it adds no dependency. Other `$` characters are left as they are.

A map input's keys are reachable with dots: `${input.tags.team}`.

### Reference fallbacks

A reference followed by `??` and a fallback, `${ref.R.ATTR ?? FALLBACK}`, uses the fallback
while its target is [switched off](#switched-off-resources-and-outputs) by `when`, `count` or
`for_each` (or, for `${data.N.ATTR ?? FALLBACK}`, by the data source's `when`):

```dcf
inputs {
  log_shipping = false
}

resources {
  shipper_token {
    kind = door.token
    when = "${input.log_shipping}"
    roles = [log-shipper]
  }
  connector {
    kind = do.droplet
    for_each = [a, b]
    name = "connector-${each.key}"
    region = tor1
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    user_data = """
      #!/bin/sh
      echo 'SHIPPER_TOKEN=${ref.shipper_token.token ?? ""}' > /etc/connector.env
      """
    tags = ["shipper-${ref.shipper_token.id ?? 'none'}"]
  }
}
```

- The fallback is a quoted string (`''` or `""`; inside a `"..."` DCF string write `''`, or
  `\"\"`), a number, `true`, `false`, a list (`[]`, `['a', input.role]`; only as a prop's whole
  value, see [below](#list-values-and-conditionals)), or another reference (`ref.`, `data.`,
  `input.`, `secret.`). Chains take the first target that is on:
  `${ref.primary.ip ?? ref.standby.ip ?? ''}`. A fallback string is plain text: `${` in it is
  not a token.
- The fallback is used **only** while the target is switched off. A name that is not declared
  at all is still `references unknown resource`, so a typo never falls back silently, and an
  attribute a known kind does not have is still an error in `dam validate`.
- While the target is on, the expression is the plain reference: it adds the dependency edge,
  shows as `<known after apply>` in a plan until the target is applied, and keeps a sensitive
  or ephemeral value sensitive (masked in plans, redacted in state). While it is off there is
  no edge and the fallback is used as written (a fallback reference keeps its own sensitivity).
- A string that is only `${... ?? N}` with a number or `true`/`false` fallback keeps that type:
  `port = "${ref.shipper.port ?? 9000}"` is the integer 9000 while `shipper` is off.
- `??` follows a `ref.` or `data.` reference. `dam validate` checks the stack as written, where
  every target counts as on (so the edge is drawn), then the expanded stack.
- In an output, `${ref.opt.path ?? 'none'}` is `none` while `opt` is off instead of absent.

### List values and conditionals

A prop whose whole value is one token keeps the type of what the token resolves to. A list or
map input, a list fallback or a list branch of a conditional gives a real list, so a typed list
prop needs no second input to keep in sync:

```dcf
inputs {
  log_shipping = false
  log_role = log-shipper
  web_tags { type = list, default = [web, prod] }
}

resources {
  connector {
    kind = door.connector
    name = conn-a
    roles = "${input.log_shipping ? [input.log_role] : []}"   // [log-shipper] or []
  }
  web {
    kind = do.droplet
    name = web
    region = tor1
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    tags = "${input.web_tags}"                                // a list, not "[web, prod]"
  }
}
```

A list fallback works the same way: `ids = "${ref.shipper.id ?? []}"` is `[]` while `shipper` is
off.

**Conditionals.** `${COND ? THEN : ELSE}`:

- `COND` is `true`, `false` or a reference (`input.`, `data.`, `ref.`, `each.`) whose value is a
  bool (`true`/`false`, or the strings `"true"`/`"false"`). Anything else is an error:
  `the condition 'input.log_role' of '${...}' must be a bool (true or false), got 'log-shipper'`.
  A `${secret.*}` condition is refused (`invalid condition 'secret.k'`).
- Each branch is a quoted string, a number, `true`/`false`, a reference, a list literal, or a
  `??` chain of those (`${input.on ? ref.a.ip ?? '' : ''}`). One `?` per token: a branch can't
  hold another conditional.
- A list literal is flat: `[]`, `[a-role, 'b c', 3, input.role, ref.shipper.id]` (bare words and
  quoted strings are strings). A list is allowed only as a prop's whole value; inside text
  (`"c-${on ? ['x'] : []}"`) it is an error, since a list has no text form.
- When the condition is known while planning (inputs, `each.*`, data sources that were read,
  literals), only the taken branch is used: only its references add dependency edges, and the
  other branch may name a switched-off resource. When it is not known yet (a `ref.` attribute
  that is `<known after apply>`), the value is unknown too, and the plan shows it as such.
  `dam validate` checks the stack as written, where both branches count, then the expanded one.
- Inside text a conditional gives text: `mode = "${input.log_shipping ? 'ship' : 'quiet'}-${each.key}"`.

**Schema checks of token values.** A provider's schema types its props (`door.connector`'s
`roles` is a list). A prop whose whole value is a token is checked against that type once the
token resolves, in `dam validate` (with the inputs known then) and again in `dam plan` and
`dam apply`. A value that is still unknown (`<known after apply>`, a secret) is checked when it
is known. A branch of the wrong type fails as
`resource 'connector' (door.connector): roles: expected list, found a string (once its tokens resolve)`.

### Nested references

The index of a reference may itself be a token, so one `for_each` resource can pick the
matching instance of another:

```dcf
resources {
  conn {
    kind = door.connector
    for_each = [a, b]
    name = "conn-${each.key}"
  }
  connector {
    kind = do.droplet
    for_each = [a, b]
    name = "connector-${each.key}"
    region = tor1
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    user_data = "TOKEN=${ref.conn[${each.key}].token}"
  }
  gateway_route {
    kind = door.target
    connector = "${ref.conn[${input.primary}].name}"
  }
}
```

During expansion dam replaces `${each.*}` and every known, non-sensitive `${input.*}` inside
a reference, so `connector[a]` depends on `conn[a]` alone. `dam validate` checks the stack as
written (a nested index depends on every instance) and, when `count`, `for_each` and `when`
expand from the inputs alone, the expanded stack too: `${ref.conn[c].token}` with
`for_each = [a, b]` fails there. A dot inside an instance key belongs to the address
(`${ref.web[a.example.com].ip}`). An escape still covers only its own `${`.

## Dynamic Resources (`count`, `for_each`, `when`), `data` Sources & `moved` Blocks

```dcf
data {
  ubuntu { kind = aws.ami, name_filter = "ubuntu-24.04" }
}

moved = [
  { from = old_vpc, to = main_vpc }
]

resources {
  main_vpc { kind = aws.vpc, cidr_block = "10.0.0.0/16" }

  subnet {
    kind = aws.subnet
    for_each { a = "10.0.1.0/24", b = "10.0.2.0/24" }
    vpc_id = "${ref.main_vpc.vpc_id}"
    cidr_block = "${each.value}"
    availability_zone = "us-east-1${each.key}"
  }

  worker {
    kind = aws.ec2_instance
    count = "${input.worker_count}"
    when = "${input.enable_workers}"
    name = "worker-${each.index}"
    ami = "${data.ubuntu.image_id}"
  }
}
```

### Switched-off resources and outputs

A resource that `when = false`, `count = 0` or an empty `for_each` leaves with no instances is
**switched off**. An output that names a switched-off resource (`opt_path = "${ref.opt.path}"`,
also `${ref.opt[*].path}`) is **absent**, not an error: DCF has no null value, so absent is the
closest form, and it composes with `--vars-file`.

- `dam apply` records the output as absent;
- `dam output` lists it as `# opt_path: absent (...)`, and `dam output opt_path` prints that line
  and exits 0;
- `dam output --dcf` leaves the key out and writes `// opt_path: absent (...)` in its place, so a
  downstream stack reading the file with `--vars-file` gets its input's default. Give such an
  input a default; without one the downstream stack fails with "missing required input".

The whole output is absent when any reference in it names a switched-off resource. A
*resource* that references a switched-off resource is still an error, and the message says the
target is switched off. To give such a reference a value while its target is off, write a
fallback: `${ref.opt.path ?? ''}` (see [Fallbacks](#reference-fallbacks)). An
output with a fallback is present.

### Conditional data sources

A data source takes `when` too, with the same values as a resource's (`true`/`false`, or a
string such as `"${input.aws_twin}"` that evaluates to `false`, `0`, `no` or nothing). A data source
whose `when` is false is **switched off**: it is not read, so its provider is never called and
needs no credentials. References to it follow the rules for switched-off resources:

```dcf
data {
  ami {
    kind = aws.ssm_parameter
    when = "${input.aws_twin}"
    name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
  }
}

resources {
  twin_vm {
    kind = aws.ec2_instance
    when = "${input.aws_twin}"     // switched off together with the lookup
    ami = "${data.ami.value}"
  }
}

outputs {
  twin_ami = "${data.ami.value}"  // absent while the twin is off
}
```

- an output that names it is absent (see above);
- a resource, or another data source, that is on and names it (in its props, `triggers`,
  `when`, `count` or `for_each`) is an error: `resource 'vm' references 'data.ami', which is
  switched off`. Give the resource the same `when` instead, or write a fallback:
  `ami = "${data.ami.value ?? 'ami-0abc'}"`;
- a data source's `when` may read inputs and data sources declared before it
  (`when = "${data.flag.value}"`). `dam validate` and `dam plan --refresh=false`, which read no
  data sources, decide from the inputs alone, and treat a `when` that needs a read as on.

## Typed Inputs and Validation

Inputs are `string`, `int`, `float`, `bool`, `duration`, `size`, `list` or `map`:

```dcf
inputs {
  zones = [a, b]                                  // shorthand: a list input, default [a, b]
  tags { type = map, default = { team = infra } } // a table declares; a map needs type = map
  region {
    type = string
    default = tor1
    validation {
      condition { regex = "[a-z]{3}[0-9]" }
      message = "region must be a DigitalOcean region slug such as tor1"
    }
  }
}
```

On the command line a list is `--var 'zones=[a, b]'` and a map `--var 'tags={ team = web }'`.

`validation` is one block or a list of blocks, each with a `condition` and a `message`. A
`condition` is a table of predicates that must all hold; there is no expression language.

| Predicate | Holds when the value |
| --- | --- |
| `regex = "..."` | matches the regular expression as a whole. Classes are written `[0-9]`, `[a-z]`; `\d`, `\w` and other backslash letters are refused. |
| `in = [a, b]` | is one of the listed values. |
| `min = N`, `max = N` | is a number (or numeric string) in the inclusive range. |
| `min_length = N`, `max_length = N` | has that many list items, map entries or string bytes. |
| `cidr = any \| ipv4 \| ipv6` | is a CIDR (a bare address counts as a /32 or /128) of that family. |
| `cidr_network = true` | is written as its network address (no host bits set). |
| `cidr_within = [ranges]` | lies inside one of the ranges. |
| `cidr_contains = [addresses]` | contains every listed address or network. |
| `cidr_overlaps = [ranges]` | overlaps at least one range. |
| `prefix_min = N`, `prefix_max = N` | has a prefix length in the range. |
| `distance { from, min, max, wrap }` | is a number or `"HH:MM"` time within `min`/`max` (inclusive) of `from`; see below. |
| `not { ... }` | does not meet the inner predicates (no nesting). |

On a list or map input, the value predicates apply to every element (or map value) and the
`*_length` predicates to the list or map. A CIDR predicate fails on a value that is not a
CIDR. Operands may reference other inputs, never secrets, refs or data:

```dcf
inputs {
  reserved_ranges = ["192.168.1.0/24"]
  gateway_port = 9201
  vpc_ip_range {
    type = string
    validation = [
      {
        condition { cidr_within = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"], cidr_network = true, prefix_min = 16, prefix_max = 28 }
        message = "vpc_ip_range must be a private /16 to /28 network address"
      }
      {
        condition { not { cidr_overlaps = "${input.reserved_ranges}" } }
        message = "vpc_ip_range overlaps a reserved range"
      }
    ]
  }
  gateway_cidr {
    type = string
    validation {
      condition { cidr = ipv4, prefix_min = 32 }
      message = "gateway_cidr must be one IPv4 address as a /32"
    }
  }
  gateway {
    type = string
    validation {
      condition { regex = "[A-Za-z0-9.-]+:${input.gateway_port}" }
      message = "gateway must be host:port with gateway_port"
    }
  }
}
```

`distance` compares two numbers, or two `"HH:MM"` times (00:00 to 23:59) in minutes:

- `from`: the value to measure from, usually another input (`"${input.reboot_time_b}"`), a
  literal, or a list (every item must be in range);
- `min`, `max`: the inclusive bounds, at least one of them. For times, a number of minutes or a
  duration (`30m`, `2h`);
- `wrap`: measure the shorter way around: `day` for times (23:50 and 00:10 are 20 minutes apart,
  not 1420), or a modulus such as `360`. Without it the distance is the plain difference.

```dcf
inputs {
  reboot_time_b = "04:00"
  reboot_time_a {
    type = string
    default = "03:00"
    validation {
      condition { distance { from = "${input.reboot_time_b}", min = 30, wrap = day } }
      message = "the connectors must reboot at least 30 minutes apart"
    }
  }
}
```

A failing `distance` adds the inputs and the distance it found to the line:

```
input 'reboot_time_a': the connectors must reboot at least 30 minutes apart (input 'reboot_time_a' and input 'reboot_time_b' are 20 minutes apart across midnight; needs at least 30)
```

The distance is left out when either input is `sensitive`. A value that is not a number or
time, or times compared with numbers, fails the condition with the reason.

Validations run whenever inputs resolve: `dam validate`, `plan`, `apply`, `cost` and
`policy check`. Every failing validation prints one line, `input 'NAME': MESSAGE`,
and the command exits 1. The value itself is never printed, so a sensitive input stays hidden.
Malformed conditions (an unknown predicate, a regex that does not compile, a literal CIDR that
does not parse, a `${secret.*}` operand) fail when the stack loads.

### Named input types

An input shape that several inputs share (a TCP port, an `HH:MM` time, a region slug) is
declared once in a `types` block and named by the inputs' `type`:

```dcf
types {
  port {
    type = string
    description = "a TCP port"
    validation {
      condition { regex = "[0-9]+", min = 1024, max = 65535 }
      message = "must be a TCP port from 1024 to 65535"
    }
  }
  reboot_time {
    validation {
      condition { regex = "([01][0-9]|2[0-3]):[0-5][0-9]" }
      message = "must be HH:MM (24-hour)"
    }
  }
}
inputs {
  siem_events_port { type = port, default = "1514" }
  connector_reboot_time {
    type = reboot_time
    default = "04:00"
    description = "when the connector reboots for updates"
    validation {
      condition { distance { from = "${input.workload_reboot_time}", min = 30, wrap = day } }
      message = "the hosts must reboot at least 30 minutes apart"
    }
  }
}
```

A named type has the fields of an input declaration: `type` (a built-in type, default
`string`), `default`, `description`, `sensitive` and `validation`. An input that names it
takes its base type, and its `default`, `description` and `sensitive` unless the input sets
its own; the validations **add up**: the type's run first, then the input's own, each printing
`input 'NAME': MESSAGE`. A named type can't build on another named type, nor be named after a
built-in type (`string`, `int`, ...).

Where the names come from:

- the stack's own `types` block, which may `use` a shared file:
  `types { use ../lib/types.dcf }` (the file holds `port { ... }  reboot_time { ... }`);
- the `types` block of the stack's [project](projects.md#named-input-types), when the stack
  runs in it or is found to belong to it (`dam project ...`, or a single-stack command on a
  stack file the nearest `project.dcf` lists). The stack's own types win over the project's of
  the same name.

A type name that is neither built in nor declared fails when the stack loads, naming the
input and the types it could have meant:

```text
invalid stack 'stacks/50-edge/stack.dcf':
12:20: input 'siem_events_port': unknown type 'prot' (built-in types: string, int, float, bool, duration, size, list, map; named types: port, reboot_time)
```

The expansion happens before the schema check, so the merged declaration is checked like
any other, and the `types` blocks are checked too (a misspelled predicate in a type's
condition fails when the stack, or the project declaring the type, loads). The `types` block itself is not part of the stack: changing an unused type doesn't
change the stack's hash, and a saved plan only goes stale when an input it uses changed.

## Saved Checksummed Plans (GitOps / PR Safety)

```bash
dam plan infra/prod.dcf --vars-file prod.vars.dcf --out prod.plan.json
# After PR review, apply that exact plan (aborts if stack or live state drifted!):
dam apply prod.plan.json
```

The plan file (format `dam-plan/v2`) records everything apply needs to reproduce the reviewed plan:

- the `--var` values and the inputs taken from `--vars-file` (with the vars file's path and SHA-256), so `dam apply plan.json` uses exactly those inputs. Passing `--var`, `--vars-file`, `--target` or `--replace` together with a plan file is refused.
- inputs declared `sensitive = true` are sealed with the state's master key (the one that encrypts state secrets), never stored in plaintext. A plan can only be applied against the state it was made with.
- every planned action and its props hash. Apply recomputes the plan and refuses to run if any action or hash differs (for example because a `${secret.*}` value changed since review).

A plan file in another format (such as an older release's `dam-plan/v1`) is refused; make the plan again with this dam.

### Plans from state alone (`--refresh=false`)

`dam plan --refresh=false` diffs the stack against state with no provider reads, so a pull
request can show a plan without cloud credentials:

- no provider plugin is started and no `data` source is read (`${data.*}` values are unknown);
- a `${secret.*}` dam can't resolve is unknown, not an error. A resource whose only unknown
  values are such secrets, and whose redacted props match state, counts as unchanged;
- drift and provider-side replacements are not shown, and the plan ends with
  `Note: not refreshed (--refresh=false) ...`; `--json` reports `"refreshed":false`.

The state backend is still read (an S3 or PostgreSQL backend needs its own credentials).
To plan with no backend access at all, plan against a redacted snapshot of the state with
`--state-file` (see [State](state.md#plans-in-pull-requests-redacted-state-snapshots)).

`dam plan --refresh=false --out plan.json` writes a plan of format `dam-plan/v2+unrefreshed`
with `"refreshed": false`. `dam policy check --plan` and `dam cost --plan` accept it, but
**`dam apply` refuses it**. Refusing is safer than refreshing first: the reviewed plan never
saw the live objects, so a refresh could apply changes nobody reviewed. The distinct format
makes older dam releases refuse it too. Apply a plan made with a refresh instead.

Dam validates the dependency graph at plan time, rejects cycles, applies in topological order, and destroys in reverse topological order. Inspect the graph with `dam graph infra.dcf` (or `--dot` for Graphviz).

## Stack-Relative Paths

All relative paths in `local.dir`, `local.file`, `local.template_dcf`, `local.exec` (`workdir`), and HTTP provider plugins (via the `base_dir` RPC field) resolve relative to the directory containing the `.dcf` stack file — so `dam apply infra/dev.dcf`, `cd infra && dam apply dev.dcf`, and `desk apply deploy/dev.dcf --with-infra` behave identically.

The objects land in the same place either way, but the path a `local.*` resource records
(its `path` output, its id) is the stack's directory as you named it joined with the
relative path: `./out.txt` after `cd infra && dam apply dev.dcf`, `infra/out.txt` after
`dam apply infra/dev.dcf`, and an absolute path when you named the stack by an absolute
path. Name a stack the same way every time (from its directory, as CI jobs and the
[SDKs](automation.md#the-sdks) do by default) when something reads those outputs.

## Cloud-init User Data

A prop whose value is a table with a `cloud_config` key (and, optionally, `max_bytes` and
`compress`) is
rendered as a [cloud-config](https://cloudinit.readthedocs.io/en/latest/reference/examples.html)
document: `#cloud-config`, a newline, then the table as YAML. Any prop can take one; the
schemas accept it for `do.droplet` and `aws.ec2_instance` `user_data` and `local.file`
`content`, and a kind without a schema takes it anywhere.

```dcf
inputs {
  door_version = "0.6.0"
  packages { type = list, default = [curl, "ca-certificates"] }
}
locals {
  use ../lib/cloud/head.dcf        // defines locals.head; paths inside are relative to it
  admin_key = "ssh-ed25519 AAAA... admin"
}
resources {
  web {
    kind = do.droplet
    name = web
    region = tor1
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    user_data {
      cloud_config = [
        $locals.head
        {
          packages = "${input.packages}"
          write_files = [
            { path = /usr/local/sbin/install-release, permissions = "0755", content = "${file('parts/install.sh')}" }
            { path = /etc/door/token, permissions = "0600", content = "${ref.conn.token}\n" }
          ]
          runcmd = [[/usr/local/sbin/install-release, door, "${input.door_version}"]]
        }
      ]
      max_bytes = 64KiB
    }
    sensitive = [user_data]
  }
}
```

**Fragments.** `cloud_config` is a table, or a list of tables merged in order: tables merge
key by key, lists append (so `users`, `write_files`, `runcmd` and `packages` from a shared head
and a role-specific fragment end up in one list), and a later scalar replaces an earlier one.
A key that is a list in one fragment and a table or scalar in another is an error that names
the key. Shared fragments live in their own DCF files, pulled in with `use` (usually inside
`locals`) and referenced as `$locals.name`. A `$locals.x` inside a used file is resolved after
every `use`, so a shared fragment can name values (`$locals.admin_key`) each stack supplies
differently.

**Tokens and masking.** Tokens inside the table resolve like any prop's (`${input.*}`,
`${ref.*}` with its DAG edge, `${secret.*}`, `${each.*}`), and a whole-value token keeps its
type: `packages = "${input.packages}"` is a YAML list. The document is rendered after the
tokens resolve, so substituted values are quoted correctly. A value marked sensitive or
ephemeral makes the whole rendered prop sensitive, and plans and state hold the masked
rendering (`<sensitive>`, `<ephemeral>`), never the value. Still mark the prop
`sensitive = [user_data]` when it carries a secret: that keeps it out of plan diffs entirely.

**The YAML.** The output is deterministic, in block style, two-space indented, keys in the
order written. A string is plain when YAML 1.1 (what cloud-init's PyYAML reads) would read it
back as the same string, single-quoted otherwise (`'0644'`, `'yes'`, `'30s'`, `'-1'`,
`'a: b'`), and double-quoted with escapes when it holds a control character, or a tab or line break it can't write as a block. A
multi-line string is a literal block (`|`, with `-`/`+` chomping and an indentation indicator
when needed), so a script reads as written. A list of one-line scalars inside a list is
written in flow style (`- [systemctl, enable, --now, door.service]`). DCF bools, integers and
floats become YAML bools and numbers; durations and sizes become strings. A bare word that
starts with `-` is a number in DCF, so write `"--now"`.

**`max_bytes`.** With `max_bytes` (a size such as `64KiB`, a byte count, or a token resolving to
either), plan and apply fail when the rendered document is bigger:
`cloud_config renders to 70123 bytes, over its max_bytes (65536 bytes)`. The check runs once
the document is known: a document that waits on an unknown `${ref.*}` is checked at apply.
Providers may also declare a limit per prop (see `limits` under `GET /info` in
[providers.md](providers.md#http-provider-protocol)); the DigitalOcean plugin declares 64 KiB
for `do.droplet` `user_data`, so an oversized one fails at plan time even without `max_bytes`.
The AWS plugin declares EC2's 16 KB (16384 bytes, counted before base64) for
`aws.ec2_instance` `user_data`.

**`compress = gzip`.** cloud-init reads gzip-compressed user data, which gets a large
cloud-config under EC2's 16 KB:

```dcf
user_data {
  cloud_config = $locals.connector_cloud_config
  max_bytes = 16KiB      // counts the gzip bytes
  compress = gzip
}
```

Only the provider gets the gzip bytes. Plans, plan diffs and state keep the readable YAML
(masked where it holds secrets), so a change still shows as a line diff. The gzip member
has no file name and a zero mtime, so the same text always gives the same bytes. With
`compress`, `max_bytes` and the provider's `limits` count the compressed bytes:
`cloud_config renders to N bytes, M gzip-compressed, over its max_bytes (4096 bytes)`.
Only a prop the provider takes as bytes may be compressed: it declares them as `binary` in
`GET /info` ([providers.md](providers.md#http-provider-protocol)), and dam sends their
base64 and names them in `binary_props`. The AWS plugin takes `aws.ec2_instance`
`user_data` (EC2's API is base64 anyway), and `local.file` writes `content` as the gzip
bytes. DigitalOcean's API takes `user_data` as a JSON string, so its plugin declares no binary
props and dam refuses the plan: `resource 'web' (do.droplet): user_data has compress = gzip,
but the do provider takes user_data only as text`. `compress` belongs on a whole prop; one
nested inside another value is an error. A plan made without a refresh starts no provider,
so it checks neither `limits` nor `binary`; the apply does.

**Plan diffs.** A changed multi-line string that isn't sensitive is shown as a line diff:

```
  ~ web: update local.file (c70105ce -> ad838b95)
      ~ content: 2 removed, 2 added (35 -> 35 lines)
          @@ line 28
          -       NAME=web
          +       NAME=api
```

at most 200 diff lines, after which the rest are counted (`... 12 more diff lines`).

### Including files: `file()` and `template()`

Scripts and config files stay in their own files and are read when the stack loads:

- `"${file('parts/install.sh')}"` is the file's text, **verbatim**: a `${...}` in it is text,
  never a dam token, so shell `${var}` expansions need no escaping. A whole value that is only
  the token becomes the file's text; inside a longer string the text is spliced in.
- `"${template('parts/env.tpl')}"` is the file's text as stack text: its `${input.*}`,
  `${ref.*}`, `${locals.*}` and other tokens are live, `$${` is a literal `${`, and it may use
  `file()` and `template()` itself (relative to the template; at most 8 deep).

The path is relative to the DCF file whose text holds the token (the stack, or the file it
`use`s; a `$locals.*` reference that copies the value elsewhere keeps the original anchor). It
must be a regular file inside the **project root**: the nearest directory above the stack that
holds `.git` or `.jj`; outside a repository, the working directory if the stack is under it,
else the stack's own directory. dam refuses absolute paths, `~`, `\`, paths that climb out of
the root, symbolic links anywhere on the way, files over 4 MiB, and text that isn't UTF-8 or
holds a NUL byte, so a stack can't read the runner's files into what it sends to a provider.
An included file is part of the stack: changing it changes the stack hash (and so invalidates
a saved plan), and its text is kept in state with the other props unless the prop is sensitive.

### `${locals.NAME}`

`${locals.NAME}` (also dotted: `${locals.door.version}`) puts a local's value into a string,
which `$locals.NAME` can't do: `"Automatic-Reboot-Time \"${locals.reboot}\";\n"`. A token that
is the whole value takes the local's value and type, including a list or table; inside longer
text the local must be a scalar. A local may itself hold `${locals.*}` tokens (at most 8 deep)
and other tokens, which resolve as usual afterwards, so a shared fragment can say
`${locals.reboot}` and each stack sets `reboot = "${each.value}"` or `reboot = "04:00"`.

`file()`, `template()` and `${locals.*}` are replaced while the stack loads, so they work in the
stack and the DCF files it uses, but not in `--var` or `--vars-file` values.

## Lifecycle Guardrails

Protect stateful resources and control replacement behavior with `lifecycle` and `sensitive`:

```dcf
resources {
  postgres {
    kind = aws.rds_instance
    identifier = pulse-prod-pg
    master_password = "${secret.db_master_password}"
    sensitive = [master_password]
    lifecycle {
      prevent_destroy = true
      ignore_changes = [instance_class]
    }
  }
  worker_ami {
    kind = draw.image
    recipe = "./images/worker.dcf"
  }
  worker_a {
    kind = aws.ec2_instance
    name = pulse-prod-worker-a
    ami = "${ref.worker_ami.artifact_id}"
    lifecycle {
      create_before_destroy = true
    }
  }
}
```

- **`prevent_destroy = true`**: blocks `dam destroy`, resource removal and replacements (`--replace`, or a change the provider can only make with a new object) until explicitly disabled.
- **`create_before_destroy = true`**: for a replacement (`-/+` in the plan: `--replace`, or a prop the provider declares it can't change in place, see [Replacements](providers.md#replacements)), provisions the new resource before tearing down the old one. If the old one cannot be deleted, apply fails and keeps it in state as a deposed record that later applies retry (see [State](state.md)).
- **`ignore_changes = [prop]`**: suppresses diffs for externally managed properties. Ignored props keep their previously applied values, including real values of secret-bearing props. Drift that a provider reports is still repaired unless every drifted key it lists (`drifted_keys`) is ignored.
- **`sensitive = [prop]`**: redacts values as `(sensitive)` in plan diffs (alongside automatic redaction of common secret keys like `*password*`, `*token*`, `*secret*`).

## Preconditions, Postconditions and Checks

A resource or data source may state, in its `lifecycle`, what must hold before and after
dam acts on it; an output what must hold before it is recorded; and the stack, in
`checks`, what should hold once it is applied:

```dcf
inputs {
  size = small
}
data {
  ami {
    kind = aws.ami
    name = "web-*"
    lifecycle {
      postcondition { value = "${self.architecture}", condition { in = [x86_64] }, message = "the image must be x86_64" }
    }
  }
}
resources {
  web {
    kind = aws.ec2_instance
    ami = "${data.ami.id}"
    lifecycle {
      precondition { value = "${input.size}", condition { in = [small, medium] }, message = "size must be small or medium" }
      postcondition = [
        { value = "${self.private_ip}", condition { cidr_within = ["10.0.0.0/8"] }, message = "web must get a private address" }
      ]
    }
  }
}
outputs {
  url {
    value = "https://${ref.web.public_dns}"
    precondition { value = "${ref.web.public_dns}", condition { min_length = 1 }, message = "web has no public name" }
  }
}
checks {
  prod_size {
    description = "production runs on medium machines"
    assert { value = "${input.size}", condition { in = [medium] }, message = "not a production size" }
  }
}
```

Each block (one, or a list) has a `value`, a `condition` and a `message`. There is no
expression language: `value` is any string with `${...}` tokens (inputs, `${ref.R.ATTR}`,
`${data.NAME.ATTR}`, `${module.M.OUTPUT}`, `${each.*}`, and in a postcondition
`${self.ATTR}`, the object's own output), and `condition` is a table of the
[validation predicates](#typed-inputs-and-validation), whose operands may reference only
`${input.NAME}` (and, in a resource with `count`/`for_each`, `${each.*}` and
`${count.index}`). The stack is refused when a block is malformed, names an unknown
predicate, or a precondition uses `${self...}`.

| Block | Checked | A failure |
| --- | --- | --- |
| resource `precondition` | by plan when its value is known; by apply before the resource is created, changed or read | fails the plan or apply; nothing is done to the resource |
| resource `postcondition` | by apply once the resource is created or changed (or found unchanged); by plan for a resource it leaves unchanged | fails the apply before anything that depends on the resource. The object exists, so it stays in state, and the error says so |
| data `precondition` / `postcondition` | before / after the read, by plan and apply | fails the plan or apply |
| output `precondition` | by plan when its value is known; by apply before outputs are recorded | fails the apply; outputs keep their previous values |
| `checks { NAME { assert } }` | after plan and after apply | prints `Warning: check 'NAME': MESSAGE (got 'VALUE')`, and adds `warnings` to `dam plan --json`; plan and apply still succeed |

The error names the object and quotes the value: `resource 'web': precondition failed: size
must be small or medium (got 'large')` (a sensitive value shows as `<sensitive>`). A value
that waits on a resource this plan creates or changes is known only after apply, so plan
leaves it to apply (a check says `known after apply`). Data sources are read before
resources, so their conditions may use inputs and other data sources. In `dam test`, a run
with `expect_error` matches a failed condition's message.

Conditions in a module's resources are checked as the module's (`resource 'network/vpc'`);
a module's own `outputs` preconditions and `checks` are not evaluated, only the root
stack's.

## Targeted Operations

Operate on a subset of resources or force replacement without touching the rest of the stack:

```bash
dam plan infra.dcf --target worker_a
dam apply infra.dcf --replace worker_a
dam destroy infra.dcf --target dns_staging
```

A base address also names all of its `count`/`for_each` instances (`--target web` covers `web[0]`, `web["eu"]`). An address that names nothing in the stack or state is an error rather than a silent no-op.

`--target` on `plan`/`apply` can also name an orphan, a resource still in state that the stack no longer declares. The plan then shows it as a destroy and apply deletes it, together with any other orphans recorded as depending on it (dependents first). Other orphans are left for a later untargeted apply.
