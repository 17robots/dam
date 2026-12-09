# Dam Configuration Guide (`infra.dcf` Stacks)

`dam` stacks are written in **DCF** (typed, schema-checked configuration). Every stack is validated against [`schemas/`](../schemas/) and supports live autocomplete, hover docs, and inline diagnostics via `dcf lsp`.

---

## 1. Enable Live Editor Autocomplete (`dcf lsp`)

Install `dam`'s core + provider schemas once:
```bash
dam schemas
# -> writes ~/.dam/schemas/{stack,input,provider,resource,policy,prices,approved}.schema.dcf
# -> writes ~/.dam/schemas/providers/{podman,aws,gcp,do,cloudflare,ssh}.schema.dcf
```

Add `//@schema` on line 1 (added automatically by `dam init`):
```dcf
//@schema $dam/stack
```

---

## 2. Top-Level `infra.dcf` Reference

```dcf
//@schema $dam/stack
name = prod-infra            // required: stack identifier
state = ".dam/state.db"      // SQLite path or postgres:// URL (or full `state { driver, path, url }`)

// Optional: dam-provider-<name> binaries on PATH are auto-discovered.
// Use `providers { ... }` only for custom paths, args, or remote HTTP providers:
providers {
  custom = "http://127.0.0.1:18999"
}

inputs {
  // Shorthand scalars infer type automatically; use a full table for required/sensitive/description:
  env = dev
  region = us-east-1
  count = 2
  token { type = string, sensitive = true }   // masked in plan/logs
  zones = [a, b]                              // list input; `type = map` for tables
  region_slug {
    type = string
    default = tor1
    validation {                              // regex, in, min/max, *_length, cidr_*, prefix_*, distance, not
      condition { regex = "[a-z]{3}[0-9]" }
      message = "region_slug must be a region slug such as tor1"
    }
  }
}

resources {
  // Write provider properties flat directly on the resource (or inside explicit `props { ... }`):
  // uploads { kind = aws.s3_bucket, bucket = "my-bucket", region = "${input.region}" }
}

outputs {
  // output_name = "${ref.<resource>.<attr>}"
}
```

### Interpolation Expressions
`dam` resolves three expression forms inside `props` and `outputs`:
- **`${input.<name>}`** — typed stack input (overridable via `--var k=v` or `--vars-file vars.dcf`).
- **`${ref.<resource>.<attr>}`** — output attribute of another resource; automatically adds a DAG dependency edge and is **statically validated** during `dam validate`! The index may be a nested token: `${ref.conn[${each.key}].token}`, `${ref.conn[${input.which}].token}`.
- **`${secret.<name>}`** — AEAD-encrypted secret stored via `dam secret set <name> <value>` (never stored in plaintext in state or outputs).

---

## 3. Built-In `local.*` Resources (Zero Plugins Needed)

| Kind | Props | Outputs |
|---|---|---|
| **`local.dir`** | `path` | `path` |
| **`local.file`** | `path`, `content` | `path`, `sha256` |
| **`local.template_dcf`** | `path`, `data { ... }` (emits valid `.dcf` for `desk` `use`) | `path`, `sha256` |

---

## 4. Official Provider Plugins (`kind = plugin`)

With `kind = plugin`, `dam` automatically picks a free port, launches the plugin binary for the duration of `plan`/`apply`/`refresh`/`destroy`, waits for `/health`, and shuts it down cleanly on exit.

### `dam-provider-podman`
| Kind | Key Props | Outputs |
|---|---|---|
| **`podman.network`** | `name`, `subnet?` | `name`, `driver` |
| **`podman.volume`** | `name` | `name`, `mountpoint` |
| **`podman.image`** | `tag`, `context`, `dockerfile?`, `build_args?`, `push?` (`false`), `tls_verify?` (`true`) | `tag`, `id`, `context_hash`, `pushed` |
| **`podman.container`** | `name`, `image`, `network?`, `ports?`, `env?`, `volumes?`, `cmd?` | `name`, `image`, `container_id`, `status` |

### `dam-provider-aws` (Pure-Dyn AWS Signature V4)
Reads `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` (and optional `endpoint` for LocalStack/MinIO).

