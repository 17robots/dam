# Migrating to Dam

Dam brings Terraform/OpenTofu-style declarative Infrastructure as Code to typed [DCF](https://17robots.github.io/dcf/) — replacing HCL, Terragrunt wrappers, and separate image-build glue with one DAG, encrypted state, and pure-Dyn provider plugins.

## From Terraform / OpenTofu

If you already know Terraform or OpenTofu, every core command and lifecycle primitive maps 1-to-1.

### Concept Mapping

| Terraform / OpenTofu | Dam |
| --- | --- |
| `main.tf` / HCL | `infra.dcf` (`//@schema $dam/stack`) |
| `variable "region" { ... }` | `inputs { region = us-east-1 }` (or full `{ type = string, sensitive = true, description = "..." }`) |
| `resource "aws_s3_bucket" "uploads" { ... }` | `resources { uploads { kind = aws.s3_bucket, bucket = "..." } }` (flat props, or explicit `props { ... }`) |
| `${aws_s3_bucket.uploads.bucket}` | `${ref.uploads.bucket}` (implicit DAG edge) |
| `var.region` | `${input.region}` |
| `output "bucket" { ... }` | `outputs { bucket = "${ref.uploads.bucket}" }` |
| `lifecycle { prevent_destroy, create_before_destroy, ignore_changes }` | `lifecycle { prevent_destroy, create_before_destroy, ignore_changes }` |
| `sensitive = true` | `sensitive = [prop_name]` + AEAD `dam secret` (`${secret.name}`) |
| `terraform plan -detailed-exitcode` | `dam plan infra.dcf --detailed-exitcode` (`0` clean, `2` changes, `1` error) |
| `terraform apply -target=... -replace=...` | `dam apply infra.dcf --target ... --replace ...` |
| `terraform state list\|show\|mv\|rm` | `dam state list\|show\|mv\|rm` |
| `terraform import` | `dam import infra.dcf <addr> <provider_id>` |
| `terraform refresh` / `destroy` | `dam refresh` / `dam destroy` |
| S3 + DynamoDB remote state backend | `--pg-url postgres://...` (PostgreSQL state + advisory lock) |
| Provider registry binaries (gRPC) | Bundled pure-Dyn HTTP plugins + `dam plugin init <name>` |

### Side-by-Side Example

**Before (`main.tf`):**

```hcl
variable "region" {
  type    = string
  default = "us-east-1"
}

resource "aws_s3_bucket" "uploads" {
  bucket = "acme-pulse-prod-uploads"
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_instance" "worker" {
  ami           = var.worker_ami
  instance_type = "t3.medium"
  lifecycle {
    create_before_destroy = true
  }
}

output "worker_ip" {
  value = aws_instance.worker.public_ip
}
```

**After (`infra/prod.dcf`):**

```dcf
//@schema $dam/stack
name = pulse-prod-infra

inputs {
  region = us-east-1
}

resources {
  worker_ami {
    kind = draw.image
    recipe = "../draw/envs/prod/worker_ami.dcf"
  }
  uploads {
    kind = aws.s3_bucket
    bucket = "acme-pulse-prod-uploads"
    region = "${input.region}"
    lifecycle { prevent_destroy = true }
  }
  worker {
    kind = aws.ec2_instance
    name = "pulse-prod-worker"
    ami = "${ref.worker_ami.artifact_id}"
    instance_type = "t3.medium"
    region = "${input.region}"
    lifecycle { create_before_destroy = true }
  }
}

outputs {
  worker_ip = "${ref.worker.ip}"
}
```

Notice three simplifications over Terraform:
1. **Zero provider boilerplate by default**: `dam-provider-draw` and `dam-provider-aws` are auto-discovered on `PATH` from resource kinds (`draw.*`, `aws.*`). Need a custom binary path, args, or remote HTTP endpoint? Add `providers { aws = "./custom-aws" }` or `{ kind = http, endpoint = "..." }`.
2. **No separate Packer step**: `worker_ami` (`draw.image`) lives right inside the same DAG as `worker` (`aws.ec2_instance`).
3. **No plaintext secrets in `terraform.tfstate`**: `dam secret set` stores secrets AEAD-encrypted and injects `${secret.<name>}` only in memory at apply time.

## From Terragrunt & Workspaces

Terragrunt exists primarily to keep multi-environment Terraform DRY and pass outputs between stacks. In Dam:
- **DRY stacks**: share common config across `infra/dev.dcf`, `infra/staging.dcf`, and `infra/prod.dcf` with native DCF `extend` and `--vars-file`.
- **Clean state isolation**: each environment points to its own `state { path = ".dam/<env>.db" }` (or distinct stack name in `--pg-url`).
- **Typed handoff to workloads**: use `local.template_dcf` (or `dam output --dcf`) to emit plain `.dcf` files that [Desk](https://17robots.github.io/desk/) imports via `use`.

## From Pulumi / AWS CDK

If you use Pulumi or CDK because you needed custom logic or APIs Terraform didn't support:
- Keep your declarative stack clean and schema-validated in DCF (zero Node/Python dependency trees or synthesis steps).
- Whenever you need custom provisioning logic against an internal API or SaaS service, scaffold a tiny compiled pure-Dyn HTTP provider with `dam plugin init <name>` (5 JSON routes: `/health`, `/read`, `/create`, `/update`, `/delete`).
