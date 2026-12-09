# Policy as Code and the cost gate

dam checks a stack against guardrails written in DCF before anything changes:

- **Static rules** look at the resources a stack declares (inputs resolved,
  `count`/`for_each` expanded): which kinds are allowed, which props must or
  must not hold which values, and what the items of a list prop (firewall
  rules, say) may contain.
- **Change rules** look at what a plan would do: deny a `destroy` or a
  `replace` of protected resources unless an address is allowlisted.
- **`dam cost`** prices a stack from a price table and fails when the planned
  monthly total of a cloud goes over its ceiling or approved value.

A policy is one or more `.dcf` files passed with `--policy` (repeatable; the
`DAM_POLICY_FILE` environment variable adds one more):

```bash
dam policy check infra.dcf --policy guardrails.dcf              # static rules only
dam policy check infra.dcf --policy guardrails.dcf --plan p.json   # + change rules on a saved plan
dam plan  infra.dcf --policy guardrails.dcf [--out p.json]     # static rules, then change rules on the plan
dam apply infra.dcf --policy guardrails.dcf                    # same, on the plan apply is about to run
dam apply p.json    --policy guardrails.dcf
dam cost  infra.dcf --prices prices.dcf --approved approved.dcf
```

| Command | Static rules | Change rules | Exit when a rule denies |
| --- | --- | --- | --- |
| `dam policy check <stack>` | yes | skipped (the report says so) | 3 |
| `dam policy check <stack> --plan <file>` | yes | against the saved plan's actions | 3 |
| `dam plan --policy` | before planning | against the computed plan; a denied plan is printed but not saved | 3 |
| `dam apply --policy` | before taking the state lock | inside apply, against the plan it is about to execute; nothing is changed when one denies | 3 |
| `dam import --policy` | yes | — | 3 |

`warn` violations are printed (to stderr for plan/apply) and never fail.
`dam destroy` does not evaluate change rules: it is the explicit whole-stack
teardown command.

## File layout

```dcf
//@schema $dam/policy
forbid_kinds = ["local.exec"]          // shorthand: deny these kinds outright

rules {
  "<name>" { ... }                     // one rule per block (quote names with dashes)
}

changes { forbid = ["destroy", "replace"] }   // shorthand change rule named "changes"
teardown_stacks = ["sandbox-*"]               // stacks that may be torn down whole
```

Unknown fields are errors (a misspelled `forbid_vaules` would otherwise be a
guardrail that silently never fires). `dam schemas` installs
`policy.schema.dcf`, `prices.schema.dcf` and `approved.schema.dcf` for
`dcf lsp`.

## Rule fields

