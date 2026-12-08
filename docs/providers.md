# Providers & Plugins

Dam ships with a built-in `local` provider plus pure-Dyn HTTP provider plugins auto-launched on demand (and torn down automatically when the command completes).

## Built-in `local` Provider

| Resource Kind | Key Properties | Purpose |
| --- | --- | --- |
| `local.dir` | `path` | Create and track local directories. |
| `local.file` | `path`, `content`, `mode?` | Write local files with SHA-256 drift detection. |
| `local.template_dcf` | `path`, `data` | Render typed DCF tables to disk for zero-glue Desk handoff. |
| `local.exec` | `create_cmd`, `read_cmd?`, `destroy_cmd?`, `workdir?` | Run custom local commands with optional drift checks. |

## Bundled Pure-Dyn Provider Plugins

Any resource using `<provider>.<type>` (such as `ssh.nftables_edge`, `desk.apply`, `draw.image`, `aws.ec2_instance`, or `tf.unifi_network`) **automatically discovers** `dam-provider-<provider>` on `PATH` (or relative to the stack), starts it on an ephemeral localhost port, waits for `/health`, and shuts it down cleanly on exit.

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
| `dam-provider-ssh` | `ssh.exec`, `ssh.file`, `ssh.systemd_unit`, `ssh.nftables_edge`, `ssh.nfs_export`, `ssh.desk_agent` |
| `dam-provider-desk` | `desk.apply`, `desk.secret` |
| `dam-provider-draw` | `draw.image` — invokes [Draw](https://17robots.github.io/draw/) to bake OCI & golden AWS/GCP/QEMU images as first-class DAG nodes. |
| `dam-provider-podman` | `podman.network`, `podman.volume`, `podman.image`, `podman.container` |
| `dam-provider-aws` | `aws.vpc`, `aws.subnet`, `aws.security_group`, `aws.iam_role`, `aws.internet_gateway`, `aws.route_table`, `aws.iam_role_policy`, `aws.s3_bucket`, `aws.ec2_instance`, `aws.rds_instance`, `aws.route53_record`, `aws.nat_gateway`, `aws.ecr_repository`, `aws.alb` |
| `dam-provider-gcp` | `gcp.network`, `gcp.firewall`, `gcp.storage_bucket`, `gcp.compute_instance`, `gcp.sql_instance` |
| `dam-provider-cloudflare` | `cloudflare.dns_record`, `cloudflare.r2_bucket` |
| `dam-provider-tf` | `tf.<any_terraform_resource>` — bridges any OpenTofu/Terraform Registry provider (UniFi, Proxmox, OPNsense, Azure, etc.) into Dam's DAG. |
| `dam-operator-bridge` | Bridges Dam stacks into Desk as an HTTP CRD operator. |

## Bare-Metal & Homelab SSH Resources (`dam-provider-ssh`)

Every `ssh.*` resource accepts common SSH connection fields: `host` (required), `user` (default `root`), `port` (default `22`), and `key` (private key path).

### `ssh.file`
Pushes a local file or inline content safely over SSH (base64-encoded) with SHA-256 drift detection:
- `path` — destination absolute path on the remote host (e.g. `"/etc/door/door.dcf"`)
- `source` *or* `content` — local file path (relative to the stack directory) or inline text
- `mode?` — octal permissions (default `"0644"`)
- `reload_cmd?` — optional command run after updating the file (e.g. `"systemctl restart door || true"`)

### `ssh.systemd_unit`
Writes, enables, and starts a systemd `.service` unit (with optional pinned GitHub release binary auto-install) and verifies both unit checksum and `systemctl is-active` on `dam drift`:
- `name` — systemd unit name without `.service` (e.g. `"dial"`, `"desk-server"`, `"door"`)
- `exec_start` — full `ExecStart=` command line
- `description?`, `working_dir?`, `service_user?`, `environment?`, `restart?`, `after?`
- `install_github?`, `install_version?`, `install_bin?` — auto-install a pinned release tarball (e.g. `"17robots/door"`, `"0.1.1"`, `"door"`)

### `ssh.nftables_edge`
Configures a default-DROP Root Node edge firewall with MAC+port allowlists, VLAN isolation, and optional TCP/UDP port forwards — syntax-checked with `nft -c -f` **before** applying:
- `house_iface`, `homelab_iface` — outer House LAN NIC and inner isolated Homelab VLAN NIC
- `house_cidr`, `homelab_cidr` — House LAN subnet (blocked from homelab-initiated traffic) and Homelab VLAN subnet
- `clients` — list of `"<mac>=<port1>,<port2>,..."` allowlist rules
- `forwards?` — list of `"tcp:25565->10.20.0.20:25565"` or `"udp:19132->10.20.0.20:19132"` DNAT forwards
- `allow_egress_ports?` — optional outbound TCP ports from homelab VLAN to WAN (e.g. `["80", "443"]`)
- `deadman_guard?` / `deadman_secs?` — snapshots `nft list ruleset`, reloads rules, opens a fresh SSH verification connection, and auto-reverts if SSH access breaks (prevents firewall lockouts)
- `vpn_iface?` / `vpn_ports?` — optional WireGuard / Tailscale ingress interface (e.g. `vpn_iface = "tailscale0"`, `vpn_ports = ["443", "2456-2458"]`)

### `ssh.nfs_export`
Configures a NAS NFS export under `/etc/exports.d/` locked strictly to your homelab CIDR:
- `name` — drop-in name (e.g. `"media"`, `"backups"`)
- `path` — exported directory on the NAS (e.g. `"/srv/nas/media"`)
- `allowed_cidr` — allowed client subnet (e.g. `"10.20.0.0/24"`)
- `options?` — NFS mount options (default `"rw,sync,no_subtree_check,no_root_squash"`)

### `ssh.desk_agent`
Bootstraps a remote Linux box as a `desk` worker node (systemd service with fallback to `nohup`):
- `name`, `server`, `token`
- `labels?`, `cpu?`, `memory?`, `gpus?`, `gpu_model?`, `desk_bin?`, `desk_version?`

### `ssh.exec`
Generic remote SSH command hook (`create_cmd`, `read_cmd?`, `destroy_cmd?`).

## Dial Provider (`dam-provider-dial`)

Declaratively configure a [Dial](https://17robots.github.io/dial/) secrets & PKI server with **taint-tracked ephemeral outputs** (minted tokens, private keys, and generated passwords are handed off to downstream `${ref.*}` resources in RAM only and masked as `<ephemeral>` before writing `.dam/state.db`):

- `dial.transit_key` — create/manage Vault-compatible Transit KMS keys (`name`, `key_type?`)
- `dial.pki_ca` — initialize internal Ed25519 X.509 v3 Root CA (`common_name`)
- `dial.pki_cert` — issue leaf TLS/mTLS certificates (`common_name`, `sans?`, `ttl_secs?`; `key_pem` is ephemeral)
- `dial.token` — mint path-scoped RBAC tokens (`subject`, `policies`, `ttl_secs?`; `token` is ephemeral)
- `dial.kv_secret` — create/generate versioned KV secrets (`namespace`, `path`, `value?`, `generate?`, `length?`; `value` is ephemeral)

> **Tip:** You can also inspect every typed field for any bundled provider right on your machine after running `dam schemas install`:
> ```bash
> ls ~/.dam/schemas/providers/
> cat ~/.dam/schemas/providers/ssh.schema.dcf
> ```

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
