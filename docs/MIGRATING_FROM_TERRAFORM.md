# Migrating from Terraform / OpenTofu to Dam

`dam` gives you a typed, schema-validated DCF infrastructure engine with zero HCL quirks, native AEAD/KMS secret encryption, Policy-as-Code, and a direct bridge to the entire **4,000+ Terraform / OpenTofu provider ecosystem**.

## 1. Use Any Existing Terraform / OpenTofu Provider Immediately (`dam-provider-tf`)

`dam-provider-tf` ships alongside `dam` and is auto-discovered on `PATH`. Prefix any Terraform resource type with `tf.`:

```dcf
//@schema $dam/stack
name = enterprise-infra

resources {
  monitor {
    kind = tf.datadog_monitor
    provider_source = "DataDog/datadog"
    provider_version = "~> 3.40"
    name = "API 5xx Rate"
    type = "metric alert"
    query = "avg(last_5m):sum:http.errors{service:api} > 5"
  }
  summary {
    kind = local.template_dcf
    path = "./generated/alerts.dcf"
    data {
      MONITOR_ID = "${ref.monitor.id}"
    }
  }
}
```

## 2. Generate Typed DCF Schemas for `dcf lsp` Autocomplete

Compile any Terraform provider's JSON schema into native DCF schemas:

```bash
dam tf-schema DataDog/datadog --version "~> 3.40"
# Installs ~/.dam/schemas/providers/tf_datadog.schema.dcf and updates $dam/stack!
```

## 3. Adopt Existing Cloud Resources Zero-Downtime

```bash
dam import infra.dcf uploads my-existing-s3-bucket --generate
dam plan infra.dcf --detailed-exitcode
```

## 4. Concept Mapping (Terraform → Dam)

| Terraform / OpenTofu | Dam Native Equivalent |
|---|---|
| `variable` / `tfvars` | Typed `inputs { ... }` + `--var k=v` / `--vars-file` |
| `resource` / `data` | `resources { ... }` / `data { ... }` |
| `module` | `modules { <name> { source = "./mod.dcf", ... } }` + `${module.<name>.<out>}` |
| `moved { from = ... to = ... }` | `moved = [{ from = ..., to = ... }]` |
| S3 + DynamoDB / Postgres backend | Native `state { driver = s3 ... }` (AEAD-encrypted) or `--pg-url` (`sslmode=verify-full`) |
| Sentinel / OPA / Checkov | Built-in `dam policy check` & `--policy security.dcf` (exit code 3) |
| External KMS state encryption | Native `DAM_KMS_KEY` (`vault://`, `aws-kms://`, `gcp-kms://`) + `dam secret rewrap` |
| `terraform plan -out=tfplan` | `dam plan infra.dcf --out plan.json && dam apply plan.json` (SHA-256 verified) |
