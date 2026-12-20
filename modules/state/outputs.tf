output "backend_settings" {
  description = "Partial backend settings the wrapper passes at init (storage account name is added at run time)."
  value       = terraform_data.backend_settings.output
}