| Field | Meaning |
| --- | --- |
| `kind` / `kinds` | Resource kinds the rule applies to; `aws.*` matches a prefix. Omitted: every kind. |
| `severity` | `deny` (default) or `warn`. |
| `message` | Shown before the detail of each violation. |
| `stacks` | Only these stack names (glob `*`). |
| `addresses` | Only these resource addresses (glob `*`; `web` also covers `web[0]`, `web["a"]`). |
| `except` | Allowlist: entries `{ stack = ..., address = ..., item { ... } }` the rule does not apply to (below). |
| `require_props` | Props that must be set. |
| `forbid_props` | Props that must not be set (`false` counts as unset; `[]` and `""` count as set — use `forbid { x = nonempty }` to allow empty values). |
| `require_values` (alias `require`) | `prop = value` (or a list) the resource must match. |
| `forbid_values` (aliases `forbid`, `forbid_any`) | `prop = value` (or a list): a match is a violation. |
| `each.<prop> { ... }` | Apply the predicates above (and `allow_only`) to every item of list prop `<prop>`. |
| `changes { forbid = [...] }` | Makes the rule a change rule (below). A change rule checks no props. |
| `when { tags = [...], props.<k> = ... }` | Change rules only: limits the rule to resources with one of these tags and/or these prop values ([below](#when-change-rules-for-some-resources)). |
| `unknown` | `deny` (default): a value not known at policy time fails the rule closed; `allow`: such values are skipped. See [Values not known at policy time](#values-not-known-at-policy-time). |

A rule with no predicates denies every matching resource (that is how
`forbid_kinds` works). Prop names may be dotted paths (`tags.owner`).

### Matching values

The value written in `require_values`/`forbid_values` is compared with the
prop's value as text (`443` equals `"443"`). A value may carry a prefix:

| Matcher | Matches |
| --- | --- |
| `prefix:public-` | text starting with `public-` |
| `contains:admin` | text containing `admin` |
| `glob:web-*` | text matching the glob (`*` any run of characters) |
| `wider_than:/8` | a CIDR block wider (a shorter prefix) than /8, IPv4 or IPv6: `0.0.0.0/0`, `10.0.0.0/7`, `::/0` |
| `wider_than:/8,/32` | the same, with its own length for IPv6: wider than /8 for IPv4, wider than /32 for IPv6 |
| `cidr_in:10.0.0.0/8` | a CIDR block (or address) inside `10.0.0.0/8`; never a block of the other family |
| `exact:nonempty` | the words `nonempty`, `glob:x` and so on, literally |

The CIDR matchers read the prop's text as a block: a bare address is a single
host (`/32` or `/128`), except `0.0.0.0` and `::`, which count as `/0`. Text
that is not an address (a tag, a security group id) never matches them, so a
`forbid` passes it and a `require` fails it. A value not known at policy time
(`"${ref.peer.ip}/32"`) fails closed, as below. A malformed matcher
(`wider_than:8`, `cidr_in:10.0.0.0` without a length) is an error when the
policy loads, never a rule that silently matches nothing.

```dcf
"no-wide-ingress" {
  kinds = ["do.firewall"]
  each.inbound_rules {
    forbid_any { source_addresses = ["wider_than:/16,/48"] }
  }
}
"admin-from-office" {
  kinds = ["aws.security_group"]
  each.ingress {
    require { cidr = "cidr_in:198.51.100.0/24" }
  }
}
```

Two values are special:

| Value | `require { x = ... }` | `forbid { x = ... }` |
| --- | --- | --- |
| `nonempty` | `x` must be set and not `""`, `[]` or `{}` | violation when `x` is set and not empty |
| `empty` | `x` must be unset or empty | violation when `x` is unset or empty |

Lists on either side:

| Prop holds | `forbid { x = v }` / `forbid { x = [v, w] }` | `require { x = v }` | `require { x = [v, w] }` |
| --- | --- | --- | --- |
| a scalar | violation if it matches `v` (or any listed value) | must match `v` | must match one of them |
| a list | violation if **any** element matches any listed value (list intersection) | must contain `v` | must contain **all** of them |

### Values not known at policy time

Some values aren't known when the policy runs: a `${ref.other.ip}` only known
after apply, a `${data.*}` source not yet read, or a `${secret.*}` dam can't
resolve where the check runs (no state store, dial or `DAM_SECRET_*`). Every
other prop is still evaluated, so an unresolved secret never hides the value
of an input next to it. A rule that depends on an unknown value fails closed:

```
[DENY] world (do.firewall @ fw outbound_rules[0]): property 'destination_addresses' value unknown at policy time: secret.gw_cidr (make it static, or set unknown = "allow" on the rule to skip unknown values)
```

- `forbid`: a known element that matches is a violation as usual; otherwise
  an unknown element (or an unknown part of a string, as in
  `"${ref.peer.ip}/32"`) denies.
- `require`: known elements that already satisfy the rule decide it (a list
  holding `"env:prod"` and an unknown tag passes `require { tags = "env:prod" }`);
  otherwise an unknown value denies. `nonempty`/`empty` on a list or table count
  its elements, known or not.
- `allow_only`: an item with unknown fields that fits an allowed entry on its
  known fields denies as unknown; one that fits no entry is not in the list.
- Props dam can't evaluate at all (an unknown input name, a `${each.*}` outside
  `count`/`for_each`) deny the resource under the rule `prop_resolution`.

`unknown = "allow"` on a rule skips unknown values and checks only the known
ones, element by element:

```dcf
"outbound-not-world-open" {
  kinds = ["do.firewall"]
  unknown = allow
  each.outbound_rules {
    forbid_any { destination_addresses = ["0.0.0.0/0", "::/0"] }
  }
}
```

### `each.<prop>`: rules for list items

```dcf
"inbound-not-world-open" {
  kinds = ["do.firewall"]
  each.inbound_rules {
    forbid_any { source_addresses = ["0.0.0.0/0", "::/0"] }
  }
}
```

`each.inbound_rules { ... }` is the same as `each { inbound_rules { ... } }`;
naming two props in one `each` makes one rule per prop. Every item of the list
is checked on its own, and violations name the item:
`[DENY] inbound-not-world-open (do.firewall @ fw inbound_rules[1]): ...`
(`"item": 1, "item_path": "inbound_rules[1]"` in JSON). A single table is
checked as one item; a scalar where a list was expected is a violation (the
rule fails closed). A resource without the prop has no items and passes.

`allow_only` (only inside `each`) is an exact-match allowlist: every item must
equal one of the listed entries.

```dcf
each.outbound_rules {
  allow_only = [
    { protocol = tcp, ports = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
    { protocol = udp, ports = "53", destination_addresses = ["0.0.0.0/0", "::/0"] },
  ]
}
```

Equality is field by field: lists compare as sets (order and duplicates do not
matter), a scalar equals a one-element list, scalars compare as text, and a
field that is missing on one side equals `""`, `[]` or `{}` on the other. Any
other extra field makes the item differ.

A value in an entry may be a [matcher](#matching-values), so one entry can
cover a family of items:

```dcf
each.inbound_rules {
  allow_only = [
    { protocol = tcp, ports = "glob:22*", source_addresses = ["cidr_in:10.0.0.0/8"] },
    { protocol = tcp, ports = "443", source_addresses = ["0.0.0.0/0", "::/0"] },
  ]
}
```

With patterns, a list field fits when every element of the item matches some
element of the entry and every element of the entry is matched by some
element of the item: `["10.1.0.0/16", "10.2.0.0/16"]` fits
`["cidr_in:10.0.0.0/8"]`, `["10.1.0.0/16", "0.0.0.0/0"]` does not, and `[]`
does not either. Patterns are read on the entry side only: an item whose
value happens to start with `glob:` is compared as text. Use `exact:` in an
entry for a literal value that looks like a matcher. Without patterns, an
entry names one exact item, as before.

### `except`: allowlists

```dcf
except = [
  { stack = "edge-web", address = "web_firewall" },                                    // the whole resource
  { stack = "edge-*", address = "lb_*" },                                              // globs
  { stack = "edge-web", address = "web_firewall", item { protocol = tcp, ports = "443" } },  // one list item
  { stack = "sandbox" },                                                               // a whole stack
]
```

`stack` and `address` are globs (`*`); either may be left out to mean any. A
base address covers its `count`/`for_each` instances. `item { ... }` (only on
`each` rules) narrows the exception to the items whose fields match, with the
same matching as `require`. The stack is the `name` of the stack file.

## Change rules

```dcf
rules {
  "protect-data" {
    kinds = ["do.spaces_bucket", "do.vpc"]
    changes { forbid = ["destroy", "replace"] }
    except = [ { stack = "access", address = "scratch_bucket" } ]
  }
}
changes { forbid = ["destroy"], kinds = ["do.droplet"], except = [ { address = "web" } ] }
teardown_stacks = ["sandbox-*"]
```

Actions: `create`, `update`, `replace` (an update that deletes and recreates
the object: `--replace`, or a change to a prop the provider declares it cannot
change in place, shown as `-/+` in plans; see
[Replacements](providers.md#replacements)), `destroy`, `move`, `drift_repair`. Forbidding
`destroy` also forbids `replace`, since a replacement deletes the old object.
Destroys and replacements in a stack named by `teardown_stacks` pass every
change rule. A violation names the action:
`[DENY] protect-data (do.spaces_bucket @ data [destroy]): ...` (`"action": "destroy"` in JSON).

### `when`: change rules for some resources

```dcf
rules {
  "protected-tag" {
    changes { forbid = ["destroy"] }
    when { tags = ["protected", "prefix:keep-"] }
  }
  "big-gold-volumes" {
    kinds = ["cloud.volume"]
    changes { forbid = ["replace", "destroy"] }
    when {
      props.size = "prefix:1"
      props.meta.tier = gold
    }
  }
}
```

`when` limits a change rule to the resources it describes:

- `tags` (a string or a list): the resource's `tags` prop holds one of them.
  `tags` may be a list (`["web", "protected"]`) or a table, where a key
  (`protected`) or `key=value` (`env=prod`) counts as a tag. Each entry may
  be a [matcher](#matching-values).
- `props.<path> = value`: the prop matches, with the semantics of `require`
  (dotted paths reach into tables; a list of values means any of them).
- Every condition must hold. A resource outside the scope passes the rule.

Which props are checked depends on the action:

| Action | Props `when` sees |
| --- | --- |
| `create` | the desired props (the stack file) |
| `update`, `replace`, `move`, `drift_repair` | the props stored in state for the object as it is now |
| `destroy` | the stored props |

So a protected resource can't be destroyed by first dropping its tag: removing
the resource, or editing away the tag in the same change, is still checked
against what the object carries now. Only stored props count; dam never falls
back to the new config for an existing object.

When the props aren't known (no state store where the check runs, no stored
row, a value only known after apply), the resource counts as in scope and the
rule applies (fails closed):

```
[DENY] protected-tag (cloud.vm @ d [destroy]): the plan would destroy this resource, which policy forbids for resources in the rule's `when` scope; its props are not known at policy time (for a saved plan, pass --state ...), so the rule applies
```

`unknown = "allow"` on the rule skips such resources instead. `dam policy
check --plan p.json` opens the stack's state (or `--state`) to read the stored
props; `dam plan/apply/destroy --policy` use the state they run against.

`dam destroy --policy p.dcf` checks the change rules against every resource it
is about to destroy (`teardown_stacks` and `except` apply) before it deletes
anything; one deny destroys nothing and exits 3.

Change rules need a plan. `dam policy check` without `--plan` evaluates only
the static rules and prints `note: N change rule(s) skipped`. With
`--plan p.json` (a file from `dam plan --out`) it checks the plan's actions;
the plan must have been made from the stack file as it is now, and its own
`--var`/`--vars-file` inputs are used unless you pass new ones (sealed
sensitive inputs need `--state` with the state the plan was made against).
`dam plan --policy` and `dam apply --policy` check the plan they compute;
apply checks the very plan it executes, after taking the state lock.

## Output

Text, one line per violation, then a summary:

```
[DENY] inbound-not-world-open (do.firewall @ connector_firewall inbound_rules[1]): inbound rule opens the port to the whole internet (property 'source_addresses' has forbidden value '0.0.0.0/0')
[DENY] outbound-access (do.firewall @ connector_firewall outbound_rules[1]): item {protocol = udp, ports = 1-65535, destination_addresses = [0.0.0.0/0]} is not in the allow_only list
policy check FAILED: 5 resource(s), 5 rule(s), 2 deny, 0 warn
note: 1 change rule(s) skipped: no plan to check (pass --plan FILE, or use --policy with dam plan/apply)
```

`--json` (`--policy-json` on plan/apply/import):

```json
{"ok":false,"stack":"access","checked_resources":0,"checked_rules":5,"denies":1,"warns":0,
 "plan_checked":true,"checked_changes":2,"change_rules_skipped":0,
 "violations":[{"rule":"protect-network-and-data","severity":"deny","stack":"access","address":"vpc",
   "kind":"do.vpc","item":null,"item_path":"","action":"destroy","message":"..."}]}
```

`item` is the list index for `each` rules (else `null`), `action` the planned
action for change rules (else `""`). Values from sensitive inputs, secrets, or
props that look secret are shown as `<sensitive>`.

## Worked example: firewall and destroy guardrails

The four guardrails below are the ones a team running DigitalOcean firewalls
from Terraform enforced with Spacelift Rego plan policies, written as one dam
policy for `dam-provider-do` stacks. Prop names are the provider's
(`inbound_rules`/`outbound_rules`, `ports`, `source_addresses`, `source_tags`,
...; see [the `do.firewall` kind](providers.md#firewall-rules)). The provider
also accepts Terraform's `port_range` as an alias of `ports`, but a policy
compares props as they are written, so write rules and stacks with the same
spelling: `ports` here. `scripts/smoke_digitalocean.sh` runs this policy
against a DigitalOcean stack.

```dcf
//@schema $dam/policy
rules {
  // 1. No inbound rule open to the whole internet, unless allowlisted for
  //    this stack + firewall (and, here, only for the HTTPS rule).
  "inbound-not-world-open" {
    kinds = ["do.firewall"]
    each.inbound_rules {
      forbid_any { source_addresses = ["0.0.0.0/0", "::/0"] }
    }
    except = [
      { stack = "edge-web", address = "web_firewall", item { protocol = tcp, ports = "443" } },
    ]
    message = "inbound rule opens the port to the whole internet"
  }

  // 2. Inbound sources must be tags only (no addresses, droplets, load
  //    balancers or Kubernetes clusters), unless allowlisted.
  "inbound-tag-scoped" {
    kinds = ["do.firewall"]
    each.inbound_rules {
      require { source_tags = nonempty }
      forbid {
        source_addresses = nonempty
        source_droplet_ids = nonempty
        source_load_balancer_uids = nonempty
        source_kubernetes_ids = nonempty
      }
    }
    except = [
      { stack = "edge-web", address = "web_firewall", item { protocol = tcp, ports = "443" } },
    ]
    message = "inbound rules must be tag-scoped"
  }

  // 3. Outbound rules must exactly match the stack's allowlist ...
  "outbound-access" {
    kinds = ["do.firewall"]
    stacks = ["access"]
    addresses = ["connector_firewall"]
    each.outbound_rules {
      allow_only = [
        { protocol = tcp, ports = "443", destination_addresses = ["0.0.0.0/0", "::/0"] },
        { protocol = udp, ports = "53", destination_addresses = ["0.0.0.0/0", "::/0"] },
      ]
    }
  }
  // ... and no other firewall may reach the whole internet.
  "outbound-not-world-open" {
    kinds = ["do.firewall"]
    each.outbound_rules {
      forbid_any { destination_addresses = ["0.0.0.0/0", "::/0"] }
    }
    except = [ { stack = "access", address = "connector_firewall" } ]
  }

  // 4. No destroys or replacements of network and data resources, except
  //    allowlisted addresses (and the teardown stacks below).
  "protect-network-and-data" {
    kinds = ["do.firewall", "do.vpc", "do.reserved_ip", "do.spaces_bucket"]
    changes { forbid = ["destroy", "replace"] }
    except = [ { stack = "access", address = "scratch_bucket" } ]
    message = "a human must add this address to the destroy allowlist in a reviewed change"
  }
}

// Stacks that may be torn down whole (their destroys and replacements pass).
teardown_stacks = ["sandbox-*"]
```

A plan that removes the VPC is refused, and nothing is saved:

```
$ dam plan net.dcf --policy guardrails.dcf --out p.json
[DENY] protect-network-and-data (do.vpc @ vpc [destroy]): a human must add this address to the destroy allowlist in a reviewed change (the plan would destroy this resource, which policy forbids)
policy check FAILED: 0 resource(s), 5 rule(s), 1 deny, 0 warn, 2 planned change(s)
...
plan rejected by policy change rules (no plan file written)
```

(`scratch_bucket`, removed in the same plan, is allowlisted.) Differences from
the Rego original worth knowing: "whole internet" here is the exact list you
write (add `"0.0.0.0/1"` and friends to it if you need to catch wide prefixes
too); an `allow_only` entry is one exact rule, not one entry per set of ports;
and allowlists live in the policy file, keyed by stack name and address,
rather than in a separate data document.

## The cost gate: `dam cost`

```bash
dam cost <stack.dcf>... --prices prices.dcf [--plan saved-plan.json]
         [--ceiling N | --ceiling <cloud>=N ... | --approved approved.dcf [--phase NAME]]
         [--max-ceiling N] [--var [STACK:]k=v] [--vars-file f.dcf]... [--state PATH] [--json]
```

`dam cost` prices every resource of the given stacks and reports, per cloud,
the current monthly total (the stack's rows in the local state file) and the
planned total (the stack's resources, inputs resolved and `count`/`for_each`
expanded). The cloud is the kind's prefix: `do.droplet` is `do`,
`aws.ec2_instance` is `aws`. Prices never depend on secrets, so `dam cost`
needs none: each `${secret.*}` is a placeholder. With several stacks, an
unscoped `--var` goes to every stack that declares that input (an error when
none does) and `--var STACK:key=value` to the stack named `STACK` only;
`--vars-file` may be repeated, later files overriding earlier ones.

With `--plan p.json` (one stack), the planned total follows the saved plan: a
resource the plan destroys is not counted, one it creates or updates is
counted at its new props, and one the plan does not touch (outside
`--target`) keeps its current price. The plan's inputs are used unless you
pass new ones.

It exits 1 when:

- a cloud's planned total is above its ceiling (`--ceiling do=29`) or its
  approved total (`--approved`);
- the planned total over all clouds is above `--ceiling N` or the approved
  file's `ceiling`;
- with `--approved`: a cloud plans spend but has no entry, an `active = false`
  cloud plans spend, or the active clouds' approvals add up to more than
  `ceiling`;
- a resource of a priced kind has a selector value that is not in the table
  (and no `default`): a gap in the price table is a failure, never $0.

- with `--max-ceiling N`: the approval itself is above N (the approved file's
  or `--ceiling` total, or without one the sum of the active clouds' approved
  amounts). It is the hard limit a reviewer raises in a separate change: the
  workflow or the project file (`cost.max_ceiling`) holds it, not
  `approved.dcf`.

A [project](projects.md#the-cost-gate) runs this gate over all its enabled
stacks before every `dam project plan` and `apply` (`dam project cost` on its
own).

Resources of a kind with no price count as 0 and are listed as
`unpriced`. Without `--ceiling`/`--approved` it only reports (exit 0). Usage
errors exit 2. `dam cost` reads the local state file; for remote state, pull
it first.

### `prices.dcf`

```dcf
//@schema $dam/prices
// Illustrative DigitalOcean list prices (USD per month). Check your own account's
// prices before relying on them: they differ by region, account and date.
currency = USD
prices {
  "do.droplet" {
    by = size
    table {
      "s-1vcpu-1gb" = 6.00
      "s-1vcpu-2gb" = 12.00
      "s-2vcpu-2gb" = 18.00
      "s-2vcpu-4gb" = 24.00
      "s-4vcpu-8gb" = 48.00
    }
  }
  // Free while attached to a droplet, charged while it sits unassigned.
  "do.reserved_ip" { by = droplet_id, assigned = 0, unassigned = 5.00 }
  // Flat monthly fee covering 250 GiB stored and 1 TiB out.
  "do.spaces_bucket" { flat = 5.00 }
  "do.firewall" { flat = 0 }
  "do.vpc" { flat = 0 }
}
```

| Entry field | Meaning |
| --- | --- |
| `flat = N` | Every resource of the kind costs N. |
| `by = <prop>` + `table { value = N }` | The price of the prop's value; `default = N` prices values not in the table. |
| `by = <prop>` + `assigned = N` + `unassigned = N` | Price when the prop is set / unset or empty. |
| `quantity = <prop>` | Multiply by an integer prop (`node_count`). |

Exactly one of `flat`, `table`, or `assigned`/`unassigned` per kind. Kinds
are exact or `prefix.*`. Amounts are non-negative with at most two decimals
(they are kept in cents, so the number enforced is the one a reviewer reads).

### `approved.dcf`

```dcf
//@schema $dam/approved
ceiling = 30.00
reason = "Two connectors, the workload host and the state bucket"
decided = "2026-12-08"
clouds {
  do { approved = 29.00, reason = "connectors $12 + workload $12 + bucket $5" }
  aws { approved = 21.00, active = false, reason = "the AWS twin runs only while DO is torn down" }
}
```

A cloud entry may also be a bare number (`do = 29.00`). Keep the file in the
repository: raising a number is then a reviewed diff with its reason next to
it.

#### Phases: several approvals in one file

Spend that grows in phases (a first stage, then a second site, then an edge
tier) can keep every phase's approval in the one file, each under a name:

```dcf
//@schema $dam/approved
// The top level is the approval enforced when no phase is named.
ceiling = 30.00
reason = "stage-3: connectors only"
clouds {
  do { approved = 12.00, reason = "two s-1vcpu-1gb connectors" }
  aws { approved = 21.00, active = false }
}
phases {
  "stage-3-full" {
    ceiling = 30.00
    reason = "connectors, workload host and its bucket"
    decided = "2026-12-08"
    clouds {
      do { approved = 29.00, reason = "connectors $12 + workload $12 + bucket $5" }
      aws { approved = 21.00, active = false }
    }
  }
  edge {
    ceiling = 35.00
    clouds {
      do = 35.00
      aws { approved = 21.00, active = false }
    }
  }
}
```

`dam cost ... --approved approved.dcf --phase edge` enforces the phase `edge`
instead of the top level; a project names its phase with `cost.phase` (and
`dam project cost --phase NAME` overrides it for a run). A phase has the
fields of the top level (`ceiling`, `clouds`, `reason`, `decided`) and is the
whole approval when selected: nothing is merged in from the top level or
another phase. Every phase is checked whichever one is selected, so a typo in
a proposal fails the gate too. A file may hold only `phases`; then a phase must
be named (`approved 'a.dcf': holds only phases (stage-3-full, edge): pick one
with --phase NAME`). An unknown name lists the file's phases. The report says
which phase it enforced (`cost gate PASSED (approved phase edge)`, and
`"phase"` in `--json`). `--max-ceiling` checks the selected phase.

Moving to the next phase is then a one-line reviewed change (`cost.phase`, or
the workflow's `--phase`) instead of copying a file over `approved.dcf`. The
older layout, one approved file per phase (`--approved policy/phases/edge.dcf`),
works as before.

### Example run

For a stack with two `s-1vcpu-1gb` connectors, one `s-1vcpu-2gb` workload
droplet, a Spaces bucket and a firewall (the prices are the illustrative ones
above):

```
$ dam cost infra.dcf --prices prices.dcf --approved approved.dcf
monthly cost (USD), current -> planned:
  access connector[0] (do.droplet): - -> 6.00  [size=s-1vcpu-1gb]
  access connector[1] (do.droplet): - -> 6.00  [size=s-1vcpu-1gb]
  access workload (do.droplet): - -> 12.00  [size=s-1vcpu-2gb]
  access state_bucket (do.spaces_bucket): - -> 5.00  [flat]
  access connector_firewall (do.firewall): - -> 0.00  [flat]
cloud do: current 0.00, planned 29.00 (+29.00), approved total 29.00 OK
cloud aws: current 0.00, planned 0.00 (+0.00), approved total 21.00 (inactive) OK
total: current 0.00, planned 29.00 (+29.00), ceiling 30.00
cost gate PASSED
```

Resizing the workload droplet to `s-2vcpu-2gb` fails the gate:

```
cloud do: current 0.00, planned 35.00 (+35.00), approved total 29.00 OVER
...
FAIL: cloud do: planned 35.00 USD is above the approved total 29.00
FAIL: planned total 35.00 USD is above the ceiling 30.00
cost gate FAILED
```

`--json` gives the same in one object for CI:

```json
{"ok":true,"currency":"USD","limit_source":"ceiling","phase":"","stacks":["access"],
 "total":{"current":0.00,"planned":29.00,"delta":29.00,"limit":null},
 "clouds":[{"cloud":"do","current":0.00,"planned":29.00,"delta":29.00,"limit":29.00,"active":true,"ok":true}],
 "resources":[{"stack":"access","address":"connector[0]","kind":"do.droplet","cloud":"do",
   "current":null,"planned":6.00,"basis":"size=s-1vcpu-1gb","status":"priced","error":""}, ...],
 "problems":[]}
```

`status` is `priced`, `unpriced` (counted as 0) or `error` (a priced kind
whose value has no price; listed in `problems`). `limit_source` is
`ceiling`, `approved` or `""` (report only), and `phase` the approved file's
phase that was enforced (`""` for its top level).

In CI, run the gate on the plan that will be applied:

```bash
dam plan infra.dcf --policy guardrails.dcf --out plan.json
dam cost infra.dcf --prices prices.dcf --approved approved.dcf --plan plan.json
dam apply plan.json --policy guardrails.dcf
```
