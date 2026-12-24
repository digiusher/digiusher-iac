# DigiUsher billing export for a Microsoft CSP partner (Microsoft Partner Agreement)
#
# Run this in the PARTNER's tenant. It makes:
#   - an Entra app and service principal for DigiUsher
#   - one storage account in a partner-tenant subscription
#   - FOCUS cost exports for the partner's customers (one export per customer,
#     or a single export at the billing account)
#   - billing and storage roles for the service principal
#
# It does not grant access to customer tenants, resource inventory, metrics,
# reservations or savings plans. Only billing exports.
#
# Who runs it: a partner user who is (a) a Global Administrator or a Partner
# Center Admin agent / Billing admin, so that they can manage the MPA billing
# account, and (b) Owner of the storage subscription.
#
# What the DigiUsher service principal gets:
#   - Storage Blob Data Reader on the storage account (reads the exports)
#   - optional MPA billing role at the billing account
#     (service_principal_billing_role):
#       "Billing account reader"      - list customers/subscriptions, read costs
#       "Billing account contributor" - also trigger export runs (backfill)
#
# Microsoft documents FOCUS exports on MPA only at customer, subscription and
# resource group scope, so the default is one export per customer. Microsoft
# also documents MPA billing scopes only for Partner Center users. That a
# service principal can hold an MPA billing role is not confirmed: test it.

