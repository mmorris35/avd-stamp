# Inputs of the authentication strength module. The combinations themselves are data (data/auth-strength.json), never inputs.

variable "allow_device_based_push" {
  description = "Add deviceBasedPush (passwordless phone sign-in) to the allowed combinations. Off by default; the owner's call (design v1k section 11)."
  type        = bool
  default     = false
}

variable "strength_file" {
  description = "Twin fixtures only: an alternative strength file under tests/fixtures/ca-twins/. Any other path is refused, so the operator's values can never point the module at a different allow list."
  type        = string
  default     = null

  validation {
    condition     = var.strength_file == null || can(regex("(^|/)tests/fixtures/ca-twins/[^/]+\\.json$", var.strength_file))
    error_message = "strength_file may only name a .json file under tests/fixtures/ca-twins/."
  }
}
