# Providers & Plugins

Dam ships with a built-in `local` provider plus 7 pure-Dyn HTTP provider plugins auto-launched on demand (and torn down automatically when the command completes).

## Built-in `local` Provider

| Resource Kind | Purpose |
| --- | --- |
| `local.dir` | Create and track directories. |
| `local.file` | Write files with SHA-256 drift detection. |
| `local.template_dcf` | Render typed DCF tables to disk for zero-glue Desk handoff. |
| `local.exec` | Run custom `create_cmd` / `read_cmd` / `destroy_cmd` hooks. |

## Bundled Pure-Dyn Provider Plugins

Any resource using `<provider>.<type>` (such as `draw.image`, `podman.network`, `aws.ec2_instance`, or `cloudflare.dns_record`) **automatically discovers** `dam-provider-<provider>` on `PATH` (or relative to the stack), starts it on an ephemeral localhost port, waits for `/health`, and shuts it down cleanly on exit.

Need a custom binary path, extra CLI args, or a remote HTTP provider? Declare overrides explicitly in `providers`:

```dcf
providers {
  // Shorthand binary path or remote HTTP endpoint
  stripe = "./dam-provider-stripe"
  internal = "https://providers.internal.example.com"
  // Full table when you need custom args or auth headers
  custom { kind = http, endpoint = "http://127.0.0.1:18999", auth_header = "Bearer ..." }
}
```

| Plugin Binary | Resource Kinds |
| --- | --- |
| `dam-provider-draw` | `draw.image` — invokes [Draw](https://17robots.github.io/draw/) to bake OCI images & golden AWS/GCP/QEMU VM images as first-class DAG nodes with drift detection on recipe, context, and emitted `output_dcf`. |
| `dam-provider-podman` | `podman.network`, `podman.volume`, `podman.image`, `podman.container` |
| `dam-provider-aws` | `aws.s3_bucket`, `aws.ec2_instance`, `aws.rds_instance`, `aws.route53_record` (pure-Dyn AWS SigV4!) |
| `dam-provider-gcp` | `gcp.storage_bucket`, `gcp.compute_instance`, `gcp.sql_instance` |
| `dam-provider-cloudflare` | `cloudflare.dns_record` |
| `dam-provider-ssh` | `ssh.exec`, `ssh.desk_agent` |
| `dam-operator-bridge` | Bridges Dam stacks into Desk as an HTTP CRD operator. |

## Writing Custom Plugins (`dam plugin init`)

Scaffold a ready-to-compile pure-Dyn HTTP provider plugin for any API or internal service:

```bash
dam plugin init stripe
cd dam-provider-stripe
dyn build . --output dam-provider-stripe
```

### HTTP Provider Protocol

Every provider plugin listens on `--port <PORT>` and implements 5 JSON endpoints:

- `GET /health` → `{"status":"ok","provider":"...","resources":[...]}`
- `POST /read` → receives `{"address","kind","provider_id","base_dir","props"}` and returns `{"exists","drifted","provider_id","outputs"}`
- `POST /create` / `POST /update` → returns `{"exists":true,"drifted":false,"provider_id","outputs"}`
- `POST /delete` → returns `{"exists":false,"outputs":{}}`
