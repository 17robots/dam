# Dam Configuration Guide (`infra.dcf` Stacks)

`dam` stacks are written in **DCF** (typed, schema-checked configuration). Every stack is validated against [`schemas/`](../schemas/) and supports live autocomplete, hover docs, and inline diagnostics via `dcf lsp`.

---

## 1. Enable Live Editor Autocomplete (`dcf lsp`)

Install `dam`'s core + provider schemas once:
```bash
dam schemas
# -> writes ~/.dam/schemas/{stack,input,provider,resource}.schema.dcf
# -> writes ~/.dam/schemas/providers/{podman,aws,gcp,cloudflare,ssh}.schema.dcf
```

Add `//@schema` on line 1 (added automatically by `dam init`):
```dcf
//@schema /home/mdray/.dam/schemas/stack.schema.dcf
```

---

## 2. Top-Level `infra.dcf` Reference

```dcf
//@schema /home/mdray/.dam/schemas/stack.schema.dcf
name = prod-infra            // required: stack identifier

state {
  path = ".dam/state.db"     // SQLite state DB (auto-discovered upward like .git/)
}

providers = [                // optional: external provider plugins
  { kind = plugin, name = podman, binary = "dam-provider-podman" }
  { kind = plugin, name = aws,    binary = "dam-provider-aws" }
  { kind = http,   name = custom, endpoint = "http://127.0.0.1:18999" }
]

inputs {
  env    { type = string, default = dev }
  region { type = string, default = us-east-1 }
  count  { type = int,    default = 2 }
  token  { type = string, sensitive = true }   // masked in plan/logs
}

resources {
  // resource_address { kind = ..., depends_on = [...], props { ... } }
}

outputs {
  // output_name = "${ref.<resource>.<attr>}"
}
```

### Interpolation Expressions
`dam` resolves three expression forms inside `props` and `outputs`:
- **`${input.<name>}`** — typed stack input (overridable via `--var k=v` or `--vars-file vars.dcf`).
- **`${ref.<resource>.<attr>}`** — output attribute of another resource; automatically adds a DAG dependency edge and is **statically validated** during `dam validate`!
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

### `dam-provider-cloudflare` & `dam-provider-ssh`
- **`cloudflare.dns_record`**: `zone_id`, `name`, `type`, `content`, `proxied?`, `ttl?` (reads `CLOUDFLARE_API_TOKEN`).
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

```bash
dam init [infra.dcf] [--cloud podman|aws|gcp]   # Scaffold stack with //@schema
dam schemas                                     # Install core + provider schemas for dcf lsp
dam validate <stack.dcf> [--var k=v]            # Check schemas, inputs, DAG & ${ref.*} attrs
dam graph <stack.dcf> [--dot]                   # Inspect dependency DAG & parallel waves
dam plan <stack.dcf> [--json] [--var k=v]       # Attribute-level diff & external drift check
dam apply <stack.dcf> [--var k=v] [--vars-file] # Parallel wave apply
dam refresh <stack.dcf>                         # Refresh state from live providers
dam destroy <stack.dcf>                         # Reverse-DAG parallel destroy
dam output [name] [--dcf]                       # Print outputs (or valid .dcf)
dam state list|show|rm [addr]                   # Inspect or manage state entries
dam history                                     # View past apply/refresh/destroy runs
dam secret set|get|list|rm ...                  # AEAD-encrypted stack secrets
```