terraform {
  required_providers {
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
    azapi = {
      source  = "azure/azapi"
      version = "~> 2.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azuread" {
  tenant_id = var.tenant_id
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
  tenant_id       = var.tenant_id
}

provider "azapi" {
  tenant_id = var.tenant_id
}

# ============================================================================
# VARIABLES
# ============================================================================

variable "tenant_id" {
  type        = string
  description = "The partner's Entra tenant ID (the tenant that holds the Microsoft Partner Agreement billing account)."
}

variable "subscription_id" {
  type        = string
  description = "Partner-tenant subscription for the storage account. It must not be a customer subscription or a shared-services subscription. Microsoft recommends a dedicated pay-as-you-go subscription."
}

variable "billing_account_id" {
  type        = string
  description = "MPA billing account name, for example 'aaaa0a0a-bb1b-cc2c-dd3d-eeeeee4e4e4e:xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx_xxxx-xx-xx'. Find it with: az billing account list --query \"[?agreementType=='MicrosoftPartnerAgreement']\""

  validation {
    condition     = can(regex(":", var.billing_account_id))
    error_message = "billing_account_id must be the full MPA billing account name, which contains a colon."
  }
}

variable "export_scope" {
  type        = string
  description = "customer: one FOCUS export per customer (the scope Microsoft documents for FOCUS on MPA). billing_account: a single FOCUS export at the billing account (not documented for FOCUS on MPA; use only after you confirm that Azure accepts it)."
  default     = "customer"

  validation {
    condition     = contains(["customer", "billing_account"], var.export_scope)
    error_message = "export_scope must be 'customer' or 'billing_account'."
  }
}

variable "customer_ids" {
  type        = list(string)
  description = "Customer IDs (the 'name' GUIDs from the billing customers list) to export. Leave empty to export every active customer on the billing account."
  default     = []
}

variable "exclude_customer_ids" {
  type        = list(string)
  description = "Customer IDs to skip."
  default     = []
}

variable "require_azure_plan" {
  type        = bool
  description = "If true, export only customers that have an Azure plan. Customers without an Azure plan have no Azure consumption cost."
  default     = true
}

variable "service_principal_billing_role" {
  type        = string
  description = "MPA billing role for the DigiUsher service principal at the billing account. 'Billing account reader' lets it list customers and subscriptions and read costs. 'Billing account contributor' also lets it trigger export runs (historical backfill). Empty string: no billing role (the service principal only reads the storage account)."
  default     = "Billing account reader"

  validation {
    condition     = contains(["", "Billing account reader", "Billing account contributor"], var.service_principal_billing_role)
    error_message = "service_principal_billing_role must be '', 'Billing account reader' or 'Billing account contributor'."
  }
}

variable "location" {
  type        = string
  description = "Azure region for the resource group and storage account."
  default     = "eastus"
}

variable "storage_account_name" {
  type        = string
  description = "Name of the storage account for cost exports (globally unique). Leave empty for an auto-generated name."
  default     = ""
}

variable "storage_container_name" {
  type        = string
  description = "Container name for cost exports."
  default     = "digiusher-focus-exports"
}

variable "export_recurrence" {
  type        = string
  description = "Export schedule: Daily, Weekly, Monthly, or Annually."
  default     = "Daily"
}

variable "export_file_format" {
  type        = string
  description = "Export file format: Csv or Parquet."
  default     = "Parquet"
}

variable "export_root_path" {
  type        = string
  description = "Root folder in the container. Customer-scope exports write to <root>/<customer-id>/."
  default     = "focus"
}

# ============================================================================
# DATA SOURCES
# ============================================================================

data "azuread_client_config" "current" {}

locals {
  billing_account_scope = "/providers/Microsoft.Billing/billingAccounts/${var.billing_account_id}"
}

# All customers on the MPA billing account. azapi follows nextLink, so this
# returns every page.
data "azapi_resource_list" "customers" {
  type      = "Microsoft.Billing/billingAccounts/customers@2024-04-01"
  parent_id = local.billing_account_scope

  query_parameters = {
    "$expand" = ["enabledAzurePlans"]
  }

  response_export_values = {
    customers = "value[].{name: name, displayName: properties.displayName, status: properties.status, billingProfileId: properties.billingProfileId, azurePlanCount: length(properties.enabledAzurePlans || `[]`)}"
  }
}

# Billing role definitions on the billing account. The role is looked up by
# name because the role IDs differ between agreement types.
data "azapi_resource_list" "billing_role_definitions" {
  count     = var.service_principal_billing_role != "" ? 1 : 0
  type      = "Microsoft.Billing/billingAccounts/billingRoleDefinitions@2024-04-01"
  parent_id = local.billing_account_scope

  response_export_values = {
    roles = "value[].{id: id, roleName: properties.roleName}"
  }
}

# ============================================================================
# LOCALS
# ============================================================================

locals {
  discovered_customers = try(tolist(data.azapi_resource_list.customers.output.customers), [])

  selected_customers = {
    for c in local.discovered_customers : c.name => c
    if !contains(["Deleted", "Disabled"], coalesce(c.status, "Active"))
    && (length(var.customer_ids) == 0 || contains(var.customer_ids, c.name))
    && !contains(var.exclude_customer_ids, c.name)
    && (!var.require_azure_plan || c.azurePlanCount > 0)
  }

  storage_account_name = var.storage_account_name != "" ? var.storage_account_name : "digiusher${substr(md5(var.tenant_id), 0, 10)}"

  export_name = "digiusher-focus-export"

  export_targets = var.export_scope == "customer" ? {
    for id, c in local.selected_customers : id => {
      scope       = "${local.billing_account_scope}/customers/${id}"
      root_folder = "${var.export_root_path}/${id}"
    }
    } : {
    billing_account = {
      scope       = local.billing_account_scope
      root_folder = var.export_root_path
    }
  }

  # distinct: the API can list the same role more than once
  billing_role_definition_ids = var.service_principal_billing_role == "" ? [] : distinct([
    for r in try(tolist(data.azapi_resource_list.billing_role_definitions[0].output.roles), []) : r.id
    if r.roleName == var.service_principal_billing_role
  ])
}

# ============================================================================
# CHECKS
# ============================================================================

check "customers_selected" {
  assert {
    condition     = var.export_scope != "customer" || length(local.selected_customers) > 0
    error_message = "No customers were selected for export. Check customer_ids, exclude_customer_ids and require_azure_plan, and that the user running Terraform can read the billing account's customers."
  }
}

check "customer_ids_exist" {
  assert {
    condition = alltrue([
      for id in var.customer_ids : contains([for c in local.discovered_customers : c.name], id)
    ])
    error_message = "One or more customer_ids are not customers of this billing account."
  }
}

# ============================================================================
# AZURE AD APPLICATION AND SERVICE PRINCIPAL
# ============================================================================

resource "azuread_application" "digiusher_app" {
  display_name = "DigiUsherApp"
  owners       = [data.azuread_client_config.current.object_id]
}

resource "azuread_service_principal" "digiusher_app_sp" {
  client_id                    = azuread_application.digiusher_app.client_id
  app_role_assignment_required = false
  owners                       = [data.azuread_client_config.current.object_id]
}

resource "azuread_application_password" "app_password" {
  display_name   = "DigiUsherApp Secret"
  application_id = azuread_application.digiusher_app.id
}

# ============================================================================
# BILLING ROLE FOR THE SERVICE PRINCIPAL (MPA billing account)
# ============================================================================

# MPA uses billing roles, not Azure RBAC. A role at the billing account applies
# to its billing profiles and customers.
resource "azapi_resource_action" "sp_billing_role" {
  count       = var.service_principal_billing_role != "" ? 1 : 0
  type        = "Microsoft.Billing/billingAccounts@2024-04-01"
  resource_id = local.billing_account_scope
  action      = "createBillingRoleAssignment"
  method      = "POST"

  body = {
    principalId       = azuread_service_principal.digiusher_app_sp.object_id
    principalTenantId = var.tenant_id
    roleDefinitionId  = try(local.billing_role_definition_ids[0], null)
  }

  lifecycle {
    precondition {
      condition     = length(local.billing_role_definition_ids) == 1
      error_message = "Billing role '${var.service_principal_billing_role}' was not found on the billing account. List the roles with: az rest --method get --url \"https://management.azure.com${local.billing_account_scope}/billingRoleDefinitions?api-version=2024-04-01\""
    }
  }
}

# ============================================================================
# STORAGE
# ============================================================================

# Register the CostManagementExports provider on the storage subscription.
# The register action is idempotent.
resource "azapi_resource_action" "register_cost_management_exports" {
  type        = "Microsoft.Resources/providers@2021-04-01"
  resource_id = "/subscriptions/${var.subscription_id}/providers/Microsoft.CostManagementExports"
  action      = "register"
  method      = "POST"
}

resource "azurerm_resource_group" "export_rg" {
  name     = "digiusher-billing-exports"
  location = var.location
}

resource "azurerm_storage_account" "export_storage" {
  name                            = local.storage_account_name
  resource_group_name             = azurerm_resource_group.export_rg.name
  location                        = azurerm_resource_group.export_rg.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false

  tags = {
    purpose = "DigiUsher Cost Exports"
  }
}

resource "azurerm_storage_container" "export_container" {
  name                  = var.storage_container_name
  storage_account_id    = azurerm_storage_account.export_storage.id
  container_access_type = "private"
}

# DigiUsher reads the export files with this role. Cost Management writes them
# with each export's own managed identity.
resource "azurerm_role_assignment" "storage_blob_reader" {
  scope                = azurerm_storage_account.export_storage.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azuread_service_principal.digiusher_app_sp.object_id
}

# ============================================================================
# FOCUS EXPORTS
# ============================================================================

resource "azapi_resource" "focus_export" {
  for_each  = local.export_targets
  name      = local.export_name
  type      = "Microsoft.CostManagement/exports@2025-03-01"
  parent_id = each.value.scope

  body = {
    identity = {
      type = "SystemAssigned"
    }
    location = "centralus"
    properties = {
      schedule = {
        status     = "Active"
        recurrence = var.export_recurrence
        recurrencePeriod = {
          from = formatdate("YYYY-MM-DD'T'00:00:00'Z'", timestamp())
          to   = "2099-12-31T00:00:00Z"
        }
      }
      format = var.export_file_format
      deliveryInfo = {
        destination = {
          type           = "AzureBlob"
          resourceId     = azurerm_storage_account.export_storage.id
          container      = var.storage_container_name
          rootFolderPath = each.value.root_folder
        }
      }
      definition = {
        type      = "FocusCost"
        timeframe = "MonthToDate"
        dataSet = {
          granularity = "Daily"
          configuration = {
            dataVersion = "1.2-preview"
          }
        }
      }
      partitionData         = true
      dataOverwriteBehavior = "OverwritePreviousReport"
      compressionMode       = var.export_file_format == "Csv" ? "gzip" : "snappy" # Azure returns lowercase
      exportDescription     = "DigiUsher FOCUS cost export"
    }
  }

  depends_on = [
    azapi_resource_action.register_cost_management_exports,
    azurerm_storage_container.export_container,
    azurerm_role_assignment.storage_blob_reader
  ]

  lifecycle {
    ignore_changes = [
      body.properties.schedule.recurrencePeriod
    ]
  }
}

# ============================================================================
# OUTPUTS
# ============================================================================

output "export_name" {
  description = "Name of the FOCUS export (the same name at every scope)"
  value       = local.export_name
}

output "export_scopes" {
  description = "Scopes that have a FOCUS export"
  value       = [for t in values(local.export_targets) : t.scope]
}

output "billing_scope" {
  description = "MPA billing account scope"
  value       = local.billing_account_scope
}

output "billing_scope_type" {
  description = "Scope type of the exports"
  value       = var.export_scope == "customer" ? "MPA-Customer" : "MPA-BillingAccount"
}

output "customers" {
  description = "Exported customers: customer ID => display name and export folder"
  value = {
    for id, c in local.selected_customers : id => {
      display_name       = c.displayName
      billing_profile_id = c.billingProfileId
      export_folder      = var.export_scope == "customer" ? "${var.export_root_path}/${id}" : var.export_root_path
    }
  }
}

output "backfill_command" {
  description = "Command to run historical data backfill (run once per month). Needs 'Billing account contributor' on the service principal."
  value       = "for s in $(terraform output -json export_scopes | jq -r '.[]'); do python3 ../backfill_historical_data.py --from-terraform --billing-scope $s --month YYYY-MM; done"
}

output "digiusher_onboarding" {
  description = "Values needed for DigiUsher onboarding"
  value = {
    tenant_id              = var.tenant_id
    application_id         = azuread_application.digiusher_app.client_id
    client_secret          = azuread_application_password.app_password.value
    billing_account_id     = var.billing_account_id
    storage_account_name   = azurerm_storage_account.export_storage.name
    storage_container_name = var.storage_container_name
    export_root_path       = var.export_root_path
  }
  sensitive = true
}
