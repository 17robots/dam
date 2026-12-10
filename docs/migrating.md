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
| `data "aws_ami" "base" { ... }` | `data { base { kind = aws.ami, ... } }` and `${data.base.image_id}` |
| `module "net" { source = ... }` | `modules { net { source = "./mod.dcf", ... } }` and `${module.net.<output>}` (see [Configuration schema](CONFIG.md#modules)); a `git::URL//PATH?ref=REF` or an `https://...tar.gz//PATH?checksum=sha256:HEX` source is fetched by `dam modules get` and pinned in `dam.lock` (registry sources are not supported: point at the module's git repository) |
| `moved { from = ..., to = ... }` | `moved = [{ from = ..., to = ... }]` |
| `${aws_s3_bucket.uploads.bucket}` | `${ref.uploads.bucket}` (implicit DAG edge) |
| `var.region` | `${input.region}` |
| `output "bucket" { ... }` | `outputs { bucket = "${ref.uploads.bucket}" }` |
| `lifecycle { prevent_destroy, create_before_destroy, ignore_changes }` | `lifecycle { prevent_destroy, create_before_destroy, ignore_changes }` |
| `precondition` / `postcondition` blocks, `check` blocks | `lifecycle { precondition { value, condition, message } }` (`${self.ATTR}` in a postcondition), an output's `precondition`, and `checks { NAME { assert { ... } } }`; conditions are input-validation predicates, not expressions (see [Conditions](stacks.md#preconditions-postconditions-and-checks)) |
| `terraform test` (`*.tftest.hcl`, `mock_provider`, `override_resource`) | `dam test` (`*.test.dcf`, `mock_providers`, `override_resource`, `override_data`, `expect_error`); see [Testing stacks](testing.md) |
| `sensitive = true` | `sensitive = [prop_name]` + AEAD `dam secret` (`${secret.name}`) |
| `terraform plan -out=tfplan` + `apply tfplan` | `dam plan infra.dcf --out plan.json` + `dam apply plan.json` (checksummed; refused if the stack or live state changed) |
| `terraform plan -detailed-exitcode` | `dam plan infra.dcf --detailed-exitcode` (`0` clean, `2` changes, `1` error) |
| `terraform apply -target=... -replace=...` | `dam apply infra.dcf --target ... --replace ...` |
| `terraform init` (modules), `.terraform.lock.hcl` | `dam modules get` fetches remote module sources into `.dam/modules` and pins them in `dam.lock`, checked on every load; providers need no separate init (bundled plugins; the tf bridge runs `tofu init` itself, with a shared plugin cache) |
| `terraform state list\|show\|mv\|rm` | `dam state list\|show\|mv\|rm` |
| `terraform import` | `dam import infra.dcf <addr> <provider_id>` (`--generate` prints the resource as typed DCF) |
| `*.tf` and `terraform.tfstate` | `dam convert` and `dam state import-tfstate` (see [Converting a configuration](#converting-a-configuration)) |
| `terraform refresh` / `destroy` | `dam refresh` / `dam destroy` |
| `backend "pg"` | `state = "postgres://..."` or `--pg-url` (advisory lock; `sslmode` defaults to `prefer` and `~/.postgresql/root.crt` is the default CA, as libpq) |
| S3 + DynamoDB remote state backend | `state { driver = s3, ... }` (conditional-write lock, client-side AEAD encryption), or `--pg-url postgres://...` (advisory lock); see [State](state.md) |
| Sentinel / OPA / Checkov | `dam policy check` and `--policy guardrails.dcf` (exit 3 on a deny); see [Policy](policy.md) |
| KMS-encrypted state secrets | `DAM_KMS_KEY` (`vault://`, `aws-kms://`, `gcp-kms://`) and `dam secret rewrap` |
| Provider registry binaries (gRPC) | Bundled pure-Dyn HTTP plugins + `dam plugin init <name>`, or any registry provider through the tf bridge (`kind = tf.<type>`, see [Providers](providers.md#terraform--opentofu-providers-dam-provider-tf)) |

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

### Terraform providers dam has no plugin for

`dam-provider-tf` runs any Terraform/OpenTofu Registry provider: prefix its resource type with
`tf.` and name the provider.

```dcf
resources {
  monitor {
    kind = tf.datadog_monitor
    provider_source = "DataDog/datadog"
    provider_version = "~> 3.40"
    name = "API 5xx Rate"
    type = "metric alert"
    query = "avg(last_5m):sum:http.errors{service:api} > 5"
  }
}
```

`dam tf-schema DataDog/datadog --version "~> 3.40"` turns the provider's schema into
`~/.dam/schemas/providers/tf_datadog.schema.dcf` and adds it to `$dam/stack`, so `dcf lsp`
completes and checks those resources too.

### Converting a configuration

`dam convert` reads the `.tf` files of a directory (or the files named) and writes a stack:

```bash
dam convert ./terraform --out infra/infra.dcf    # local modules land beside it as <name>.dcf
dam convert main.tf vars.tf                       # one stack to stdout
```

| OpenTofu / Terraform | Converted to |
| --- | --- |
| `variable "x" { type, default, description, sensitive, validation }` | `inputs { x { ... } }` (`x = value` for a plain default). `number` is `int` (or `float` for a fractional default), `list`/`set`/`tuple` are `list`, `map`/`object` are `map`. A validation of `can(regex(...))` becomes `regex` (anchored as dam matches the whole value) and `contains([...], var.x)` becomes `in`. |
| `locals { ... }`, `local.x` | `locals { ... }`, `${locals.x}` |
| `resource "random_pet" "a" { ... }` | `resources { a { kind = tf.random_pet, provider_source, provider_version, ... } }`; the provider's block becomes `provider_config`. A `local_file` that sets only `filename`, `content` and `file_permission` (and whose other attributes nothing reads) becomes the native `local.file` (`path`, `content`, `mode`). |
| nested blocks | a table, or a list of tables when the block repeats |
| `count`, `for_each` (`toset([...])` is a list), `depends_on`, `lifecycle { prevent_destroy, create_before_destroy, ignore_changes }` | the same keys. Props named like dam's own keys (`triggers`, `count`, ...) go inside `props { }`. |
| `data "t" "n" { ... }`, `data.t.n.attr` | `data { n { kind = tf.t, ... } }`, `${data.n.attr}` |
| `module "m" { source = "./mod", ... }`, `module.m.out` | `modules { m { source = "./m.dcf", ... } }` (the directory is converted too), `${module.m.out}`. A `git::...?ref=` or `https://` source is kept as written (it must hold a dam stack). |
| `output "o" { value = ... }` | `outputs { o = ... }` (a description becomes a comment) |
| `precondition` / `postcondition` (in `lifecycle`, or an output's `precondition`), `check "c" { assert { ... } }` | `lifecycle { precondition { value, condition, message } }`, `outputs { o { value, precondition } }`, `checks { c { assert { ... } } }` ([Conditions](stacks.md#preconditions-postconditions-and-checks)), when the condition is `can(regex(..., X))` or `contains([...], X)` with input-only operands: X becomes the `value` (`self.attr` is `${self.attr}`), `error_message` the `message`. |
| `moved { from, to }` | `moved = [{ from, to }]` |
| `var.x`, `t.n.attr`, `t.n[0].attr`, `t.n["k"].attr`, `t.n[*].attr`, `count.index`, `each.key`, `each.value.f`, `path.module` | `${input.x}`, `${ref.n.attr}`, `${ref.n[0].attr}`, `${ref.n[k].attr}`, `${ref.n[*].attr}`, `${each.index}`, `${each.key}`, `${each.value.f}`, `.` |
| `"a-${var.x}"`, heredocs, `$${` | the same text with dam tokens; a literal `${` is `$${` |
| `cond ? a : b` (a bool reference as the condition), `file("${path.module}/x")`, `tolist(...)`/`toset(...)`/`tostring(...)` | `${cond ? a : b}`, `${file('x')}`, the argument |

Resources take their tf names. When two resources of different types share a name, the
first (in file order: files sorted by name) keeps it and the others become
`<type>_<name>` (then `<type>_<name>_2`, ...); a note says so, and
`dam state import-tfstate` follows the same rule.

What dam has no form for is never dropped silently. Each item is printed on stderr with
its file and line, and left in the stack as a comment where it was:

```text
main.tf:51: unsupported: local 'joined': the function join() (dam's expressions have file() and template() only): joined = join(",", var.names)
```

```dcf
locals {
  // dam convert: unsupported main.tf:51: local 'joined': the function join() ...
}
```

With unsupported items `dam convert` still writes the stack but exits 1; `--allow-partial`
makes that 0. The unsupported constructs are: functions other than `file()` and the
`to*()` conversions, operators (`==`, `+`, `!`, ...), `for` expressions, template
directives (`%{ if }`), a conditional whose condition is not a reference, indexes into a
list variable (`var.names[0]`), nested attribute paths (`t.n.a.b`; dam reads one
attribute), a whole resource as a value, `dynamic` blocks, provisioners and
`connection`, provider aliases and `provider =`, `count`/`for_each` on a data source or
module, a data source that reads a resource or module (dam reads data sources first),
registry module sources (vendor and convert the module), `replace_triggered_by`,
`import` and `removed` blocks, a `check` block's own data sources, `.tf.json` files, and
validations, pre/postconditions and check assertions other than the two forms above.
Notes (not failures) cover what has no counterpart: `required_version`, a `backend` or
`cloud` block (dam keeps state in
`.dam/state.db`, a `state` block or `--pg-url`, see [State](state.md)), `null`
attributes (left out), `sensitive = true` on an output (dam masks outputs that read
sensitive values itself) and a module's `version`.

### Adopting existing state

`dam state import-tfstate` adopts what a tofu state holds, so a converted stack takes over
the live objects instead of creating new ones:

```bash
tofu state pull > terraform.tfstate          # a local copy, also from a remote backend
dam convert . --out infra.dcf
dam state import-tfstate infra.dcf terraform.tfstate --dry-run   # what maps to what
dam state import-tfstate infra.dcf terraform.tfstate
dam plan infra.dcf --detailed-exitcode       # 0: dam and the objects agree
```

- Every managed instance maps to the stack's resource as `dam convert` names it:
  `random_pet.a[0]` is `a[0]`, `random_string.s["eu"]` is `s[eu]`,
  `module.net.aws_vpc.main` is `net/main`; the stack resource must be of kind
  `tf.<type>` (or the native kind, for `local_file`). Data sources are skipped (dam reads
  them on every plan); so are instances of nested modules or of modules with
  `count`/`for_each`, objects the stack has no resource for, and addresses already in
  dam's state, so running it again adopts nothing twice.
- A `tf.<type>` object keeps its tofu state: dam stores a state holding only that object
  (as `<type>.managed`, the way the bridge keeps every object) as its encrypted private
  data, and the bridge reads it in a work directory of its own, so nothing is created
  or replaced. A `local_file` that became `local.file` is read from its path.
- Adoption reads each object with the stack's props in dependency order. An object that
  differs from the stack is adopted with a note (`differs from the stack in ...: dam
  plan shows the update`, or `a change of ... replaces it`), so you can fix the stack
  before the first apply. A failed object is reported and the exit status is 1.
- Sensitivity marks that came from the configuration (a sensitive variable or data
  source written into a plain attribute) are dropped from the adopted state, since dam's
  props don't carry them and tofu would otherwise plan an update of the mark alone. The
  attribute is then kept in state like any output, as for an object dam creates itself.
  Attributes the provider marks sensitive (`random_password.result`, private keys) stay
  out of the plain state.
- OpenTofu reads a Terraform state's `registry.terraform.io/...` provider addresses as
  they are (the smoke test adopts such a state).
- Afterwards dam owns the objects: stop running `tofu apply` on that configuration, and
  keep the old state only as a backup.

## From Terragrunt & Workspaces

Terragrunt exists primarily to keep multi-environment Terraform DRY and pass outputs between stacks. In Dam:
- **DRY stacks**: share common config across `infra/dev.dcf`, `infra/staging.dcf`, and `infra/prod.dcf` with native DCF `extend` and `--vars-file`.
- **Stacks that read each other's outputs**: a [project](projects.md) runs several stacks in order, each reading the others' outputs as `${stack.<key>.<output>}`.
- **Clean state isolation**: each environment points to its own `state { path = ".dam/<env>.db" }` (or distinct stack name in `--pg-url`).
- **Typed handoff to workloads**: use `local.template_dcf` (or `dam output --dcf`) to emit plain `.dcf` files that [Desk](https://17robots.github.io/desk/) imports via `use`.

## From Pulumi / AWS CDK

If you use Pulumi or CDK because you needed custom logic or APIs Terraform didn't support:
- Keep your declarative stack clean and schema-validated in DCF (zero Node/Python dependency trees or synthesis steps).
- Whenever you need custom provisioning logic against an internal API or SaaS service, scaffold a tiny compiled pure-Dyn HTTP provider with `dam plugin init <name>` (5 JSON routes: `/health`, `/read`, `/create`, `/update`, `/delete`).
- If you drove Pulumi from a program (its Automation API), drive dam the same way: every command prints one versioned JSON result (`--output json`) and streams JSON events (`--events jsonl`), and thin Go, TypeScript and Python clients in `sdk/` wrap them in typed calls (plan, apply, destroy, refresh, outputs, drift, policy, cost, test). See [Automation API](automation.md).
