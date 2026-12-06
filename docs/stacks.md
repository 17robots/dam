# Stacks, DAGs & Lifecycle

A Dam stack declares typed `inputs`, `providers`, `resources`, and `outputs` in a single schema-validated DCF file (`//@schema $dam/stack`).

## Expressions & Implicit DAG Ordering

Reference inputs, secrets, and upstream resource outputs directly inside string properties:

- `${input.<name>}` — typed stack input (overridable via `--var k=v` or `--vars-file f.dcf`)
- `${secret.<name>}` — decrypted AEAD secret from state (never written in plaintext to state snapshots)
- `${data.<name>.<attr>}` — attribute from a read-only `data` source (queried live, never owned or destroyed)
- `${ref.<resource>.<attr>}` — output attribute from another resource (automatically adds a DAG edge!)
- `${each.index}`, `${each.key}`, `${each.value}` — dynamic expansion variables inside `count` / `for_each` resources

## Dynamic Resources (`count`, `for_each`, `when`), `data` Sources & `moved` Blocks

```dcf
data {
  ubuntu { kind = aws.ami, name_filter = "ubuntu-24.04" }
}

moved = [
  { from = old_vpc, to = main_vpc }
]

resources {
  main_vpc { kind = aws.vpc, cidr_block = "10.0.0.0/16" }

  subnet {
    kind = aws.subnet
    for_each { a = "10.0.1.0/24", b = "10.0.2.0/24" }
    vpc_id = "${ref.main_vpc.vpc_id}"
    cidr_block = "${each.value}"
    az = "us-east-1${each.key}"
  }

  worker {
    kind = aws.ec2_instance
    count = "${input.worker_count}"
    when = "${input.enable_workers}"
    name = "worker-${each.index}"
    ami = "${data.ubuntu.image_id}"
  }
}
```

## Saved Checksummed Plans (GitOps / PR Safety)

```bash
dam plan infra/prod.dcf --out prod.plan.json
# After PR review, apply that exact plan (aborts if stack or live state drifted!):
dam apply prod.plan.json
```

Dam validates the dependency graph at plan time, rejects cycles, applies in topological order, and destroys in reverse topological order. Inspect the graph with `dam graph infra.dcf` (or `--dot` for Graphviz).

## Stack-Relative Paths

All relative paths in `local.dir`, `local.file`, `local.template_dcf`, `local.exec` (`workdir`), and HTTP provider plugins (via the `base_dir` RPC field) resolve relative to the directory containing the `.dcf` stack file — so `dam apply infra/dev.dcf`, `cd infra && dam apply dev.dcf`, and `desk apply deploy/dev.dcf --with-infra` behave identically.

## Lifecycle Guardrails

Protect stateful resources and control replacement behavior with `lifecycle` and `sensitive`:

```dcf
resources {
  postgres {
    kind = aws.rds_instance
    identifier = pulse-prod-pg
    master_password = "${secret.db_master_password}"
    sensitive = [master_password]
    lifecycle {
      prevent_destroy = true
      ignore_changes = [instance_class]
    }
  }
  worker_a {
    kind = aws.ec2_instance
    name = pulse-prod-worker-a
    ami = "${ref.worker_ami.artifact_id}"
    lifecycle {
      create_before_destroy = true
    }
  }
}
```

- **`prevent_destroy = true`**: blocks `dam destroy` or resource removal until explicitly disabled.
- **`create_before_destroy = true`**: provisions the replacement resource before tearing down the old one.
- **`ignore_changes = [prop]`**: suppresses diffs for externally managed properties.
- **`sensitive = [prop]`**: redacts values as `(sensitive)` in plan diffs (alongside automatic redaction of common secret keys like `*password*`, `*token*`, `*secret*`).

## Targeted Operations

Operate on a subset of resources or force replacement without touching the rest of the stack:

```bash
dam plan infra.dcf --target worker_a
dam apply infra.dcf --replace worker_a
dam destroy infra.dcf --target dns_staging
```
