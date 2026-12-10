output "pets" {
  description = "The first pet"
  value       = random_pet.pet[0].id

  precondition {
    condition     = can(regex("^rt-[a-z]+-", random_pet.pet[0].id))
    error_message = "the first pet is named for its environment"
  }
}

check "second_pet" {
  assert {
    condition     = can(regex("^rt-dev-", random_pet.pet[1].id))
    error_message = "the second pet is a dev pet"
  }
}

output "password" {
  value     = random_password.db.result
  sensitive = true
}

output "seed" {
  value = data.local_file.seed.content
}

output "secret" {
  value     = data.local_sensitive_file.secret.content
  sensitive = true
}

output "cert_pem" {
  value = tls_self_signed_cert.cert.cert_pem
}

output "module_pet" {
  value = module.pet.name
}

output "note_path" {
  value = local_file.note.filename
}
