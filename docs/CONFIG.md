# Configuration Schema

Every file dam reads is DCF, checked against a schema in [`schemas/`](../schemas/). dam
installs them into `~/.dam/schemas` (on first run, after an upgrade, or with `dam schemas`)
and registers the `$dam` prefix for `dcf check` and `dcf lsp`, so a file that starts with its
`//@schema` line gets completion, hover docs and diagnostics in the editor. `dam init` writes
that line for a new stack.

| Schema | File | Documented in |
| --- | --- | --- |
| `$dam/stack` | a stack (`infra.dcf`) | [Stacks](stacks.md), and the fields below |
| `$dam/project` | `project.dcf`: several stacks as one | [Projects](projects.md) |
| `$dam/policy` | `--policy` files | [Policy](policy.md) |
| `$dam/prices` | `dam cost --prices` tables | [Policy: the cost gate](policy.md) |
| `$dam/approved` | `dam cost --approved` spend approvals and phases | [Policy: phases](policy.md#phases-several-approvals-in-one-file) |

The props of each provider's kinds come from `providers/<name>.schema.dcf`, which
`$dam/stack` includes, so a stack's resources are checked by kind (see
[Providers](providers.md)). Besides the bundled providers', `dam schemas` installs the schema
of each `dam-provider-<name>` on `PATH` that publishes one, and `dam tf-schema` generates one
for a Terraform provider. Unknown fields are errors throughout.

## Stack fields

| Field | Meaning | See |
| --- | --- | --- |
| `name` | The stack's name (required). | |
| `state` | SQLite path (default `.dam/state.db`), `postgres://` URL, `s3://bucket/key`, or a `state { driver, ... }` table. | [State](state.md) |
| `providers` | Only for overrides: `dam-provider-<name>` binaries on `PATH` are found by themselves. | [Providers](providers.md#bundled-pure-dyn-provider-plugins) |
| `types` | Named input types (`type = port`). | [Named input types](stacks.md#named-input-types) |
| `inputs` | Typed inputs: `env = dev`, or `{ type, default, sensitive, validation }`. | [Typed inputs](stacks.md#typed-inputs-and-validation) |
| `locals` | Values the stack reuses (`${locals.NAME}`, `for_each = $locals.servers`). | [`${locals.NAME}`](stacks.md#localsname) |
| `data` | Read-only data sources (`${data.NAME.ATTR}`). | [Data sources](stacks.md#dynamic-resources-count-for_each-when-data-sources--moved-blocks) |
| `moved` | Address moves, so a rename does not destroy and recreate. | same |
| `modules` | Sub-stacks: see below. | |
| `resources` | Managed resources keyed by address: `kind`, meta-arguments, props. | [Stacks](stacks.md), [Providers](providers.md) |
| `outputs` | Stack outputs (`dam output`, `dam output --dcf` for desk). | [Getting started](getting-started.md#handing-off-to-desk) |

A resource's props are written flat next to `kind` (`bucket = "logs"`), or inside
`props { ... }` when one is named like a meta-argument (`count`, `depends_on`, `lifecycle`,
...). The expressions they may use are listed in
[Expressions](stacks.md#expressions--implicit-dag-ordering).

### Modules

A module is another stack file instantiated with its own inputs; its outputs read as
`${module.NAME.OUTPUT}`:

```dcf
modules {
  network {
    source = "./modules/vpc.dcf"
    cidr = "10.0.0.0/16"        // the module's input `cidr` (or inside `inputs { ... }`)
  }
}
resources {
  web {
    kind = aws.ec2_instance
    subnet_id = "${module.network.subnet_id}"
  }
}
```
