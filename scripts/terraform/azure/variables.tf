#------- Global --------

variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "resource_group_location" { type = string }
 


# ----- OpenAI --------
variable "cognitive_model_embedding_deployment_capacity" {
  type    = number
  default = null
}
variable "cognitive_model_deployment_capacity" {
  type    = number
  default = null
}
variable "cognitive_model_account_name" {
  type    = string
  default = null
}
variable "cognitive_model_deployment_sku_name" {
  type    = string
  default = null
}
variable "cognitive_model_account_sku_name" {
  type    = string
  default = null
}
variable "cognitive_model_deployment_name" {
  type    = string
  default = null
}
variable "cognitive_model_name" {
  type    = string
  default = null
}
variable "cognitive_model_version" {
  type    = string
  default = null
}
variable "cognitive_model_account_kind" {
  type    = string
  default = null
}

variable "cognitive_model_embedding_deployment_name" {
  type    = string
  default = null
}
variable "cognitive_model_embedding_name" {
  type    = string
  default = null
}
variable "cognitive_model_embedding_deployment_sku_name" {
  type    = string
  default = null
}
variable "cognitive_model_embedding_version" {
  type    = string
  default = null
}


# ----- Global tagging ------
variable "environment" { type = string }
variable "owner" {
  type    = string
  default = null
}

variable "image_tag_override" {
  type        = string
  description = "Override image tag (e.g., 0.1.2-dev)."
  default     = null
}

# ----- Container Registry --------
variable "container_registry_name" {type = string}
variable "container_registry_sku" {
  type    = string
  default = null
}
variable "container_registry_tags" { 
  type = map(string) 
  default = {}
}

variable "container_registry_resource_group_name" {
  type    = string
  default = null
}

variable "container_repository_name" { type = string }


# ----- Storage Account --------
variable "storage_account_name" {
  type    = string
  default = null
}
variable "storage_account_kind" {
  type    = string
  default = null
}
variable "storage_account_tier" {
  type    = string
  default = null
}
variable "storage_account_replication_type" {
  type    = string
  default = null
}

variable "storage_account_resource_group_name" {
  type    = string
  default = null
}

variable "storage_account_containers" { 
  type = list(string) 
  default = [] 
}

variable "customer_registry_manifest_container" {
  type    = string
  default = "customer-registry"
}

variable "customer_registry_container_prefix" {
  type    = string
  default = "customer-registry-"
}

variable "storage_account_tags" {
  description = "Tags to apply."
  type        = map(string)
  default     = {}
}

# ----- Search Service --------
variable "search_service_name" {
  type    = string
  default = null
}
variable "search_service_sku" {
  type    = string
  default = null
}
variable "search_service_replica_count" {
  type    = number
  default = null
}
variable "search_service_partition_count" {
  type    = number
  default = null
}

variable "grant_blob_reader_to_storage_account_id" {
  type    = string
  default = null
}

variable "search_index_name" {
  description = "Optional: name of an existing index to reference or propagate to modules."
  type        = string
  default     = null
}

# ----- Key Vault --------
variable "key_vault_name" {
  type    = string
  default = null
}
variable "key_vault_tenant_id" {
  description = "Optional override for tenant ID; defaults to current azurerm client tenant."
  type        = string
  default     = null
}
variable "key_vault_sku_name" {
  type    = string
  default = null
}

variable "key_vault_tags" {
  description = "Tags to apply."
  type        = map(string)
  default     = {}
}
# ----- AKS (Kubernetes Cluster) -----

variable "aks_cluster_name" {
  type    = string
  default = null
}
variable "aks_dns_prefix" {
  type    = string
  default = null
}
variable "aks_admin_username" {
  type    = string
  default = "azureuser"
}
variable "aks_admin_ssh_public_keys" {
  type    = list(string)
  default = []
}
variable "aks_node_pool_name" {
  type    = string
  default = "systempool"
}
variable "aks_node_count" {
  type    = number
  default = 1
}
variable "aks_node_vm_size" {
  type    = string
  default = null
}
variable "aks_node_os_disk_size_gb" {
  type    = number
  default = 128
}
variable "aks_node_os_sku" {
  type    = string
  default = "Ubuntu"
}

# System pool upgrade surge, e.g. "10%" (what Azure set on the existing pools).
# null only in global (no cluster); dev and prod must set it.
variable "aks_node_upgrade_max_surge" {
  type    = string
  default = null

  validation {
    condition     = var.environment == "global" || var.aks_node_upgrade_max_surge != null
    error_message = "Set aks_node_upgrade_max_surge (e.g. \"10%\") in dev.tfvars / prod.tfvars."
  }
}

variable "aks_node_resource_group_name" {
  description = "Custom name for the AKS managed resource group (node resource group)."
  type        = string
  default     = null
}

# AKS Network (bring-your-own subnet)
variable "aks_vnet_name" {
  type    = string
  default = null
}
variable "aks_vnet_address_space" {
  type    = list(string)
  default = []
}
variable "aks_subnet_name" {
  type    = string
  default = null
}
variable "aks_subnet_address_prefix" {
  type    = string
  default = null
}
variable "aks_network_security_group_name" {
  type    = string
  default = null
}

