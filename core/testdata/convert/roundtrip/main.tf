terraform {
  required_version = ">= 1.6"
  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    null = {
      source = "hashicorp/null"
    }
    tls = {
      source = "hashicorp/tls"
    }
    local = {
      source = "hashicorp/local"
    }
    time = {
      source = "hashicorp/time"
    }
  }
}

locals {
  prefix = "rt-${var.env}"
}

# Two pets, one per index.
resource "random_pet" "pet" {
  count  = 2
  length = var.pet_length
  prefix = local.prefix

  lifecycle {
    precondition {
      condition     = contains(["dev", "prod"], var.env)
      error_message = "env must be dev or prod"
    }
    postcondition {
      condition     = can(regex("^rt-", self.id))
      error_message = "a pet's name starts with rt-"
    }
  }
}

resource "random_string" "suffix" {
  for_each = toset(["a", "b"])
  length   = 6
  special  = false
  upper    = false
  keepers = {
    key = each.key
  }
}

resource "random_password" "db" {
  length  = 20
  special = false
}

resource "null_resource" "trigger" {
  triggers = {
    pet    = random_pet.pet[0].id
    suffix = random_string.suffix["a"].result
  }
  depends_on = [random_password.db]
}

resource "tls_private_key" "key" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "cert" {
  private_key_pem       = tls_private_key.key.private_key_pem
  validity_period_hours = 24
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
  dns_names             = ["example.test"]

  subject {
    common_name  = "example.test"
    organization = "dam round trip"
  }

  lifecycle {
    ignore_changes = [validity_period_hours]
  }
}

data "local_file" "seed" {
  filename = "${path.module}/seed.txt"
}

data "local_sensitive_file" "secret" {
  filename = "${path.module}/secret.txt"
}

resource "local_file" "note" {
  filename        = "${path.module}/note.txt"
  content         = "pet=${random_pet.pet[1].id} literal=$${HOME}\n"
  file_permission = "0644"
}

resource "time_static" "created" {
  triggers = {
    env = var.env
    # A sensitive variable: tofu marks this trigger sensitive in its state.
    token = var.token
  }
}

resource "random_id" "seeded" {
  byte_length = 4
  keepers = {
    seed = data.local_file.seed.content
  }
}

module "pet" {
  source = "./modules/pet"
  length = 3
}
