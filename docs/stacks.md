# Stacks, DAGs & Lifecycle

A Dam stack declares typed `inputs`, `providers`, `resources`, and `outputs` in a single schema-validated DCF file (`//@schema $dam/stack`).

## Expressions & Implicit DAG Ordering

Reference inputs, secrets, and upstream resource outputs directly inside string properties:

- `${input.<name>}` — typed stack input (overridable via `--var k=v` or `--vars-file f.dcf`)
- `${secret.<name>}` — decrypted AEAD secret from state (never written in plaintext to state snapshots)
- `${ref.<resource>.<attr>}` — output attribute from another resource (automatically adds a DAG edge!)

Dam validates the dependency graph at plan time, rejects cycles, applies in topological order, and destroys in reverse topological order. Inspect the graph with `dam graph infra.dcf` (or `--dot` for Graphviz).

## Stack-Relative Paths

All relative paths in `local.dir`, `local.file`, `local.template_dcf`, `local.exec` (`workdir`), and HTTP provider plugins (via the `base_dir` RPC field) resolve relative to the directory containing the `.dcf` stack file — so `dam apply infra/dev.dcf`, `cd infra && dam apply dev.dcf`, and `desk apply deploy/dev.dcf --with-infra` behave identically.

## Lifecycle Guardrails

Protect stateful resources and control replacement behavior with `lifecycle` and `sensitive`:

```dcf
resources {
  postgres {
    kind = aws.rds_instance
    lifecycle {
      prevent_destroy = true
      ignore_changes = [instance_class]
    }
    sensitive = [master_password]
    props {
      identifier = "pulse-prod-pg"
      master_password = "${secret.db_master_password}"
    }
  }
  worker_a {
    kind = aws.ec2_instance
    lifecycle {
      create_before_destroy = true
    }
    props {
      name = "pulse-prod-worker-a"
      ami = "${ref.worker_ami.artifact_id}"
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