variable "aks_api_destination_port" {
  description = "Destination port for the dsl-bot-api service (default: '*' for all ports, or specify e.g., '80' or '30000-32767')"
  type        = string
  default     = "*"
}

variable "aks_additional_node_pools" {
  type = map(object({
    vm_size             = string
    node_count          = number
    os_disk_size_gb     = number
    os_sku              = string
    mode                = string
    auto_scaling_enabled = bool             # required: set false explicitly for a fixed-size pool
    min_count            = optional(number) # required when auto_scaling_enabled = true
    max_count            = optional(number) # required when auto_scaling_enabled = true
    upgrade_max_surge    = string           # e.g. "10%": extra nodes AKS adds while upgrading this pool
    node_labels          = optional(map(string))
    node_taints          = optional(list(string))
  }))
  default = {}

  validation {
    condition = alltrue([
      for pool in values(var.aks_additional_node_pools) :
      pool.auto_scaling_enabled ? (pool.min_count != null && pool.max_count != null) : true
    ])
    error_message = "Every node pool with auto_scaling_enabled = true must set min_count and max_count."
  }
}

# ----- Langfuse (self-hosted, prod only) -----
# null (the default) = Langfuse is not deployed in this workspace (dev, global).
# When set (prod), every field is required and must not be null: no fallback values.
variable "langfuse" {
  description = "Azure resources for self-hosted Langfuse (DSLBOT-62). See prod.tfvars.example."
  type = object({
    postgres_server_name           = string # globally unique
    postgres_sku_name              = string # e.g. B_Standard_B1ms
    postgres_storage_mb            = number # e.g. 32768
    postgres_version               = string # e.g. "16"; must match the pg_dump image in scripts/langfuse/
    postgres_subnet_name           = string
    postgres_subnet_address_prefix = string # inside aks_vnet_address_space, not overlapping the AKS subnet
    postgres_nsg_name              = string
    postgres_auto_grow_enabled     = bool   # true: Azure grows the disk instead of Postgres going read-only when full
    storage_account_name           = string # globally unique, 3-24 lowercase letters/digits
    storage_public_network_access_enabled = bool # true: Langfuse and backups reach Blob over the public endpoint (account key)
    backup_retention_days          = number # backup blobs older than this are deleted
  })
  default = null

  validation {
    condition     = var.langfuse == null ? true : alltrue([for v in values(var.langfuse) : v != null])
    error_message = "All fields of var.langfuse must be set (no null values)."
  }
}

# ----- API Management (APIM) -----
variable "apim_name" {
  type        = string
  description = "Name of the API Management instance"
  default     = null
}

variable "apim_sku_name" {
  type        = string
  description = "SKU name for APIM (Consumption_0 for pay-as-you-go with 1M free requests/month)"
  default     = null
}

variable "apim_publisher_name" {
  type        = string
  description = "Publisher organization name for APIM"
  default     = null
}

variable "apim_publisher_email" {
  type        = string
  description = "Publisher email address for APIM"
  default     = null
}

variable "apim_backend_url" {
  type        = string
  description = "Backend AKS service URL (e.g., http://dsl-bot-api.default.svc.cluster.local:80)"
  default     = null
}

variable "apim_api_name" {
  type        = string
  description = "Name of the API"
  default     = null
}

variable "apim_api_display_name" {
  type        = string
  description = "Display name of the API"
  default     = null
}

variable "apim_api_path" {
  type        = string
  description = "Path segment for the API"
  default     = null
}

variable "apim_api_revision" {
  type        = string
  description = "Revision number of the API"
  default     = null
}

variable "apim_api_protocols" {
  type        = list(string)
  description = "Protocols supported by the API"
  default     = null
}

variable "apim_subscription_required" {
  type        = bool
  description = "Whether API requires subscription key"
  default     = null
}

variable "apim_frontend_url" {
  type        = string
  description = "Allowed frontend origin for CORS (e.g. https://myfrontendurl.ch). Must be an explicit origin — not a wildcard — because cookies require credentials mode."
  default     = null

  validation {
    condition     = var.environment == "global" || var.apim_frontend_url != null
    error_message = "apim_frontend_url must be set for non-global environments."
  }
}

# Rate limiting for /initialize-agent
variable "apim_initialize_rate_limit_calls" {
  type        = number
  description = "Number of session initialization calls allowed per minute"
  default     = 100
}

variable "apim_initialize_quota_calls" {
  type        = number
  description = "Total session initialization calls allowed per day"
  default     = 10000
}

# Rate limiting for /invoke-agent (OpenAI calls - STRICT)
variable "apim_invoke_rate_limit_calls" {
  type        = number
  description = "Number of AI query calls allowed per minute (STRICT - controls OpenAI costs)"
  default     = 100
}

variable "apim_invoke_quota_calls" {
  type        = number
  description = "Total AI query calls allowed per day (STRICT - controls OpenAI costs)"
  default     = 10000
}

# Rate limiting for /send-feedback
variable "apim_feedback_rate_limit_calls" {
  type        = number
  description = "Number of feedback submissions allowed per minute"
  default     = 100
}

variable "apim_feedback_quota_calls" {
  type        = number
  description = "Total feedback submissions allowed per day"
  default     = 10000
}