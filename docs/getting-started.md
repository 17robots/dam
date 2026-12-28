# Getting Started

Dam is a DCF-native Infrastructure as Code engine written in Dyn. It replaces Terraform and HCL with typed [DCF](https://17robots.github.io/dcf/) stacks, implicit DAG dependency ordering, live drift detection, AEAD-encrypted secrets, and bundled pure-Dyn provider plugins.

## Install

Install Dam (along with all 12 bundled provider plugins: `podman`, `ssh`, `cloudflare`, `aws`, `gcp`, `do`, `draw`, `desk`, `dial`, `door`, `deck`, and `tf`) via [mise](https://mise.jdx.dev/):

```bash
mise use -g github:17robots/dcf@latest github:17robots/dam@latest
dam --version
dam doctor
```

Prebuilt releases cover Linux x86_64, Linux arm64 and macOS on Apple Silicon. On Linux it needs glibc 2.34+ (Debian 12, Ubuntu 22.04, Raspberry Pi OS bookworm or newer) and `libsqlite3` and `libssl3`. Upgrade later with `dam self-update`.

On first run (and automatically after every upgrade), Dam installs its DCF schemas into `~/.dam/schemas` and registers the `$dam` prefix in `~/.config/dcf/prefixes.dcf` for `dcf check` and `dcf lsp`.

## Quickstart

### 5-Line Bare-Minimum Quickstart

Try Dam locally with zero cloud credentials or external plugins — save `stack.dcf`:

```dcf
//@schema $dam/stack
name = hello
resources {
  hello { kind = local.file, path = "./hello.txt", content = "hello from dam\n" }
}
```

Plan, apply, and tear down with an exact saved destroy plan:

```bash
dam plan stack.dcf --out plan.json && dam apply plan.json
dam plan stack.dcf --destroy --out destroy.plan && dam apply destroy.plan
```

### Starter Stack (`dam init`)

Scaffold a starter stack (supports `--cloud local|podman|aws|gcp|do` and `--backend local|s3|pg`; defaults to `podman` when `podman` is on `PATH`, otherwise `local`):

```bash
dam init infra.dcf --cloud podman
```

```dcf
//@schema $dam/stack
name = local-infra

inputs {
  release = v1
}

resources {
  app_net {
    kind = podman.network
    name = myapp_net
  }
  desk_env {
    kind = local.template_dcf
    path = "./generated/app_env.dcf"
    data {
      RELEASE = "${input.release}"
      OCI_NETWORK = "${ref.app_net.name}"
    }
  }
}

outputs {
  network = "${ref.app_net.name}"
}
```

`dam-provider-podman` is auto-discovered on `PATH` from `kind = podman.network` — no `providers` block required (override with `providers { ... }` whenever you want a custom binary path or remote HTTP endpoint).

Validate, preview the plan, apply, and inspect outputs:

```bash
dam validate infra.dcf
dam graph infra.dcf
dam plan infra.dcf --detailed-exitcode
dam apply infra.dcf
dam output --dcf
```

To check a stack before it reaches a cloud, write `*.test.dcf` files that plan and apply it
with mocked providers and assert on what comes out, and run them with `dam test`; see
[Testing stacks](testing.md).

## Handing Off to Desk

Any `local.template_dcf` resource (or `dam output --dcf`) emits plain typed DCF that [Desk](https://17robots.github.io/desk/) imports directly via `use "../generated/app_env.dcf"`. When `cluster.dcf` sets `infra = "../infra/dev.dcf"`, `desk apply deploy/dev.dcf --with-infra` runs `dam apply` automatically before reconciling workloads.
