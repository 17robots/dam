variable "env" {
  type        = string
  default     = "dev"
  description = "Environment name"
  validation {
    condition     = can(regex("^[a-z]+$", var.env))
    error_message = "env must be lowercase letters"
  }
}

variable "pet_length" {
  type    = number
  default = 2
}

variable "token" {
  type      = string
  default   = "t0ken-value"
  sensitive = true
}
