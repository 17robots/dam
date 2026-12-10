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
| `$dam/test` | `*.test.dcf` files for `dam test` | [Testing stacks](testing.md) |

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
| `outputs` | Stack outputs (`dam output`, `dam output --dcf` for desk); `NAME { value, precondition }` checks one first. | [Getting started](getting-started.md#handing-off-to-desk), [Conditions](stacks.md#preconditions-postconditions-and-checks) |
| `checks` | Assertions about the stack that warn after plan and apply. | [Conditions](stacks.md#preconditions-postconditions-and-checks) |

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

A module's resources are planned under its name (`network/vpc`); a module may use modules
of its own.

#### Remote module sources

`source` may also name a tree fetched from elsewhere, pinned to exact bytes:

```dcf
modules {
  // A git repository at a tag, branch or commit; the path after `//` is the module's file.
  net { source = "git::https://git.example.com/infra/modules.git//net/vpc.dcf?ref=v1.4.0" }
  // An archive (.tar.gz, .tgz or .tar), pinned by its sha256.
  dns { source = "https://example.com/dns-2.0.0.tar.gz//dns?checksum=sha256:9f86d0...0a08" }
  // The same two, as tables.
  net2 {
    source { git = "git@git.example.com:infra/modules.git", ref = "3f2c1b9...", path = "net" }
  }
  dns2 {
    source { url = "https://example.com/dns-2.0.0.tar.gz", sha256 = "9f86d0...0a08", path = "dns" }
  }
}
```

- A git URL may be `https://`, `ssh://`, `git@host:path`, `file://` or an absolute local path; `ref`
  is a tag, a branch or a commit (none: the remote's default branch). An archive URL is
  `https://` (or `http://`: the sha256 is what is trusted) and must carry its sha256.
- The path names the module's `.dcf` file in the tree. A directory, or no path, means its
  `main.dcf`, else its `infra.dcf`. It may not leave the tree, and neither may a local
  `source` written inside a fetched module.

`dam modules get infra.dcf` fetches them (and the remote modules they use, at any depth)
into `.dam/modules/<hash>/` beside the stack, and writes `dam.lock` there:

```dcf
version = 1
modules = [
  {
    source = "git::https://git.example.com/infra/modules.git?ref=v1.4.0"
    commit = "3f2c1b9e5d..."          // what the ref resolved to
    hash = "sha256:6b1f..."           // of the fetched tree
  }
  {
    source = "https://example.com/dns-2.0.0.tar.gz"
    sha256 = "9f86d0...0a08"          // of the archive
    hash = "sha256:0c4e..."
  }
]
```

The tree hash is the sha256 of the list of the tree's files, in byte order of their
relative paths, each as `PATH NUL SHA256-HEX-OF-CONTENT NEWLINE`. Commit `dam.lock` and leave
`.dam/` out of version control.

Loading a stack never fetches anything. Every command that reads the stack (`validate`,
`plan`, `apply`, `dam project ...`) refuses a remote source that is not in `dam.lock`, one
whose cached tree is missing or no longer hashes to the locked value, and an archive whose
pinned sha256 is not the locked one, each time naming `dam modules get`. Once fetched, a
stack works offline.

`dam modules get` keeps a git source at its locked commit (a moved branch or tag waits) and
re-fetches only what is missing or changed; `dam modules get --update` moves every git
`ref` to its current commit. A changed archive URL or sha256 is fetched again, and refused
when the bytes are not the pinned ones. Modules the stack no longer uses leave `dam.lock`
and the cache.

Fetching runs nothing from the module: git runs with hooks off
(`core.hooksPath=/dev/null`), no submodules, no `ext::` transport and
`GIT_TERMINAL_PROMPT=0`, fetching into a fresh bare repository from which the tree is read
with `git archive`. The fetch uses your git configuration (credentials, proxies, URL
rewrites); `git archive` uses none of it, nor global or system attributes, so filters such
as git-lfs's smudge and `core.autocrlf` never change the tree: an LFS file is cached as its
pointer, the same on every machine. dam unpacks archives itself and refuses links, devices, absolute paths,
`..` and trees over 256 MiB or 20000 files. `dam init` only scaffolds a stack;
`dam modules get` is the one step that reaches the network for modules, so CI runs it
explicitly (or restores `.dam/modules` from a cache keyed on `dam.lock`).
