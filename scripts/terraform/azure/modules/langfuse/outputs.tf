output "postgres_host" { value = azurerm_postgresql_flexible_server.this.fqdn }
output "postgres_database" { value = azurerm_postgresql_flexible_server_database.langfuse.name }
output "postgres_admin_login" { value = azurerm_postgresql_flexible_server.this.administrator_login }

output "postgres_admin_password" {
  value     = random_password.postgres_admin.result
  sensitive = true
}

output "storage_account_name" { value = azurerm_storage_account.this.name }

output "storage_account_key" {
  value     = azurerm_storage_account.this.primary_access_key
  sensitive = true
}

output "events_container" { value = azurerm_storage_container.langfuse.name }
output "backup_container" { value = azurerm_storage_container.backups.name }
