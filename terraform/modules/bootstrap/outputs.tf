output "user_data" {
  description = "Rendered cloud-config document, ready to pass to an instance's user_data."
  value       = local.user_data

  # It embeds SSH public keys and any extra_write_files content, which may
  # include configuration a caller considers sensitive.
  sensitive = true
}

output "user_data_base64" {
  description = "Base64-encoded cloud-config, for providers that require it."
  value       = base64encode(local.user_data)
  sensitive   = true
}

output "user_data_size_bytes" {
  description = <<-EOT
    Size of the rendered document. EC2 caps user-data at 16 KiB; if this
    approaches that limit, move the work into a machine image or pull a
    larger payload down from S3 at boot instead.
  EOT
  value       = length(local.user_data)
}

output "packages" {
  description = "Package list resolved for the selected OS family."
  value       = local.packages
}
