variable "client_id" {
  description = "Application (client) id of the stamp app registration created by bootstrap."
  type        = string
}

variable "stamp_admin_group_id" {
  description = "Object id of the group whose members operate the stamp."
  type        = string
}

variable "profile" {
  description = "Profile name, already validated by the wrapper against data/profiles.json (which also holds each profile's allowed signers)."
  type        = string
}

variable "allowed_ip_ranges" {
  description = "Public IP ranges (CIDR) the stamp identity may sign in from; empty means no location fence yet."
  type        = list(string)
  default     = []
}