| Kind | Key Props | Outputs |
|---|---|---|
| **`aws.s3_bucket`** | `bucket`, `region` (`us-east-1`), `endpoint?` | `bucket`, `region`, `arn` |
| **`aws.ec2_instance`** | `name`, `ami`, `instance_type` (`t3.small`), `region`, `subnet_id?`, `key_name?`, `desk_server?`, `desk_token?`, `desk_labels?`, `endpoint?` | `instance_id`, `name`, `ip`, `region` |
| **`aws.rds_instance`** | `identifier`, `engine` (`postgres`), `instance_class` (`db.t3.micro`), `master_username?`, `master_password?`, `region`, `endpoint?` | `identifier`, `endpoint`, `port`, `engine` |
| **`aws.route53_record`** | `zone_id`, `name`, `type` (`A`), `value`, `ttl` (`300`), `endpoint?` | `name`, `type`, `value` |

### `dam-provider-gcp`
Reads `GCP_ACCESS_TOKEN` (and optional `api_base` for emulators/tests).

| Kind | Key Props | Outputs |
|---|---|---|
| **`gcp.storage_bucket`** | `project`, `bucket`, `location` (`US`), `api_base?` | `bucket`, `project`, `url` |
| **`gcp.compute_instance`** | `project`, `zone`, `name`, `machine_type` (`e2-small`), `image?`, `desk_server?`, `desk_token?`, `desk_labels?`, `api_base?` | `name`, `zone`, `project`, `ip` |
| **`gcp.sql_instance`** | `project`, `name`, `region`, `database_version` (`POSTGRES_16`), `tier` (`db-f1-micro`), `api_base?` | `name`, `region`, `connection_name` |

### `dam-provider-do`

Takes a `token` prop or `DIGITALOCEAN_TOKEN`, and an optional `endpoint` prop or `DO_API_ENDPOINT`. Spaces buckets take `spaces_access_key_id` / `spaces_secret_access_key` props or `SPACES_ACCESS_KEY_ID` / `SPACES_SECRET_ACCESS_KEY`.

