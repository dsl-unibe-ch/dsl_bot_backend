# Azure resources for self-hosted Langfuse (DSLBOT-62).
# Langfuse itself (web, worker, ClickHouse, Valkey) runs on AKS; see scripts/langfuse/.

# ---- Postgres: private, inside the AKS VNet (no public endpoint) ----

# NSG on the delegated subnet (UniBE policy: every subnet needs an NSG).
# The default rules allow traffic from inside the VNet, so the AKS subnet can reach 5432.
resource "azurerm_network_security_group" "postgres" {
  name                = var.postgres_nsg_name
  location            = var.resource_group_location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# Created with azapi, like the AKS subnet, so the NSG is attached at creation time (UniBE policy).
resource "azapi_resource" "postgres_subnet" {
  type      = "Microsoft.Network/virtualNetworks/subnets@2023-11-01"
  name      = var.postgres_subnet_name
  parent_id = var.vnet_id
  body = {
    properties = {
      addressPrefix = var.postgres_subnet_address_prefix
      networkSecurityGroup = {
        id = azurerm_network_security_group.postgres.id
      }
      delegations = [
        {
          name = "postgres-flexible-server"
          properties = {
            serviceName = "Microsoft.DBforPostgreSQL/flexibleServers"
          }
        }
      ]
    }
  }
}

resource "azurerm_private_dns_zone" "postgres" {
  name                = "${var.postgres_server_name}.private.postgres.database.azure.com"
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  name                = "${var.postgres_server_name}-vnet-link"
  private_dns_zone_id = azurerm_private_dns_zone.postgres.id
  virtual_network_id  = var.vnet_id
  tags                = var.tags
}

resource "random_password" "postgres_admin" {
  length           = 32
  special          = true
  override_special = "-_" # keep the password URL-safe for DATABASE_URL
}

resource "azurerm_postgresql_flexible_server" "this" {
  name                          = var.postgres_server_name
  location                      = var.resource_group_location
  resource_group_name           = var.resource_group_name
  version                       = var.postgres_version
  sku_name                      = var.postgres_sku_name
  storage_mb                    = var.postgres_storage_mb
  auto_grow_enabled             = var.postgres_auto_grow_enabled
  backup_retention_days         = 7
  geo_redundant_backup_enabled  = false
  public_network_access_enabled = false
  delegated_subnet_id           = azapi_resource.postgres_subnet.id
  private_dns_zone_id           = azurerm_private_dns_zone.postgres.id
  administrator_login           = "langfuseadmin" # fixed: scripts/langfuse/values-prod.yaml uses this username
  administrator_password        = random_password.postgres_admin.result
  tags                          = var.tags

  depends_on = [azurerm_private_dns_zone_virtual_network_link.postgres]

  lifecycle {
    # Azure picks the availability zone; don't fight it on every plan.
    ignore_changes = [zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "langfuse" {
  name      = "langfuse"
  server_id = azurerm_postgresql_flexible_server.this.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# ---- Blob storage: Langfuse events/media and nightly backups ----

resource "azurerm_storage_account" "this" {
  name                             = var.storage_account_name
  resource_group_name              = var.resource_group_name
  location                         = var.resource_group_location
  account_kind                     = "StorageV2"
  account_tier                     = "Standard"
  account_replication_type         = "LRS"
  min_tls_version                  = "TLS1_2"
  allow_nested_items_to_be_public  = false
  cross_tenant_replication_enabled = false
  shared_access_key_enabled        = true # Langfuse and ClickHouse BACKUP authenticate with the account key
  public_network_access_enabled    = var.storage_public_network_access_enabled
  tags                             = var.tags

  blob_properties {
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }
}

resource "azurerm_storage_container" "langfuse" {
  name                  = "langfuse"
  storage_account_id    = azurerm_storage_account.this.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "backups" {
  name                  = "langfuse-backups"
  storage_account_id    = azurerm_storage_account.this.id
  container_access_type = "private"
}

# Old backups are deleted automatically; Langfuse data itself is kept (no retention for now).
resource "azurerm_storage_management_policy" "backups" {
  storage_account_id = azurerm_storage_account.this.id

  rule {
    name    = "delete-old-langfuse-backups"
    enabled = true
    filters {
      blob_types   = ["blockBlob"]
      prefix_match = ["${azurerm_storage_container.backups.name}/"]
    }
    actions {
      base_blob {
        delete_after_days_since_creation_greater_than = var.backup_retention_days
      }
    }
  }
}
