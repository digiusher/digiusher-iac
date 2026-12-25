# DigiUsher billing access for a Microsoft CSP partner (Partner Center billing API)
#
# Run this in the PARTNER's tenant. It makes one Entra app (service principal)
# that can read the partner's billing data through the Microsoft Graph partner
# billing API: daily rated usage and invoice reconciliation, for all customers.
#
# It creates no storage account and no Azure role assignments, and it does not
# grant access to customer tenants. Microsoft writes each export to its own
# storage and returns a time-limited SAS link; DigiUsher downloads from there.
# See INGESTION_SPEC.md.
#
# Who runs it: a partner Global Administrator or Privileged Role
# Administrator. Granting a Microsoft Graph application permission (admin
# consent) needs one of these roles.
#
# What the service principal gets:
#   - Microsoft Graph application permission PartnerBilling.Read.All
#     ("Read all billing data for your company's tenant", read-only)

terraform {
  required_providers {
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
  }
}

provider "azuread" {
  tenant_id = var.tenant_id
}

# ============================================================================
# VARIABLES
# ============================================================================

variable "tenant_id" {
  type        = string
  description = "The partner's Entra tenant ID (the CSP partner tenant)."
}

variable "billing_currency" {
  type        = string
  description = "The partner's Partner Center billing currency (ISO code, for example USD or EUR). The unbilled export APIs require it."
  default     = "USD"

  validation {
    condition     = can(regex("^[A-Z]{3}$", var.billing_currency))
    error_message = "billing_currency must be a three-letter ISO currency code in upper case, for example USD."
  }
}

variable "app_display_name" {
  type        = string
  description = "Display name of the Entra app."
  default     = "DigiUsherPartnerBilling"
}

variable "client_secret_end_date" {
  type        = string
  description = "Expiry of the client secret (RFC3339, for example 2028-12-31T00:00:00Z). Leave null for the Entra default. Changing it creates a new secret."
  default     = null
}

# ============================================================================
# MICROSOFT GRAPH
# ============================================================================

data "azuread_client_config" "current" {}

data "azuread_application_published_app_ids" "well_known" {}

data "azuread_service_principal" "msgraph" {
  client_id = data.azuread_application_published_app_ids.well_known.result["MicrosoftGraph"]
}

locals {
  # Looked up by name: 7c3e1994-38ff-4412-a99b-9369f6bb7706 in the public cloud
  partner_billing_read_all = data.azuread_service_principal.msgraph.app_role_ids["PartnerBilling.Read.All"]
}

# ============================================================================
# ENTRA APP AND SERVICE PRINCIPAL
# ============================================================================

resource "azuread_application" "digiusher_app" {
  display_name = var.app_display_name
  owners       = [data.azuread_client_config.current.object_id]

  # Shows the permission on the app's "API permissions" page
  required_resource_access {
    resource_app_id = data.azuread_application_published_app_ids.well_known.result["MicrosoftGraph"]

    resource_access {
      id   = local.partner_billing_read_all
      type = "Role"
    }
  }
}

resource "azuread_service_principal" "digiusher_app_sp" {
  client_id                    = azuread_application.digiusher_app.client_id
  app_role_assignment_required = false
  owners                       = [data.azuread_client_config.current.object_id]
}

resource "azuread_application_password" "app_password" {
  display_name   = "DigiUsher secret"
  application_id = azuread_application.digiusher_app.id
  end_date       = var.client_secret_end_date
}

# Admin consent for PartnerBilling.Read.All
resource "azuread_app_role_assignment" "partner_billing_read_all" {
  app_role_id         = local.partner_billing_read_all
  principal_object_id = azuread_service_principal.digiusher_app_sp.object_id
  resource_object_id  = data.azuread_service_principal.msgraph.object_id
}

# ============================================================================
# OUTPUTS
# ============================================================================

output "application_id" {
  description = "Client ID of the DigiUsher app. To also list invoices (for billed history), the partner registers this app in Partner Center. See INGESTION_SPEC.md."
  value       = azuread_application.digiusher_app.client_id
}

output "digiusher_onboarding" {
  description = "Values needed for DigiUsher onboarding"
  value = {
    integration_type = "partner_center_billing"
    tenant_id        = var.tenant_id
    application_id   = azuread_application.digiusher_app.client_id
    client_secret    = azuread_application_password.app_password.value
    secret_expires   = azuread_application_password.app_password.end_date
    billing_currency = var.billing_currency
  }
  sensitive = true
}
