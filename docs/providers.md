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
| `dam-provider-door` | `door.server` (local or SSH systemd, auto-uploads `config` over SSH; TLS and connector port), `door.target` (incl. `via`), `door.connector`, `door.token` |
| `dam-provider-draw` | `draw.image`, `draw.bake`, `draw.sbom`, `draw.verify` — invokes [Draw](https://17robots.github.io/draw/) to bake OCI, golden AWS/GCP/QEMU images, and multi-target bakes as first-class DAG nodes, plus SBOM and signature gates. |
| `dam-provider-ssh` | `ssh.exec`, `ssh.file`, `ssh.systemd_unit`, `ssh.nftables_edge`, `ssh.nfs_export`, `ssh.desk_agent` |
| `dam-provider-podman` | `podman.network`, `podman.volume`, `podman.image`, `podman.container` |
| `dam-provider-aws` | `aws.vpc`, `aws.subnet`, `aws.security_group`, `aws.iam_role`, `aws.internet_gateway`, `aws.route_table`, `aws.iam_role_policy`, `aws.s3_bucket`, `aws.ec2_instance`, `aws.rds_instance`, `aws.route53_record`, `aws.nat_gateway`, `aws.ecr_repository`, `aws.alb`, `aws.default_security_group`, and `data` `aws.ami`, `aws.ssm_parameter` (see [AWS](#aws-dam-provider-aws)) |
| `dam-provider-gcp` | `gcp.network`, `gcp.firewall`, `gcp.storage_bucket`, `gcp.compute_instance`, `gcp.sql_instance` |
| `dam-provider-do` | `do.project`, `do.project_resources`, `do.vpc`, `do.tag`, `do.firewall`, `do.droplet`, `do.reserved_ip`, `do.reserved_ip_assignment`, `do.spaces_bucket`, `do.spaces_key`, and `data` `do.ssh_key` (see [DigitalOcean](#digitalocean-dam-provider-do)) |
| `dam-provider-cloudflare` | `cloudflare.dns_record`, `cloudflare.r2_bucket` |
| `dam-provider-tf` | `tf.<any_terraform_resource>` — bridges any OpenTofu/Terraform Registry provider (UniFi, Proxmox, OPNsense, Azure, etc.) into Dam's DAG. |
| `dam-operator-bridge` | Bridges Dam stacks into Desk as an HTTP CRD operator. |

## Credentials from the environment

When dam starts a plugin itself, the plugin gets a small common environment (`PATH`, `HOME`, `USER`, `TMPDIR`, `XDG_RUNTIME_DIR`, `SSH_AUTH_SOCK`, `SSL_CERT_FILE`, `DAM_TOOLS_DIR`, `DAM_OFFLINE`, and the `DIAL_*`, `DESK_*` and `DOOR_*` address and token variables) plus the variables of its own cloud. One cloud's credentials never reach another cloud's plugin:

| Plugin | Variables passed (by prefix) | Credentials it reads | Prop that wins over the variable |
| --- | --- | --- | --- |
| `dam-provider-do` | `DIGITALOCEAN_*`, `DO_*`, `SPACES_*` | `DIGITALOCEAN_TOKEN` (or `DIGITALOCEAN_ACCESS_TOKEN`), `SPACES_ACCESS_KEY_ID`, `SPACES_SECRET_ACCESS_KEY` | `token`, `spaces_access_key_id`, `spaces_secret_access_key` |
| `dam-provider-aws` | `AWS_*` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION` | `access_key`, `secret_key`, `session_token`, `region` |
| `dam-provider-gcp` | `GOOGLE_*`, `GCLOUD_*`, `CLOUDSDK_*`, `GCP_*` | `GOOGLE_OAUTH_ACCESS_TOKEN` | `access_token` |
| `dam-provider-cloudflare` | `CLOUDFLARE_*` | `CLOUDFLARE_API_TOKEN` | `api_token` |
| `dam-provider-tf` | `TF_*`, `DAM_TF_*` | none of its own: a bridged provider's variables go in the provider's `env` | `provider_config` |

The prefixes follow the plugin binary's name, so a provider declared under another name (`providers { mydo { kind = plugin, binary = "dam-provider-do" } }`) gets the same variables. Any other plugin gets only the common environment, unless the stack names extra variables for it:

```dcf
providers {
  // The auto-discovered dam-provider-stripe, plus two variables from dam's environment.
  stripe { kind = plugin, env = ["STRIPE_API_KEY", "STRIPE_ACCOUNT"] }
}
```

`env` also works with an explicit `binary`. A provider declared as an `http` endpoint runs outside dam, so it keeps whatever environment it was started with.

## Replacements

Some props can't change in place: a new droplet image or a bucket name means a new object. A provider declares these props per kind (see `GET /info` under [HTTP Provider Protocol](#http-provider-protocol)), and dam plans such a change as a replacement:

```
  -/+ web: replace do.droplet (user_data forces replacement)
```

A replacement is the same action as `dam apply --replace <address>`:

- `apply` deletes the old object, then creates the new one. With `lifecycle { create_before_destroy = true }` it creates the new object first and deletes the old one after; if that delete fails, the old object stays in state as `<address>#deposed-<hash>` and the next apply retries it.
- `lifecycle { prevent_destroy = true }` refuses the plan (`refusing to replace 'web': lifecycle.prevent_destroy is true (user_data forces replacement)`).
- Change policies see the action `replace` (`changes { forbid = ["replace"] }`, or `"destroy"`, which also forbids replacements; see [Policy as code](policy.md#change-rules)).
- A saved plan records `"replace": true`, and applying it fails if the change would now be in place, or the other way round.
- A declared prop that drifts out of band (a droplet's `monitoring` toggled in the console, say) is also repaired by a replacement: `-/+ web: replace do.droplet (monitoring (drifted) forces replacement)`.
- Props in `lifecycle.ignore_changes` never force a replacement.

Declared replacements:

| Kind | Props |
| --- | --- |
| `do.droplet` | `image`, `region`, `user_data`, `ssh_keys` (as a set), `droplet_agent`, `monitoring`, `vpc_uuid` (changed from one VPC to another), `ipv6` (turned off) |
| `do.vpc` | `region`, `ip_range` (changed from one range to another) |
| `do.tag` | `name` |
| `do.reserved_ip` | `region` |
| `do.reserved_ip_assignment` | `ip_address` |
| `do.spaces_bucket` | `name`, `region` |
| `do.spaces_key` | `grants` (as a set; a new `name` is changed in place) |
| `door.connector` | `name`, `server`, `rotate` |
| `door.token` | `subject`, `roles`, `ttl`, `no_expiry`, `server`, `rotate` |
| `aws.s3_bucket` | `bucket` |
| `aws.iam_role`, `aws.ecr_repository` | `name` |
| `aws.ec2_instance` | `ami`, `instance_type`, `key_name`, `subnet_id`, `user_data`, `desk_*`, `root_volume`, `associate_public_ip`, `ipv6_address_count` |
| `aws.security_group` | `name`, `description`, `vpc_id` |
| `aws.default_security_group` | `vpc_id` |
| `aws.vpc`, `aws.subnet` | every prop |
| `gcp.storage_bucket` | `bucket` |
| `gcp.network` | `name` |
| `cloudflare.r2_bucket` | `name` |

Adding `vpc_uuid` or `ip_range` where it was unset, or removing it, is not a replacement: the provider chose that value, and pinning it is fine. If the pinned value is not the live one, `dam-provider-do` refuses the update and asks for `dam apply --replace <address>`.

A value only known during apply (an output of a resource that is itself replaced in the same run) can turn an update into a replacement that the plan did not show. Apply then still enforces `prevent_destroy` and the change policy before deleting anything.

## Credentials in props

A token or key in a resource's props (a DigitalOcean `token`, an AWS `secret_key`, a door admin `token`) says *how* to reach the API, not *what* the object is. A provider lists such props per kind as `credentials` in `GET /info`, and dam then:

- leaves them out of the props hash, so rotating a credential plans **nothing** (no update, no replacement);
- leaves them out of the plan's diff, even when something else changed;
- still sends the current value with every call: the next real update, the reads, the delete all use the new credential;
- never treats them as replacement props, even when the kind's `replace_on` is `"*"`.

| Provider | Credential props |
| --- | --- |
| `dam-provider-do` | `token`, `spaces_access_key_id`, `spaces_secret_access_key` (every kind) |
| `dam-provider-aws` | `access_key`, `secret_key`, `session_token` (every kind) |
| `dam-provider-gcp` | `access_token` |
| `dam-provider-cloudflare` | `api_token` |
| `dam-provider-door` | `token` on `door.target`, `door.connector`, `door.token` (the `door.server` `admin_token` is the server's configuration, so changing it restarts the server) |
| `dam-provider-dial` | `token` on `dial.transit_key`, `dial.pki_ca`, `dial.pki_cert`, `dial.token`, `dial.kv_secret` |
| `dam-provider-desk` | `token` on `desk.apply`, `desk.secret` (the control plane's and agents' tokens are their configuration) |

Notes:

- State written before a provider declared its credentials still holds a hash over every prop. dam accepts that hash as long as nothing changed, so upgrading plans nothing; the first rotation after the upgrade is planned once as an update, and later ones plan nothing.
- Deleting an object that is no longer in the stack (an orphan) uses the credential stored with it, since there is no current config to take it from. If that credential was revoked in the meantime, set the new one in the provider's environment variable (it is used when the prop is absent) or put the resource back and change the prop first.
- Mark the credential `sensitive` (or pass it through a sensitive input) as before: `credentials` changes planning, not how the value is stored.

## DigitalOcean (`dam-provider-do`)

Built from `plugins/digitalocean`. It talks to the DigitalOcean v2 API with curl and to Spaces with S3 Signature V4. Resource kinds use the `do.` prefix, so dam auto-discovers `dam-provider-do`.

```dcf
inputs {
  do_token { type = string, sensitive = true }
  web_user_data { type = string, sensitive = true }
}

data {
  admin_key { kind = do.ssh_key, name = admin }
}

resources {
  app { kind = do.project, name = app, environment = Production }
  net { kind = do.vpc, name = app-net, region = nyc3, ip_range = "10.10.0.0/20" }
  workload { kind = do.tag, name = workload }
  web {
    kind = do.droplet
    name = web-1
    region = nyc3
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    vpc_uuid = "${ref.net.id}"
    tags = ["${ref.workload.name}"]
    ssh_keys = ["${data.admin_key.fingerprint}"]
    user_data = "${input.web_user_data}"
    monitoring = true
  }
  workload_fw {
    kind = do.firewall
    name = workload
    tags = ["${ref.workload.name}"]
    inbound_rules = [{ protocol = tcp, ports = "22", source_tags = ["${ref.workload.name}"] }]
    outbound_rules = [{ protocol = tcp, ports = "all", destination_addresses = ["0.0.0.0/0", "::/0"] }]
  }
  edge_ip { kind = do.reserved_ip, region = nyc3 }
  edge_ip_web { kind = do.reserved_ip_assignment, ip_address = "${ref.edge_ip.ip_address}", droplet_id = "${ref.web.id}" }
  app_resources {
    kind = do.project_resources
    project_id = "${ref.app.id}"
    resources = ["${ref.web.urn}", "${ref.edge_ip.urn}"]
  }
}
```

### Credentials

| Setting | Prop (sensitive) | Environment |
| --- | --- | --- |
| API token | `token` | `DIGITALOCEAN_TOKEN` (or `DIGITALOCEAN_ACCESS_TOKEN`) |
| API base URL | `endpoint` | `DO_API_ENDPOINT` (default `https://api.digitalocean.com`) |
| Spaces keys (`do.spaces_bucket` only) | `spaces_access_key_id`, `spaces_secret_access_key` | `SPACES_ACCESS_KEY_ID`, `SPACES_SECRET_ACCESS_KEY` |
| Spaces URL | `spaces_endpoint` | `DO_SPACES_ENDPOINT` (default `https://<region>.digitaloceanspaces.com`) |

A prop wins over the environment. An auto-discovered `dam-provider-do` gets dam's `DIGITALOCEAN_*`, `DO_*` and `SPACES_*` variables (and no other cloud's; see [Credentials from the environment](#credentials-from-the-environment)), so exporting `DIGITALOCEAN_TOKEN` is enough. You can also pass the credentials as props from sensitive inputs (`token = "${input.do_token}"` on each `do.*` resource and data source, and the Spaces key props on `do.spaces_bucket`), or start the plugin yourself and declare it with `providers { do = "http://127.0.0.1:18950" }`.

The token goes to curl on stdin, never in its arguments. It is never written to state, plan output or logs.

Tuning variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `DO_POLL_INTERVAL_MS` | 3000 | Poll interval while waiting for droplets and actions |
| `DO_WAIT_TIMEOUT_SECS` | 900 | Longest wait for one droplet or action |
| `DO_MAX_ATTEMPTS` | 5 | Attempts per request when the API answers 429 |
| `DO_MAX_RETRY_WAIT_SECS` | 30 | Cap on a single `Retry-After` wait |

### Kinds

| Kind | Props | Outputs | Changes |
| --- | --- | --- | --- |
| `do.project` | `name`, `description?`, `purpose?` (`Web Application`), `environment?` (`Development`/`Staging`/`Production`), `is_default?` | `id`, `urn`, `name`, `purpose`, `environment` | In place (PATCH) |
| `do.project_resources` | `project_id`, `resources` (URNs) | `id`, `project_id`, `resources` | In place: assigns added URNs and moves removed ones back to the default project |
| `do.vpc` | `name`, `region`, `ip_range?`, `description?` | `id`, `urn`, `name`, `region`, `ip_range` | `name` and `description` in place. `region` and `ip_range` replace the VPC. |
| `do.tag` | `name` | `id`, `name`, `urn` | A rename replaces it |
| `do.firewall` | `name`, `tags?`, `droplet_ids?`, `inbound_rules?`, `outbound_rules?` | `id`, `name`, `status`, `tags` | In place (PUT) |
| `do.droplet` | `name`, `region`, `size`, `image`, `vpc_uuid?`, `ssh_keys?`, `tags?`, `user_data?`, `monitoring?`, `ipv6?`, `backups?`, `droplet_agent?`, `graceful_shutdown?`, `allow_resize?` | `id`, `urn`, `name`, `region`, `size`, `image`, `status`, `vpc_uuid`, `ipv4_address`, `ipv4_address_private`, `ipv6_address` | See below |
| `do.reserved_ip` | `region` | `id`, `ip_address`, `urn`, `region` | `region` replaces it |
| `do.reserved_ip_assignment` | `ip_address`, `droplet_id` | `id`, `ip_address`, `droplet_id` | A new `droplet_id` reassigns in place; a new `ip_address` replaces the assignment |
| `do.spaces_bucket` | `name`, `region`, `acl?` (`private`/`public-read`), `versioning?`, `lifecycle_rules?` | `id`, `name`, `region`, `urn`, `endpoint`, `bucket_domain_name` | ACL, versioning and lifecycle in place. A name or region change replaces it. |
| `do.spaces_key` | `name`, `grants?` (`[{ bucket, permission = read/readwrite/fullaccess }]`) | `id`, `access_key`, `name`; `secret_key` (ephemeral) | Any change replaces (rotates) the key |
| `do.ssh_key` (data) | `name?`, `fingerprint?` (at least one) | `id`, `name`, `fingerprint`, `public_key` | Lookup only |

#### Firewall rules

Each rule takes:

- `protocol` (`tcp`, `udp` or `icmp`)
- `ports` (`"22"`, `"8000-9000"` or `"all"`).
- For inbound rules, the `source_*` lists: `addresses`, `tags`, `droplet_ids`, `load_balancer_uids` and `kubernetes_ids`.
- For outbound rules, the matching `destination_*` lists.

Rules, and the addresses and tags inside them, are compared as sets, so reordering them is not a change. `"0"`, `"all"` and `"1-65535"` are treated as the same port range.

#### Droplet changes

| Change | What happens |
| --- | --- |
| `name`, `tags`, `backups`, or `ipv6` turned on | In place. Tags change through `/v2/tags/<tag>/resources`. |
| `size` | Refused unless `allow_resize = true`. With it, the droplet powers off (a graceful shutdown when `graceful_shutdown = true`), resizes with `disk = false`, so the change can be reversed, then powers back on. |
| `image`, `region`, `vpc_uuid`, `user_data`, `ssh_keys`, `droplet_agent`, `monitoring`, or `ipv6` turned off | **Replace** (`-/+` in the plan): dam deletes the old droplet, then creates a new one that the plugin waits on until `active` (with `create_before_destroy`, the other way round). |

The new droplet gets a new `id`, `urn` and IP, and resources that reference them update in the same apply. A failed create is rolled back with a DELETE. `prevent_destroy` and change policies apply to these replacements (see [Replacements](#replacements)). `/update` itself only changes a droplet in place: a replace-only change that reaches it (from an older dam, say) fails with a 409 that names the prop.

`user_data` can be written as a [cloud-config table](stacks.md#cloud-init-user-data) (`user_data.cloud_config { ... }`), which dam renders to YAML. DigitalOcean accepts at most 64 KiB of it: the plugin declares that limit in `GET /info`, so dam refuses a bigger `user_data` at plan time, and the plugin itself refuses one at create. The API takes `user_data` only as a JSON string, so the plugin declares no binary props and dam refuses `compress = gzip` on it. `user_data` is sent to curl on stdin, never in its arguments. dam keeps resource props in state, however, so pass `user_data` (and any secrets inside it) from a sensitive input or `${secret.*}` to keep it masked.

#### Drift and provider IDs

Each provider ID records the API id plus a short sha256 of each managed attribute as it was last applied, for example `<droplet id>|name=…;tags=…`.

- `dam plan` and `dam drift` compare the live object with these digests. A change made outside dam shows as drift on the named keys, and `apply` puts the stored values back.
- For an imported id with no digests, the live object is compared with the desired props.
- Attributes the API never returns (`user_data`, `ssh_keys`, `droplet_agent`) are compared only with their digests.

#### Project assignment

`do.project_resources` manages the set of URNs it lists, using the provider ID `<project>|r=<urns>`.

- It never removes resources it did not add.
- On update and destroy, it moves the URNs it released back to the account's default project. DigitalOcean has no "unassign" call.
- A listed URN found in another project counts as drift.

#### Spaces

- `do.spaces_bucket` uses path-style S3 requests signed with SigV4.
- `force_destroy = true` is rejected. Destroying a bucket that still holds objects fails with "not empty", so empty it first.
- `lifecycle_rules` take `id?`, `enabled?`, `prefix?`, `expiration_days?`, `noncurrent_version_expiration_days?` and `abort_incomplete_multipart_upload_days?`.

`do.spaces_key` returns `secret_key` only as an ephemeral output: it is stored encrypted and never in plain state. DigitalOcean shows a secret only once. A new `name` is changed in place (`PUT /v2/spaces/keys/{access_key}`) and keeps the secret. A change of `grants` replaces the key (a new access key and secret; dependents get the new secret in the same apply), since DigitalOcean's documentation does not settle whether grants can be edited in place. Rotating the account `token` or the Spaces credentials plans nothing (see [Credentials in props](#credentials-in-props)).

#### Errors

| Case | Result |
| --- | --- |
| Read gets a 404 | The object is gone: the plan shows `recreate (missing externally)` |
| Read gets any other error, including an unreachable API | The plan fails |
| Delete gets a 404 | Success |
| Delete gets any other error | The resource stays in state |
| 429 | Retried after `Retry-After`, up to `DO_MAX_ATTEMPTS` |
| Unknown kind or empty provider ID | 400 |
| List endpoint | Pages are followed through `links.pages.next` |

`scripts/smoke_digitalocean.sh` runs the whole lifecycle against a stateful mock, `tests/mock_digitalocean.py`.

## AWS (`dam-provider-aws`)

Built from `plugins/aws` (SigV4-signed calls through curl; `endpoint` points a resource at LocalStack or a mock). The EC2 networking kinds:

```dcf
data {
  ubuntu { kind = aws.ssm_parameter, name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id" }
}
resources {
  vpc { kind = aws.vpc, name = main, cidr_block = "10.0.0.0/16", amazon_provided_ipv6 = true, enable_dns_hostnames = true }
  subnet {
    kind = aws.subnet
    vpc_id = "${ref.vpc.vpc_id}"
    cidr_block = "10.0.1.0/24"
    availability_zone = "us-east-1a"
    map_public_ip_on_launch = true
  }
  // Adopt the VPC's default group and strip its rules (nothing may use it by accident).
  default_sg { kind = aws.default_security_group, vpc_id = "${ref.vpc.vpc_id}" }
  bastion {
    kind = aws.security_group
    name = bastion
    vpc_id = "${ref.vpc.vpc_id}"
    ingress = [{ port = 22, cidr = "198.51.100.0/24" }]
  }
  web {
    kind = aws.security_group
    name = web
    vpc_id = "${ref.vpc.vpc_id}"
    ingress = [
      { port = 443, cidr_blocks = ["0.0.0.0/0", "::/0"] },
      { port = 22, source_security_group_id = "${ref.bastion.group_id}" },
    ]
    egress = [{ port = 443, cidr = "0.0.0.0/0" }]
  }
  app {
    kind = aws.ec2_instance
    name = app
    ami = "${data.ubuntu.value}"
    subnet_id = "${ref.subnet.subnet_id}"
    security_group_ids = ["${ref.web.group_id}"]
    root_volume { size_gb = 20, type = gp3 }
    metadata_options { http_put_response_hop_limit = 2 }
  }
}
```

**Security group rules.** Each `ingress` / `egress` item names a `protocol` (`tcp` by default; `udp`, `icmp`, `icmpv6`, `all`, or a protocol number), `port` (`"443"` or `"8000-9000"`, or `from_port`/`to_port`; required for tcp and udp; icmp takes type and code in `from_port`/`to_port`, default all) and at least one source (for egress, destination): `cidr` / `cidr_blocks` (IPv4 or IPv6), `ipv6_cidr` / `ipv6_cidr_blocks`, `source_security_group_id` / `security_group_ids`, `prefix_list_ids`, or `self = true`. A rule with no source is an error; it is never opened to `0.0.0.0/0` by default.

- A declared list is kept **exactly**: apply revokes rules that are not declared (added in the console, say) and authorizes the missing ones, revoking first so a failure leaves the group narrower, not wider. A read compares the live rules with the declared ones, so an out-of-band rule shows as drift.
- An `ingress` or `egress` that is absent is left alone. Declaring `egress` (even `egress = []`) replaces the allow-all rule AWS gives every new group.
- A new group whose rules or tags cannot be applied is deleted again, so a retry does not meet a half-configured duplicate. Its name, description and VPC cannot change in place: a change replaces the group.

**`aws.default_security_group`** adopts a VPC's default group (found by `vpc_id`): dam cannot create or delete it. Its `ingress` and `egress` default to empty, so adopting it strips AWS's defaults (all traffic from the group itself, all egress); declare rules to keep some. Destroying the resource only forgets it and leaves its rules as they are.

**`aws.ec2_instance`**

| Prop | Effect |
| --- | --- |
| `security_group_ids` | The instance's groups (a list, or comma-separated). Changed in place (`ModifyInstanceAttribute`). |
| `metadata_options` | `http_tokens` (`required` or `optional`), `http_endpoint` (`enabled` / `disabled`), `http_put_response_hop_limit` (1-64), `instance_metadata_tags`. **New instances are IMDSv2-only** (`http_tokens = "required"`) unless this says otherwise. Changed in place when declared; an instance created before this default is left as it is until `metadata_options` is declared. |
| `root_volume` | `size_gb`, `type` (`gp2`, `gp3`, `io1`, `io2`, `st1`, `sc1`, `standard`), `encrypted` (default **true**), `kms_key_id`, `delete_on_termination` (default true), `device_name` (default: the AMI's root device, looked up with `DescribeImages`). Replaces the instance. |
| `associate_public_ip` | Give the primary interface a public IPv4 address (true/false). Replaces the instance. |
| `ipv6_address_count` | IPv6 addresses on the primary interface. Replaces the instance. |
| `user_data` | Text, or a [cloud-config table](stacks.md#cloud-init-user-data). At most 16 KB (16384 bytes) in raw form, before base64, as EC2 counts it: the plugin declares the limit in `GET /info`, so dam refuses a bigger one at plan time, and the plugin refuses one at create. It is declared binary, so `compress = gzip` works: RunInstances gets the gzip bytes, which cloud-init unpacks. Replaces the instance. |

With `associate_public_ip` or `ipv6_address_count`, the subnet and groups go on the primary network interface (AWS refuses them at both levels). Outputs: `id`, `name`, `ip` (the public address, else the private one), `private_ip`, `public_ip`, `ipv6_address`, `instance_type`.

**VPCs and subnets.** `aws.vpc` takes `amazon_provided_ipv6` (output `ipv6_cidr_block`, filled in by the next read), `enable_dns_hostnames`, `enable_dns_support`, `name` and `tags`. `aws.subnet` takes `availability_zone` (output `az`), `map_public_ip_on_launch`, `ipv6_cidr_block`, `assign_ipv6_address_on_creation` (needs `ipv6_cidr_block`), `name` and `tags`. A setting that cannot be applied removes the new VPC or subnet again. Any change to either kind replaces it.

**Data lookups.** `aws.ami` (`name_filter`, `owner`) finds an image by name. `aws.ssm_parameter` (`name`) reads a Systems Manager parameter, such as AWS's public `/aws/service/...` AMI ids: outputs `value` (also `id`), `version`, `type`, `data_type`, `arn`. A `SecureString` parameter is refused, since data outputs are stored in plain state. A lookup that only some runs need takes `when` (`when = "${input.aws_twin}"`), and is then not read, nor needs AWS credentials, while it is false (see [Stacks](stacks.md#conditional-data-sources)).

`scripts/smoke_aws.sh` runs these kinds through dam against a stateful mock, `tests/mock_ec2.py`.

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
- `clients` — MAC allowlist: a map from MAC to the ports it may reach (`{ "aa:bb:cc:11:22:33" = [22, 443, "2456-2457"] }`), or a list of `"<mac>=<port1>,<port2>,..."` strings. A client's ports apply to TCP and UDP, on the Root Node and through the forwards.
- `forwards?` — DNAT forwards into the homelab VLAN, as named entries, a map, or a list (see below)
- `allow_egress_ports?` — optional outbound TCP ports from homelab VLAN to WAN (e.g. `["80", "443"]`)
- `deadman_guard?` / `deadman_secs?` — snapshots `nft list ruleset`, reloads rules, opens a fresh SSH verification connection, and auto-reverts if SSH access breaks (prevents firewall lockouts)
- `vpn_iface?` / `vpn_ports?` — optional WireGuard / Tailscale ingress interface (e.g. `vpn_iface = "tailscale0"`, `vpn_ports = ["443", "2456-2458"]`)

```dcf
root_firewall {
  kind          = ssh.nftables_edge
  host          = "192.168.10.2"
  house_iface   = "eth0.10"
  homelab_iface = "eth0.20"
  house_cidr    = "192.168.10.0/24"
  homelab_cidr  = "10.20.0.0/24"
  clients {
    "aa:bb:cc:11:22:33" = [22, 443, 9200, 9202, "2456-2457", 25565]
  }
  forwards {
    valheim   = { protocol = "udp", port = "2456-2457", to = "10.20.0.20" }
    minecraft = { port = 25565, to = "10.20.0.20" }
  }
}
```

A named forward takes `port` (a port or `LOW-HIGH` range on the house interface), `to` (the IPv4 target), and optional `protocol` (`"tcp"`, the default, or `"udp"`) and `to_port` (defaults to the same port or range). The name is only a label. The shorter forms are equivalent: a map from `"[tcp|udp:]PORT[-PORT]"` to `"IPv4[:PORT[-PORT]]"` (`{ "udp:2456-2457" = "10.20.0.20" }`), or a list of `"udp:2456-2457->10.20.0.20:2456-2457"` strings. A target without a port keeps the forwarded port(s). A named entry with a missing field or another protocol is rejected, never dropped.

Interface names match `[A-Za-z0-9_.-]{1,15}`. CIDRs are IPv4 addresses with an optional `/0`–`/32` prefix. Client keys are MAC addresses (`aa:bb:cc:11:22:33`). Ports are numbers from 1 to 65535 or `LOW-HIGH` ranges. The dead-man guard keeps its ruleset snapshot and timer PID in `/run/dam/`.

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

- `door.server` — run `door server` locally or over SSH (`host?`, `bind?`, `port?`, `tunnel_port?`, `connector_port?`, `tls_cert?`, `tls_key?`, `ui?`, `dev?`, `config?` — auto-uploads local `door.dcf` over SSH with SHA-256 drift detection!, `dial_addr?`, `admin_token?`, `state?`, `version?` → outputs `addr`, `ui_url`, `tunnel_port`, `connector_port`, `connector_addr`, `tls`, `tls_pin`)
- `door.target` — declaratively register zero-trust backend targets via Door's HTTP API (`server?`, `token?`, `ca?`, `pin?`, `name`, `protocol?`, `address`, `via?`, `description?`, `allowed_roles?`, `require_approval?`, `record_session?`, `max_session_secs?`)
- `door.connector` — an outbound [connector](https://17robots.github.io/door/connectors.html) on the gateway (`server?`, `token?`, `ca?`, `pin?`, `name`, `description?`, `roles?`, `max_client_sessions?`, `rotate?` → outputs `name`, `server`, `status`, `connected`, `last_seen`, `version`, `remote_addr`, `roles`, `max_client_sessions`, `token_sha256`; `token` is ephemeral)

**TLS and connectors (door 0.4.0+).** `tls_cert` and `tls_key` (PEM paths on the host; locally they resolve against the stack directory) turn on TLS for the API, the tunnel port and the connector port, and `connector_port` sets the port connectors link in on (door's default is 9203; `0` turns connectors off). With TLS, `addr` is `https://…`, and `tls_pin` is the `sha256:` public-key pin the server printed at start (read from its log locally, from the unit's journal over SSH). `connector_addr` is the `host:port` to give `door connector run --gateway`.

These three props are **version-gated**: dam passes `--tls-cert`, `--tls-key` and `--connector-port` only to a door it knows is 0.4.0 or newer, the same way it decides whether secrets go through the environment (see **Secrets in process arguments** above). With a pinned or resolved release older than 0.4.0 the apply fails before anything starts, rather than run a server that would ignore the flags and serve plain HTTP. With `version = "installed"` or a `bin` override dam runs `door version` (locally, or on the host over SSH) to find out; if it can't tell, it refuses too. A door.server without these props works with any door version, as before.

**Checking the gateway's certificate.** door.target and door.connector call the gateway's API with the admin `token`. For an `https://` server they always check its certificate: against the system roots by default, against `ca` (a PEM file; `DOOR_CA` otherwise), and/or against `pin` (`sha256:<hex>`, `DOOR_PIN` otherwise). A `pin` on its own replaces the chain check, like an SSH host key, so a self-signed certificate works; with `ca` both must hold. Setting `ca` or `pin` on a plain `http://` server is an error, since the admin token would travel unencrypted. `pin` needs the Linux build of the provider (on macOS, use `ca`). (Earlier releases of the provider did not check certificates on `https://` servers.)

```dcf
resources {
  door {
    kind = door.server
    host = "gw.example.com"
    bind = "0.0.0.0"
    version = "0.4.0"
    tls_cert = "/etc/door/tls/fullchain.pem"
    tls_key = "/etc/door/tls/privkey.pem"
    admin_token = "${input.door_admin_token}"
    config = "./door.dcf"
  }
  vpc_a {
    kind = door.connector
    server = "${ref.door.addr}"
    token = "${input.door_admin_token}"
    pin = "${ref.door.tls_pin}"
    name = "vpc-a"
  }
  trackr_db {
    kind = door.target
    server = "${ref.door.addr}"
    token = "${input.door_admin_token}"
    pin = "${ref.door.tls_pin}"
    name = "trackr-db"
    protocol = postgres
    address = "10.20.0.21:5432"
    via = ["vpc-a"]
    allowed_roles = ["dba"]
  }
  connector_host {
    kind = do.droplet
    name = "vpc-a-connector"
    region = nyc3
    size = s-1vcpu-1gb
    image = ubuntu-24-04-x64
    // Reaches the droplet only through the ephemeral output: never in dam's state or plan.
    user_data = "#!/bin/sh\ninstall -m 0600 /dev/null /etc/door/connector.token\nprintf '%s' '${ref.vpc_a.token}' > /etc/door/connector.token\n"
  }
}
```

- **The connector token** (`dcn_…`) is shown by door once, so `door.connector` returns it **only** as the ephemeral output `token`: dam keeps it AEAD-encrypted in the state's secrets table, and `${ref.<connector>.token}` resolves it for other resources. A prop that uses it is stored as `<ephemeral>` in the plain state rows and shown that way in plans, like a sensitive input; the real props are kept in the encrypted copy. An in-place update (a changed `description`, `roles`, `ca`, `pin` or `token`) keeps the stored token.
- **Rotating**: any change of `rotate` (or of `name` or `server`) replaces the connector: dam revokes the old token, which drops its link and cuts its tunnels (the old `door connector run` exits with code 3), then mints a new one. Resources that read `${ref.<connector>.token}` are updated with it in the same apply.
- **Reads**: a connector that was revoked outside dam, or has no token, reads as missing, so the next apply mints a new token. A gateway that doesn't answer at all (its door.server stopped) makes door.connector and door.target read as drifted, so the apply that restarts the server then checks them again, keeping the stored token. A gateway that refuses the admin token, answers with an error, or fails the certificate check is an error, never "gone".
- **Deletes** revoke the connector. A failed revoke fails the destroy and keeps the connector in state, since its token may still work.
- **Creating** a connector that already has an active token that dam did not mint fails (door answers `409`): revoke it on the gateway (`door connector revoke <name>`) and apply again.
- `via` takes one connector name or a list. dam checks that the gateway has connectors (door 0.4.0+) before it sends a `via` target, because an older gateway would drop `via` and dial the target itself; a target whose `via` was changed or removed outside dam reads as drift.
- `description` is sent with the connector, but door 0.4.0 keeps descriptions only for connectors declared in `door.dcf`.
- **Client tunnels (door 0.6.0+).** `roles` are the roles the connector holds for its own [client tunnels](https://17robots.github.io/door/connectors.html#client-tunnels-clients-on-a-connector-host): processes on the connector's host reach the targets whose `allowed_roles` name one of them, as the identity `connector:<name>`. Creating the connector passes them; changing them is an **in-place update** (`POST /v1/connectors/:name/roles`, like `door connector roles`), which keeps the token and cuts the live client sessions the new roles no longer allow; the plan shows it as one (`~ roles: [log-shipper] -> []`). `roles = []` removes every role; leaving `roles` unset leaves them to the gateway (e.g. `door.dcf`). Each role is 1 to 64 characters without spaces or commas, and `admin` and `*` are refused, as door refuses them for a connector. Roles changed on the gateway since dam applied them read as drift, in any order.
- `max_client_sessions` (1 to 128; door's default is 16) is the connector's limit of open client sessions. door sets it **only from `door.dcf`** (`connectors { "<name>" { max_client_sessions = 8 } }`, which door.server's `config` uploads), never over its API, so dam cannot change it: it checks the gateway's value instead. A mismatch reads as drift, and create or update fails before changing anything, naming the `door.dcf` entry to set. It is not a replacement, since a new connector would get door's default too.
- Both props need a gateway with client tunnels. dam checks for them before it sends either (door 0.6.0 answers a `roles` request without `roles` with `400`, an older door has no such route), and fails with an error naming door 0.6.0 rather than mint a connector the older gateway would give no roles. A stack without them (or with `roles = []`) works against any door 0.4.0 or newer, as before.

#### `door.token`

A non-admin client token (`door token create`), such as a log shipper's or a CI job's:

```dcf
resources {
  door {
    kind = door.server             // the gateway, as above
    host = "gw.example.com"
    admin_token = "${input.door_admin_token}"
  }
  ship {
    kind = door.token
    server = "${ref.door.addr}"
    token = "${input.door_admin_token}"
    roles = ["log-shipper"]
    ttl = "30d"
    description = "vector on the edge hosts"
  }
  ship_token {
    kind = ssh.file
    host = "edge-1"
    path = "/etc/vector/door.token"
    mode = "0600"
    content = "${ref.ship.token}"
  }
}
```

- `roles` is required (a list or one string; no commas inside a role). `subject` defaults to the resource address and must not start with `dial:` (door reserves that for dial-issued identities). `ttl` takes seconds or a number with `s`, `m`, `h`, `d` or `w` (default `24h`, at most `365d`); `no_expiry = true` mints a token that never expires and excludes `ttl`.
- The token is **only** an ephemeral output: dam keeps it encrypted and never in plain state or plan output. The other outputs are `id`, `server`, `subject`, `roles`, `expires_at`, `description` and `token_sha256`.
- A change of `subject`, `roles`, `ttl`, `no_expiry`, `server` or `rotate` replaces the token: dam revokes the old one, mints a new one, and updates the resources that read `${ref.<name>.token}` in the same apply. A new `description` is an in-place update that keeps the token (door 0.4.1 has no token descriptions, so it lives in dam's state only).
- A token that expired or was revoked on the gateway reads as missing, so the next apply mints a new one. A gateway that does not answer reads as drifted (as for `door.target`). Deleting the resource revokes the token; a token the gateway no longer knows counts as revoked, and any other failure fails the destroy and keeps the token in state.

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

## Terraform / OpenTofu providers (`dam-provider-tf`)

`dam-provider-tf` runs any Terraform or OpenTofu Registry provider for resources and data
sources of kind `tf.<type>`. It needs `tofu` (or `terraform`) on `PATH`, or its path in
`DAM_TF_BIN`. Name the provider with `provider_source` (and pin it with
`provider_version`); `provider_config` is the provider's configuration block.

```dcf
inputs {
  pet_length = 2
}

resources {
  pet {
    kind = tf.random_pet
    provider_source = "hashicorp/random"
    provider_version = "~> 3.6"
    length = "${input.pet_length}"
  }
  key {
    kind = tf.tls_private_key
    provider_source = "hashicorp/tls"
    provider_config {
      proxy { from_env = false }
    }
    algorithm = ED25519
  }
  cert {
    kind = tf.tls_self_signed_cert
    provider_source = "hashicorp/tls"
    private_key_pem = "${ref.key.private_key_pem}"
    validity_period_hours = 24
    allowed_uses = [digital_signature, server_auth]
    subject {
      common_name = example.test
    }
  }
  marker {
    kind = tf.null_resource
    // `triggers` (like `count`, `when`, `lifecycle`) is a dam key: the props block
    // passes it to the provider.
    props {
      provider_source = "hashicorp/null"
      triggers { pet = "${ref.pet.id}" }
    }
  }
}

data {
  ca {
    kind = tf.local_file
    provider_source = "hashicorp/local"
    filename = "./ca.pem"
  }
}

outputs {
  pet = "${ref.pet.id}"
  cert = "${ref.cert.cert_pem}"
}
```

Props are the resource's arguments, written as DCF: nested blocks are tables (`subject { ... }`;
a list of tables for a repeated block), lists and sets are lists, maps are tables. Outputs
are every attribute of the object, as `tofu show -json` has it.

How the bridge maps the lifecycle:

- **Plan.** dam's read of an object plans the desired props with tofu (`tofu plan` with a
  refresh). An object the refresh does not find is gone, and dam plans a new one. A change
  the refresh found is drift (`drifted_keys` names the attributes). A change tofu can only
  make by replacing the object is a replacement in dam's plan: `-/+ pet: replace
  tf.random_pet (length forces replacement)`, so `prevent_destroy`, `create_before_destroy`
  and change policies see it. Anything else is an in-place update. A value dam only knows
  during apply is checked again then.
- **State.** Each object gets a work directory under `.dam/tf` (relative to where dam runs),
  but it is only a cache: the object's tofu state travels in dam's state, encrypted (the
  provider protocol's `private` data), so a plan on another machine (S3 or PostgreSQL
  state) finds the same objects. A destroy removes the directory.
- **Sensitive values.** Attributes the provider marks sensitive (`random_password.result`,
  `tls_private_key.private_key_pem`) are ephemeral outputs: kept encrypted, masked in plans
  and outputs, never in the plain state. The same goes for a data source's (`local_sensitive_file.content`).
  The work directories hold tofu's state in plaintext, as `.dam/master.key` sits beside the
  state; keep `.dam` private.
- **Import.** `dam import stack.dcf <address> <id>` takes the provider's import id
  (`tofu import`'s) and adopts the object without changing it.
- **Paths.** A string prop that starts with `./` or `../` is relative to the stack's
  directory (tofu sees it rebased onto its work directory). A literal `${` (written `$${`
  in DCF) stays literal for tofu.
- **Providers.** Registry downloads are shared through `TF_PLUGIN_CACHE_DIR` (default
  `.dam/tf/plugin-cache`). The plugin gets dam's `TF_*` and `DAM_TF_*` variables (such as
  `TF_CLI_CONFIG_FILE`, `TF_TOKEN_*`, `DAM_TF_TIMEOUT`, the seconds one tofu command may take,
  default 3600); list a provider's own credentials in `providers { tf { env = [DATADOG_API_KEY] } }`.

Limits: a data source can't read a resource's outputs before that resource exists (dam
reads data sources before it applies), and attributes named after dam keys (`kind`,
`depends_on`, `triggers`, `lifecycle`, `sensitive`, `count`, `for_each`, `when`, `props`)
go inside `props { }`. `dam tf-schema <provider>` turns a provider's schema into typed DCF
for `dcf lsp` (see [Migrating](migrating.md#terraform-providers-dam-has-no-plugin-for)).
`scripts/smoke_tf.sh` (`just smoke-tf`; CI runs it) runs all of this against the random,
null, tls, local and time providers.

## Writing Custom Plugins (`dam plugin init`)

Scaffold a ready-to-compile pure-Dyn HTTP provider plugin for any API or internal service:

```bash
dam plugin init stripe
cd dam-provider-stripe
dyn build . --output dam-provider-stripe
```

### HTTP Provider Protocol

dam sends request bodies of up to 1 MiB (props such as `user_data` included) and fails a
bigger one before sending, naming the resource. The bundled plugins accept that much; a
plugin built on `std/net/http/evented` needs `upload_size`/`upload_count` in its server
config for bodies over its 16 KiB receive buffer (`dam plugin init` sets them).

Every provider plugin listens on `--port <PORT>` and implements these JSON endpoints:

- `GET /health` → `{"status":"ok","provider":"...","resources":[...]}`
- `GET /info` (optional) → the props whose change needs a new object, per kind: `{"replace_on":{"x.vm":["image",{"key":"ipv6","from":true,"to":false,"default":false}]}}`. dam asks every HTTP provider when it starts the stack's providers and plans such changes as [replacements](#replacements). A string names a top-level prop (`"*"`: every prop). A table narrows it: `default` is the value of an unset prop, `from`/`to` limit it to a change from/to that value, `set_only = true` ignores adding or removing the prop, and `unordered = true` compares a list as a set. Without `/info` (any non-2xx answer), every change stays an update. The same answer may list credential props per kind (`"*"`: every kind of the provider): `{"credentials":{"x.vm":["token"],"*":["api_key"]}}`. dam leaves them out of the props hash and the diff, so rotating one plans nothing, and still sends the current value (see [Credentials in props](#credentials-in-props)). It may also cap the size of a string prop per kind: `{"limits":{"do.droplet":{"user_data":{"max_bytes":65536}}}}`. dam then fails a plan or apply whose resolved value is bigger (`resource 'web' (do.droplet): user_data is 70123 bytes; the digitalocean provider accepts at most 65536 bytes`), before anything is sent; a value that waits on an unknown `${ref.*}` is checked at apply. And it may take some props as arbitrary bytes: `{"binary":{"aws.ec2_instance":["user_data"]}}`. Only such a prop may be a [cloud-config](stacks.md#cloud-init-user-data) with `compress = gzip`; dam then sends the base64 of the gzip bytes and names the prop in the request's `"binary_props":["user_data"]`, and the plugin must decode it rather than treat it as text. A request without `binary_props` carries text, as before; dam refuses `compress` on a prop the provider doesn't declare binary.
- `POST /read` → receives `{"address","kind","provider_id","base_dir","props"}` and returns `{"exists","drifted","provider_id","outputs"}`, optionally with `"drifted_keys":["prop",...]` so `lifecycle.ignore_changes` can ignore drift in just those props, and `"replace_keys":["prop",...]`: the props whose change from the applied value (or drift) needs a new object, for a provider that only knows that per change (the tf bridge asks tofu); dam plans a replacement for them as for the `GET /info` rules. For a resource in state, dam (0.24.1+) also sends `"applied_props"`: the props as it last applied them. `drifted` means the live object no longer matches **those**: compare with `applied_props` when it is there, and with `props` (the desired props) only when it is not (an import, an older dam, or a body that would be over the 1 MiB limit with both). A prop changed in the stack is not drift: dam diffs the desired props against the applied ones itself and plans an update (`~ roles: [a] -> []`), or a replacement. Comparing with `props` would show such a change as `! x: repair drift (modified externally)` with no diff. `props` still says where and how to reach the object
- `POST /create` / `POST /update` → returns `{"exists":true,"drifted":false,"provider_id","outputs"}`
- Any answer may carry `"private":"..."`, the provider's own data for the object (the tf bridge's tofu state). dam keeps it encrypted with the state's secrets (never in plans, outputs or redacted snapshots) and sends it back as `"private"` in every later `/read`, `/update` and `/delete` of that object: a create's replaces it, an update that has none keeps it. It is how a provider stays stateless across machines.
- `POST /delete` → returns `{"exists":false,"outputs":{}}`

Errors and "not found" must be kept apart:

- Answer `"exists": false` from `/read` only when the object is definitely gone (the upstream API said 404 / not found). For anything else (network failure, auth error, throttling, 5xx) return a non-2xx status with `{"error":"..."}`: dam then fails the plan instead of creating a duplicate.
- `/create` and `/update` must return a JSON object with `exists` not `false`. `/create` must include a non-empty string `provider_id`; `/update` may omit it to keep the current one. Anything else (`{}`, `[]`, `null`, an empty id) fails the apply as a "malformed provider response" and nothing is recorded.
- `/delete` of an object that is already gone should succeed; any other failure should be an error, so dam keeps the object in state and retries.
