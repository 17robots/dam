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
| `dam-provider-dial` | `dial.server` (local or SSH systemd), `dial.transit_key`, `dial.pki_ca`, `dial.pki_cert`, `dial.token`, `dial.kv_secret` |
| `dam-provider-desk` | `desk.control_plane` (local or SSH systemd), `desk.agent` (local or SSH systemd), `desk.apply`, `desk.secret` |
| `dam-provider-door` | `door.server` (local or SSH systemd, auto-uploads `config` over SSH), `door.target` |
| `dam-provider-draw` | `draw.image`, `draw.bake`, `draw.sbom`, `draw.verify` — invokes [Draw](https://17robots.github.io/draw/) to bake OCI, golden AWS/GCP/QEMU images, and multi-target bakes as first-class DAG nodes, plus SBOM and signature gates. |
| `dam-provider-ssh` | `ssh.exec`, `ssh.file`, `ssh.systemd_unit`, `ssh.nftables_edge`, `ssh.nfs_export`, `ssh.desk_agent` |
| `dam-provider-podman` | `podman.network`, `podman.volume`, `podman.image`, `podman.container` |
| `dam-provider-aws` | `aws.vpc`, `aws.subnet`, `aws.security_group`, `aws.iam_role`, `aws.internet_gateway`, `aws.route_table`, `aws.iam_role_policy`, `aws.s3_bucket`, `aws.ec2_instance`, `aws.rds_instance`, `aws.route53_record`, `aws.nat_gateway`, `aws.ecr_repository`, `aws.alb` |
| `dam-provider-gcp` | `gcp.network`, `gcp.firewall`, `gcp.storage_bucket`, `gcp.compute_instance`, `gcp.sql_instance` |
| `dam-provider-cloudflare` | `cloudflare.dns_record`, `cloudflare.r2_bucket` |
| `dam-provider-tf` | `tf.<any_terraform_resource>` — bridges any OpenTofu/Terraform Registry provider (UniFi, Proxmox, OPNsense, Azure, etc.) into Dam's DAG. |
| `dam-operator-bridge` | Bridges Dam stacks into Desk as an HTTP CRD operator. |

## Bare-Metal & Homelab SSH Resources (`dam-provider-ssh`)

Every `ssh.*` resource accepts common SSH connection fields: `host` (required), `user` (default `root`), `port` (default `22`), `key` (private key path) and `sudo`. With `sudo = true`, remote commands run as root: directly when `user` is root, otherwise through passwordless `sudo -n` (a user that needs a password fails at once with "a password is required"). `sudo` defaults to true for the system-level kinds (`ssh.systemd_unit`, `ssh.nftables_edge`, `ssh.nfs_export`, `ssh.desk_agent`) and to false for `ssh.exec` and `ssh.file`, which run as `user`.

`host` and `user` must not start with `-` (`user` matches `[A-Za-z0-9._-]+`) and `port` is a number from 1 to 65535; dam passes `--` before the destination so neither can be read as an ssh option. Except for `ssh.exec`, whose commands you write yourself, dam sends the scripts it generates over ssh's standard input, so file contents, unit sources and tokens never appear in an `ssh` or remote `sh -c` command line. Every value dam puts into a remote script, unit, exports file or ruleset is either single-quoted or checked against the rules below. A value that breaks a rule fails `dam plan` / `dam apply` with an error naming the prop, such as `ssh.file: invalid props.mode: must be an octal mode matching ^[0-7]{3,4}$`.

Secrets and PID files live in private, root-owned directories: environment files in `/etc/dam/env/<unit>.env` (mode 0600, directory 0700) and PID and log files of non-systemd fallbacks in `/run/dam/` (0700). For a non-root SSH user without `sudo`, the directories are `~/.dam/env` and `~/.dam/run`. A PID file is trusted only when it holds a plain number greater than 1, so dam never signals PID 0, 1 or a negative PID. dam no longer reads PID files left in `/tmp` by older releases. Stop those processes by hand.

### `ssh.file`
Pushes a local file or inline content safely over SSH (base64-encoded) with SHA-256 drift detection:
- `path` — destination absolute path on the remote host (e.g. `"/etc/door/door.dcf"`). Any characters are allowed except newlines and other control characters; dam quotes the path. A relative path is relative to the login directory.
- `source` *or* `content` — local file path (relative to the stack directory) or inline text
- `mode?` — octal permissions matching `^[0-7]{3,4}$` (default `"0644"`)
- `reload_cmd?` — optional command run after updating the file (e.g. `"systemctl restart door || true"`). It runs in the login shell of the user it runs as (`$SHELL -c`, or `/bin/sh` when `$SHELL` is unset), so bash syntax works when that shell is bash. A failing `reload_cmd` fails the apply.

### `ssh.systemd_unit`
Writes, enables, and starts a systemd `.service` unit (with optional pinned GitHub release binary auto-install) and verifies both unit checksum and `systemctl is-active` on `dam drift`:
- `name` — systemd unit name without `.service` (e.g. `"dial"`, `"desk-server"`, `"door"`)
- `exec_start` — full `ExecStart=` command line, written to the unit as is, in systemd syntax: `%` starts a specifier and `$VAR` expands. Write `%%` and `$$` for literal characters.
- `description?`, `working_dir?`, `service_user?`, `environment?`, `restart?`, `after?`
- `install_github?`, `install_version?`, `install_bin?` — auto-install a pinned release tarball (e.g. `"17robots/door"`, `"0.1.1"`, `"door"`), verified against the release's `SHA256SUMS.txt`

Unit values must each be a single line: newlines and other control characters are rejected, and so is a trailing `\`. `%` in `description` and `working_dir` is escaped. `service_user` matches `[A-Za-z0-9._-]+`, `restart` is a systemd `Restart=` policy (default `always`) and `after` lists unit names separated by spaces (default `network-online.target`). An empty `restart`, `after` or `description` means the default. `environment` keys match `[A-Za-z_][A-Za-z0-9_]*`. The environment goes to the 0600 file `/etc/dam/env/<name>.env`, which the unit loads with `EnvironmentFile=`, so values stay out of the world-readable unit and out of `systemctl show`. `install_github` is `owner/repo`, `install_version` matches `^v?[0-9A-Za-z.+-]+$` and `install_bin` matches `[A-Za-z0-9][A-Za-z0-9._-]*`.

### `ssh.nftables_edge`
Configures a default-DROP Root Node edge firewall with MAC+port allowlists, VLAN isolation, and optional TCP/UDP port forwards — syntax-checked with `nft -c -f` **before** applying:
- `house_iface`, `homelab_iface` — outer House LAN NIC and inner isolated Homelab VLAN NIC
- `house_cidr`, `homelab_cidr` — House LAN subnet (blocked from homelab-initiated traffic) and Homelab VLAN subnet
- `clients` — list of `"<mac>=<port1>,<port2>,..."` allowlist rules
- `forwards?` — list of `"tcp:25565->10.20.0.20:25565"` or `"udp:19132->10.20.0.20:19132"` DNAT forwards
- `allow_egress_ports?` — optional outbound TCP ports from homelab VLAN to WAN (e.g. `["80", "443"]`)
- `deadman_guard?` / `deadman_secs?` — snapshots `nft list ruleset`, reloads rules, opens a fresh SSH verification connection, and auto-reverts if SSH access breaks (prevents firewall lockouts)
- `vpn_iface?` / `vpn_ports?` — optional WireGuard / Tailscale ingress interface (e.g. `vpn_iface = "tailscale0"`, `vpn_ports = ["443", "2456-2458"]`)

Interface names match `[A-Za-z0-9_.-]{1,15}`. CIDRs are IPv4 addresses with an optional `/0`–`/32` prefix. Client keys are MAC addresses (`aa:bb:cc:11:22:33`). Ports are numbers from 1 to 65535 or `LOW-HIGH` ranges. A forward is `[tcp|udp:]PORT[-PORT]` → `IPv4[:PORT[-PORT]]`. The dead-man guard keeps its ruleset snapshot and timer PID in `/run/dam/`.

### `ssh.nfs_export`
Configures a NAS NFS export under `/etc/exports.d/` locked strictly to your homelab CIDR:
- `name` — drop-in name (e.g. `"media"`, `"backups"`)
- `path` — exported directory on the NAS (e.g. `"/srv/nas/media"`)
- `allowed_cidr` — allowed client subnet (e.g. `"10.20.0.0/24"`)
- `options?` — NFS mount options (default `"rw,sync,no_subtree_check,no_root_squash"`, also used when `options` is empty)

Since these values are written to an exports file, they're validated strictly. `path` is absolute and uses only `[A-Za-z0-9/._+@:,=~-]`. `allowed_cidr` is a CIDR, host, `*` wildcard or `@netgroup` without spaces or parentheses. `options` uses only `[A-Za-z0-9_,=:./@-]`.

### `ssh.desk_agent`
Bootstraps a remote Linux box as a `desk` worker node (systemd service with fallback to `nohup`):
- `name`, `server`, `token`
- `labels?`, `cpu?`, `memory?`, `gpus?`, `gpu_model?`, `desk_bin?`, `desk_version?`

`server` must be an `http://` or `https://` URL. `cpu` (millicores), `memory` (bytes) and `gpus` are whole numbers. `desk_version` matches `^v?[0-9A-Za-z.+-]+$`. Every value is quoted. The unit is named `desk-agent-<name>`, with characters outside `[A-Za-z0-9._-]` replaced by `_`. The join token goes to the 0600 environment file, never to the unit. With `desk_version` 0.19.0 or later (and the default `desk_bin`), it is stored as `DESK_TOKEN`, which `desk agent` reads itself, so the token isn't in the running agent's process arguments either. Otherwise, because without `desk_version` dam runs whatever `desk` the host already has, it is stored as `DAM_SECRET_1` and `ExecStart=` passes it as `--token ${DAM_SECRET_1}`: systemd expands that at start, so the token still shows in the agent's process arguments. An agent that still passes `--token` when its `desk_version` reads `DESK_TOKEN` shows as drift once, and the next apply rewrites it. So does an agent set up by dam 0.19.x or earlier, which wrote the token into the unit itself (a unit without `EnvironmentFile=`, or no environment file): the apply moves it to the 0600 file. An empty `desk_bin` means `/usr/local/bin/desk`.

### `ssh.exec`
Generic remote SSH command hook (`create_cmd`, `read_cmd?`, `destroy_cmd?`).

## First-Class 17robots App Providers (Local + Remote SSH)

All four 17robots app servers — **`dial.server`**, **`desk.control_plane`**, **`desk.agent`**, and **`door.server`** — work identically in two modes:

- **Local mode (omit `host`)**: Launches as a detached background daemon (its own session) tracked under `.dam/services/`, polls HTTP `/health` before returning, and tears down cleanly on `dam destroy`. Stopping a service also stops every process it started in that session, like systemd's `KillMode=control-group`, so a local `desk.agent` leaves no orphaned workloads.
- **Relative paths** such as `state = ".desk/server.db"` resolve against the stack file's directory.
- **Remote SSH mode (set `host`)**: Installs the release picked by `version` (see below) into `/usr/local/bin`, uploads local config files (like `door.dcf`), writes and enables `/etc/systemd/system/<name>.service`, and checks `systemctl is-active` on every plan, so a stopped service shows as drift and the next apply restarts it. SSH as root, or as a user with passwordless sudo: dam runs these steps through `sudo -n` when `user` is not root. Hosts without systemd fall back to a `setsid` background process. `dam destroy` fails, and keeps the resource in state, when it can't be sure the service stopped: props that fail validation (for example a `host` written by an older dam that is no longer accepted) and an unreachable host or failing `sudo` are errors, never a silent success. Fix the props or the host and destroy again.
- **Remote input checks and secrets**: these kinds follow the same rules as the `ssh.*` kinds. `host` and `user` can't start with `-`. `version` must be `latest`, `installed` or match `^v?[0-9A-Za-z.+-]+$`, and the same check applies to the tag read from GitHub's `releases/latest` redirect. Unit values must be single lines. Secrets (tokens, `pg_url` and webhook URLs) and every environment value go to the 0600 file `/etc/dam/env/<unit>.env`, so they stay out of the unit file, `systemctl show` and the ssh command line. See **Secrets in process arguments** below for whether they also stay out of the running server's arguments.
- **Secrets in process arguments**: dial and door from 0.3.0 and desk from 0.19.0 read their secrets from environment variables. When the release that runs is one of those, dam drops the flag and sets the variable instead, so the secret isn't in `ps` or `/proc/<pid>/cmdline`. Locally the variable goes into the server's environment and over SSH into the 0600 environment file.

  | Tool | Prop | Variable |
  |---|---|---|
  | `dial.server` | `root_token`, `audit_webhook` | `DIAL_ROOT_TOKEN`, `DIAL_AUDIT_WEBHOOK` |
  | `door.server` | `admin_token` | `DOOR_ADMIN_TOKEN` |
  | `desk.control_plane` | `token`, `pg_url`, `alert_webhook`, `audit_webhook` | `DESK_TOKEN`, `DESK_PG_URL`, `DESK_ALERT_WEBHOOK`, `DESK_AUDIT_WEBHOOK` |
  | `desk.agent` | `token` | `DESK_TOKEN` |

  "The release that runs" is a pinned `version`, or the release that unset or `latest` resolves to. With `version = "installed"`, a `bin` override, or a `latest` that couldn't be looked up (so an older cached or installed binary may run), dam keeps passing the flag, because an older binary would ignore the variable and start without its secret. Then the secret is visible in the process arguments. Over SSH, `ExecStart=` passes it as `--flag ${DAM_SECRET_N}` and systemd expands it at start; locally it is passed as a plain argument. When an upgrade of dam or of the tool switches a server from flags to variables, `dam plan` shows it as drifted once and `dam apply` restarts it with the new environment. In either mode the secret is never written to the unit file itself.

  A pre-release counts as older than its release: `0.19.0-rc.1` is below `0.19.0`, so a pinned desk `0.19.0-rc.1` still gets its secrets as flags. Build metadata (`+build.5`) is ignored.

  **Upgrading from dam 0.19.x or earlier**: those versions wrote secret flags and environment values (such as desk's `dial_token`) into the world-readable unit file. Every SSH-mode `dial.server`, `door.server`, `desk.control_plane` and `desk.agent` with a secret or an environment value shows as drifted once, whatever its `version` (including `installed` or a `bin` override), and the next `dam apply` rewrites the unit and restarts the service with the secrets in the 0600 environment file. Rotate any secret that was in such a unit if other users can read files on that host.

### Tool Versions

Every draw, desk, dial and door resource accepts `version`, which picks the release that runs it:

| `version` | Runs |
|---|---|
| unset or `"latest"` | The newest GitHub release. dam checks for a new one at most once an hour. |
| `"0.18.1"` | Exactly that release. If it cannot be downloaded, the apply fails. |
| `"installed"` | The binary already on `PATH` (local) or on the host (SSH). No network. |

- **Local mode**: dam downloads the release into `~/.dam/tools/<tool>/<version>/` (change with `DAM_TOOLS_DIR`) and checks it against the release's `SHA256SUMS.txt` before use.
- **SSH mode**: the host installs the same release into `/usr/local/bin`, with the same checksum check. The release is installed unless `<tool> version` on the host prints exactly that version (`0.3.0` does not match an installed `0.3.0-rc.1`).
- **Upgrades**: servers record the version they run. When a newer release appears, `dam plan` shows the server as drifted and `dam apply` restarts it on the new release. Pin `version` to hold a server back.
- **Images and draw upgrades**: `draw.image` and `draw.bake` rebuild when the recipe or build context changes, or when a newer draw renders the recipe to a different Containerfile (draw 0.11+ stamps a `draw.render_hash` label and its build cache checks it). An upgrade that renders the same file keeps every image cached, so a tool upgrade doesn't churn images that wouldn't change. Images built by older draw versions rebuild once. Run `dam apply stack.dcf --replace app_image` to force a rebuild. A recipe's `sbom { ... }` package gate is enforced by every build, and by `draw.sbom` together with its `deny_pkgs` and `max_components` props.
- **Offline**: with `DAM_OFFLINE=1`, or when GitHub is unreachable, `"latest"` uses the newest cached release, then the installed binary.
- A `bin` prop on a server overrides all of this with an explicit path.

### Dial Provider (`dam-provider-dial`)

Declaratively run and configure a [Dial](https://17robots.github.io/dial/) secrets & PKI server with **taint-tracked ephemeral outputs** (minted tokens, private keys, and generated passwords are masked as `<ephemeral>` in the plain state rows; the real values are kept AEAD-encrypted in the state store's secrets table so later plans and applies still resolve downstream `${ref.*}` references without a perpetual diff):

- `dial.server` — run `dial server` locally or over SSH (`host?`, `bind?`, `port?`, `ui?`, `dev?`, `state?`, `root_token?`, `auto_unseal_keyfile?`, `auto_unseal_tpm?`, `tpm_handle?`, `version?` → outputs `addr`, `ui_url`)
- `dial.transit_key` — create/manage Vault-compatible Transit KMS keys (`name`, `addr?`, `token?`)
- `dial.pki_ca` — initialize internal Ed25519 X.509 v3 Root CA (`common_name`, `ttl_days?`, `replace_existing?`). The token needs `admin`. An existing CA with the same common name is adopted; a different one fails the apply unless `replace_existing = true`, because replacing a root CA breaks every certificate it issued. `replace_existing` replaces only a CA whose common name differs from `common_name`: dam reads the current CA first, so applies that keep the name (for example a changed `ttl_days`) adopt the CA and never regenerate it.
- `dial.pki_cert` — issue leaf TLS/mTLS certificates (`common_name`, `ttl_secs?`; `key_pem` is ephemeral)
- `dial.token` — mint path-scoped RBAC tokens (`subject?`, `policies` map/list, `ttl_secs?`, `shared_subject?`; `token` is ephemeral). Without `subject`, dial 0.3.1+ gives the token its own `tok-<id>` subject (older dial uses `service`); the `subject` output reports it. dial 0.3.1+ refuses a subject another active token holds unless `shared_subject = true`, because tokens sharing a subject share its personal vault items.
- `dial.kv_secret` — create/generate versioned KV secrets (`namespace`, `path`, `value?`, `generate?`, `length?`; `value` is ephemeral)

### Desk Provider (`dam-provider-desk`)

- `desk.control_plane` — run `desk server` locally or over SSH (`host?`, `bind?`, `port?`, `ui?`, `token?`, `state?`, `pg_url?`, `dial_addr?`, `dial_token?`, `dial_kms_key?`, `alert_webhook?`, `audit_webhook?`, `version?` → outputs `addr`, `ui_url`)
- `desk.agent` — join a local or remote Linux worker node (`host?`, `name`, `server`, `token`, `address?`, `labels?` map, `cpu?`, `memory?`, `gpus?`, `gpu_model?`, `dial_addr?`, `dial_token?`, `version?`)
- `desk.apply` — reconcile a `cluster.dcf` workload manifest (`manifest`, `server?`, `token?`, `locked?`, `env?`, `down_on_destroy?`)
- `desk.secret` — manage AEAD-encrypted secrets (`name`, `value`, `server?`, `token?`). With desk 0.19.1 or later the value reaches the desk CLI through an environment variable (`--value-env`), and with 0.19.0 or later `desk.apply` and `desk.secret` pass `token` as `DESK_TOKEN`, so neither shows in `ps`. Older or `installed` desk binaries still get them as arguments.

### Door Provider (`dam-provider-door`)

- `door.server` — run `door server` locally or over SSH (`host?`, `bind?`, `port?`, `tunnel_port?`, `ui?`, `dev?`, `config?` — auto-uploads local `door.dcf` over SSH with SHA-256 drift detection!, `dial_addr?`, `admin_token?`, `state?`, `version?` → outputs `addr`, `ui_url`, `tunnel_port`)
- `door.target` — declaratively register zero-trust backend targets via Door's HTTP API (`server?`, `token?`, `name`, `protocol?`, `address`, `description?`, `allowed_roles?`, `require_approval?`, `record_session?`, `max_session_secs?`)

### Draw Provider (`dam-provider-draw`)

- `draw.image` — build an OCI container or golden VM image (`recipe`, `push?`, `sign?`, `sign_key?`, `no_cache?`, `platforms?`, `cache_from?`, `cache_to?`, `args?`, `secrets?`, `emit_dcf?`, `allow_unenforced_policy?`, `remove_on_destroy?`). Build args, platforms, cache and secrets also feed the drift check, so changing one rebuilds the image.
- `draw.bake` — build multi-target parallel waves from `bake.dcf` (`file?`, `targets?`, `push?`, `sign?`, `sign_key?`, `no_cache?`, `platforms?`, `args?`, `secrets?`, `emit_dcf?`, `allow_unenforced_policy?`)
- `draw.sbom` — generate a CycloneDX 1.5 SBOM and enforce a package policy (`recipe`, `out?`, `push?`, `deny_pkgs?`, `max_components?`, `inspect?`, `tls_verify?` → outputs `path`, `components`, `sha256`). A policy violation fails the apply. A changed SBOM file or recipe shows as drift.
- `draw.verify` — supply-chain gate for an Ed25519 signature or DSSE SLSA v1.0 provenance (`artifact` — `sig.json`, `slsa.intoto.json` or image reference, `public_key`, `provenance?`, `skip_sbom?`, `tls_verify?` → outputs `subject`, `primary_tag`, `digest`, `slsa_verified`). `public_key` is required unless `DRAW_PUB_KEY` is set in dam's environment, because draw 0.11+ never trusts the key embedded in a signature. A signature without its signed SBOM fails unless `skip_sbom = true`. Every plan re-verifies, so a failed check or a re-pointed tag shows as drift.

Put the gates between the build and the deploy so nothing unverified ships:

```dcf
resources {
  app_image {
    kind = "draw.image"
    recipe = "./app.dcf"    // sign = true, signing_key = "./keys/draw.key"
  }
  app_sbom {
    kind = "draw.sbom"
    depends_on = ["app_image"]
    recipe = "./app.dcf"
    deny_pkgs = ["openssl-legacy"]
    max_components = 500
  }
  app_verify {
    kind = "draw.verify"
    depends_on = ["app_image"]
    artifact = "./.draw/app.sig.json"
    public_key = "./keys/draw.key.pub"
  }
  apps {
    kind = "desk.apply"
    depends_on = ["app_sbom", "app_verify"]
    manifest = "./cluster.dcf"
  }
}
```

> Keep a recipe's `context` out of the stack directory root (for example `context = "./ctx"`). Otherwise `.dam/state.db` lands in the build context and every apply changes the context hash.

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
- `POST /read` → receives `{"address","kind","provider_id","base_dir","props"}` and returns `{"exists","drifted","provider_id","outputs"}`, optionally with `"drifted_keys":["prop",...]` so `lifecycle.ignore_changes` can ignore drift in just those props
- `POST /create` / `POST /update` → returns `{"exists":true,"drifted":false,"provider_id","outputs"}`
- `POST /delete` → returns `{"exists":false,"outputs":{}}`

Errors and "not found" must be kept apart:

- Answer `"exists": false` from `/read` only when the object is definitely gone (the upstream API said 404 / not found). For anything else (network failure, auth error, throttling, 5xx) return a non-2xx status with `{"error":"..."}`: dam then fails the plan instead of creating a duplicate.
- `/create` and `/update` must return a JSON object with `exists` not `false`. `/create` must include a non-empty string `provider_id`; `/update` may omit it to keep the current one. Anything else (`{}`, `[]`, `null`, an empty id) fails the apply as a "malformed provider response" and nothing is recorded.
- `/delete` of an object that is already gone should succeed; any other failure should be an error, so dam keeps the object in state and retries.
