// What dam convert keeps, renames and reports. Every construct here is either
// converted or named in a note; none is dropped.
terraform {
  backend "s3" {
    bucket = "state"
  }
}

provider "random" {
}

provider "aws" {
  region = var.region
}

provider "aws" {
  alias  = "west"
  region = "us-west-2"
}

variable "region" {
  default = "us-east-1"
}

variable "names" {
  type    = list(string)
  default = ["a", "b"]
}

variable "size" {
  type    = number
  default = 1.5
}

variable "required" {}

variable "pick" {
  type = string
  validation {
    condition     = contains(["x", "y"], var.pick)
    error_message = "pick x or y"
  }
  validation {
    condition     = length(var.pick) > 0
    error_message = "not empty"
  }
}

locals {
  upper_names = [for n in var.names : upper(n)]
  joined      = join(",", var.names)
  greeting    = <<-EOT
    Hello, ${var.region}!
      Indented $${literal}
    EOT
  directive   = "%{if var.region == "x"}yes%{endif}"
  plain       = "100%"
  escaped     = "tab\there \"quoted\" é"
  # A comment, then /* a block comment */
  /* multi
     line */
  sum = 1 + 2 * 3
}

/* A resource and a data source of the same name, and two resources named "x". */
resource "random_pet" "x" {
  count  = length(var.names)
  prefix = var.names[count.index]
  length = 2
}

resource "random_string" "x" {
  length  = 4
  special = null
  lifecycle {
    create_before_destroy = true
    prevent_destroy       = false
    replace_triggered_by  = [random_pet.x]
    precondition {
      condition     = var.size > 1
      error_message = "size must be over 1"
    }
    postcondition {
      condition     = contains([random_pet.x[0].id], self.result)
      error_message = "operands are inputs only"
    }
  }
}

resource "random_string" "x_2" {
  length = 8
}

resource "aws_s3_bucket" "logs" {
  provider = aws.west
  bucket   = "logs-${random_string.x.result}"
  tags = {
    "Name" = "logs"
    team   = local.joined
  }

  dynamic "rule" {
    for_each = var.names
    content {
      id = rule.value
    }
  }

  provisioner "local-exec" {
    command = "echo hi"
  }

  rule {
    id = "one"
  }
  rule {
    id = "two"
  }
}

resource "local_file" "secret" {
  filename          = "secret.txt"
  sensitive_content = "s3cret"
}

resource "local_file" "copy" {
  filename = "copy.txt"
  content  = local_file.secret.content
}

data "aws_ami" "base" {
  count       = 2
  most_recent = true
}

resource "aws_instance" "web" {
  for_each      = { a = "t3.micro", b = "t3.small" }
  ami           = data.aws_ami.base[0].id
  instance_type = each.value
  user_data     = file("${path.module}/init.sh")
  monitoring    = var.region == "us-east-1" ? true : false
  ebs_optimized = var.size > 1 ? true : false
  subnet_id     = module.net.subnet_ids[0]
  depends_on    = [module.net]
}

module "net" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.0.0"
}

module "remote" {
  source = "git::https://example.com/mods.git//net?ref=v1.2.0"
  cidr   = "10.0.0.0/16"
}

import {
  to = random_pet.imported
  id = "abc"
}

moved {
  from = random_pet.old
  to   = random_pet.x
}

check "health" {
  assert {
    condition     = true
    error_message = "never"
  }
}

output "names" {
  value = random_pet.x[*].id
}

output "first" {
  value = random_pet.x[0].id
}

output "everything" {
  value = random_pet.x
}
