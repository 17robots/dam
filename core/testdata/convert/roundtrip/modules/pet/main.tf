variable "length" {
  type = number
}

resource "random_pet" "this" {
  length = var.length
}

output "name" {
  value = random_pet.this.id
}