An auto-launched `dam-provider-do` gets dam's `DIGITALOCEAN_*`, `DO_*` and `SPACES_*` variables (each bundled cloud plugin gets only its own cloud's; see [providers.md](providers.md#credentials-from-the-environment)). Changes a kind can't make in place, such as a new droplet `image` or `user_data`, are planned as replacements (`-/+`); see [providers.md](providers.md#replacements).

| Kind | Key Props | Outputs |
|---|---|---|
| **`do.project`** | `name`, `description?`, `purpose?`, `environment?`, `is_default?` | `id`, `urn`, `name` |
| **`do.project_resources`** | `project_id` (or `project`), `resources` | `project_id`, `resources` |
| **`do.vpc`** | `name`, `region`, `ip_range?`, `description?` | `id`, `urn`, `ip_range` |
| **`do.tag`** | `name` | `name`, `urn` |
| **`do.firewall`** | `name`, `tags?`, `droplet_ids?`, `inbound_rules?`, `outbound_rules?` | `id`, `status` |
| **`do.droplet`** | `name`, `region`, `size`, `image`, `vpc_uuid?`, `ssh_keys?`, `tags?`, `user_data?`, `monitoring?`, `ipv6?`, `backups?`, `allow_resize?`, `graceful_shutdown?` | `id`, `urn`, `ipv4_address`, `ipv4_address_private`, `ipv6_address` |
| **`do.reserved_ip`** | `region` | `ip_address`, `urn` |
| **`do.reserved_ip_assignment`** | `ip_address`, `droplet_id` | `ip_address`, `droplet_id` |
| **`do.spaces_bucket`** | `name`, `region`, `acl?`, `versioning?`, `lifecycle_rules?` | `name`, `urn`, `endpoint`, `bucket_domain_name` |
| **`do.spaces_key`** | `name`, `grants?` | `access_key`; `secret_key` (ephemeral) |
| **`do.ssh_key`** (data) | `name?`, `fingerprint?` | `id`, `fingerprint`, `public_key` |

### `dam-provider-cloudflare` & `dam-provider-ssh`
- **`cloudflare.dns_record`**: `zone_id`, `name`, `type`, `content`, `proxied?`, `ttl?`, `api_token?` (default: `CLOUDFLARE_API_TOKEN`).
- **`ssh.exec`**: `host`, `user`, `cmd`, `key?`.
- **`ssh.desk_agent`**: `host`, `user`, `node_name`, `desk_server`, `desk_token`, `key?` (bootstraps a `desk agent` worker over SSH).

---

## 5. Parallel Execution, Drift Detection & Handoff to `desk`

- **Parallel DAG Waves:** Independent resources execute concurrently across POSIX threads (`dam graph infra.dcf` prints the exact wave order).
- **Drift vs. Config Update:** `dam plan` distinguishes external drift (`!` modified/deleted out-of-band) from intentional manifest updates (`~`), with colored attribute-level diffs (or `--json` for CI).
- **Zero-Glue Handoff to `desk`:** Use `local.template_dcf` to emit a typed `.dcf` file (e.g., `generated/app_env.dcf`), and import it in `desk`'s `cluster.dcf` via `use "./generated/app_env.dcf"`.
- **Crossplane Bridge:** Run `dam-operator-bridge --port 18990 --provider-url <provider>` and register any `dam` resource kind directly in `desk` with `desk operator register <kind> http://127.0.0.1:18990`.

---

## 6. Quick CLI Reference

### Parameterized Modules (`modules { ... }`) & `locals`
Package reusable sub-stacks (such as a VPC + subnets + NAT + route tables) and reference their outputs via `${module.<name>.<output>}`:
```dcf
modules {
  network {
    source = "./modules/vpc.dcf"
    cidr = "10.0.0.0/16"
  }
}
resources {
  app {
    kind = desk.apply
    manifest = "./deploy/prod.dcf"
  }
}
```

### Encrypted S3 Remote State
```dcf
state {
  driver = s3
  bucket = "my-org-tfstate"
  key = "prod/infra.db"
  region = us-east-1
  encrypt = true   // ChaCha20-Poly1305 AEAD using DAM_STATE_KEY, encryption_key or .dam/master.key
  // Optional credentials, as secrets only (see docs/state.md for precedence):
  // access_key = "${secret.state_ak}"
  // secret_key = "${secret.state_sk}"
  // encryption_key = "${secret.state_key}"
}
```

`--backend-config KEY=VALUE` and `DAM_STATE_S3_ENDPOINT|BUCKET|REGION|KEY` override the
block's `endpoint`, `bucket`, `region` and `key` (flag, then environment, then stack).

### CLI Reference

```bash
dam init [infra.dcf] [--cloud podman|aws|gcp]   # Scaffold stack with //@schema
dam schemas                                     # Install core + discovered PATH provider schemas for dcf lsp
dam validate <stack.dcf> [--var k=v]            # Check schemas, inputs, modules, DAG & ${ref.*} attrs
dam graph <stack.dcf> [--dot]                   # Inspect dependency DAG & parallel waves
dam plan <stack.dcf> [--out plan.json] [--json] [--detailed-exitcode] [--target ADDR] [--refresh=false]
dam drift <stack.dcf> [--json] [--var k=v]      # Read-only CI drift audit (exits 2 on drift)
dam apply <stack.dcf|plan.json> [--target ADDR] [--replace ADDR]
dam refresh <stack.dcf>                         # Refresh state from live providers
dam destroy <stack.dcf> [--target ADDR] [--policy p.dcf]  # Reverse-DAG parallel destroy
dam output [name] [--dcf]                       # Print outputs (or valid .dcf)
dam import <stack.dcf> <addr> <id> [--generate] # Adopt live resource (+ emit typed DCF)
dam state list|show|mv|rm|force-unlock
dam state pull <stack.dcf> [--out FILE|-]       # Copy remote state (S3 or --pg-url) locally
dam state push <stack.dcf> FILE [--force]      # Upload a state file, lock held
dam workspace show|list|new|select|delete [name]
dam history                                     # View past apply/refresh/destroy runs
dam secret set|get|list|rm ...                  # AEAD-encrypted stack secrets
dam policy check <stack.dcf> --policy p.dcf [--plan plan.json] [--json]   # Policy-as-Code guardrails
dam cost <stack.dcf> --prices prices.dcf [--plan plan.json] [--approved approved.dcf [--phase NAME] | --ceiling N]
```

### Policy files, prices and approvals

Policy files (`--policy`), price tables (`dam cost --prices`) and approved
spend (`dam cost --approved`) are DCF too, with schemas `$dam/policy`,
`$dam/prices` and `$dam/approved`. A policy rule can match the items of a list
prop and allowlist exceptions per stack and address:

```dcf
//@schema $dam/policy
rules {
  "inbound-not-world-open" {
    kinds = ["do.firewall"]
    each.inbound_rules {
      forbid_any { source_addresses = ["0.0.0.0/0", "::/0"] }
    }
    except = [ { stack = "edge-web", address = "web_firewall" } ]
  }
  "protect-data" {
    kinds = ["do.volume"]
    changes { forbid = ["destroy", "replace"] }
  }
}
teardown_stacks = ["sandbox-*"]
```

The full reference, with worked firewall, destroy and cost examples, is
[Policy as Code and the cost gate](policy.md).
