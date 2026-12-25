# DigiUsher for CSP partners (Partner Center billing API)

Use this when a Microsoft CSP partner (direct-bill partner or indirect
provider) wants DigiUsher to show the Azure costs of all of its customers.

The Terraform creates one Entra app in the **partner's** tenant with one
read-only permission. DigiUsher uses it to read the partner's billing data
through the Microsoft Graph partner billing API: daily usage and invoice
reconciliation, for every customer, with the customer and subscription on each
row.

## What gets created

| Resource | Purpose |
|---|---|
| Entra app and service principal | DigiUsher's identity in the partner tenant |
| Microsoft Graph application permission `PartnerBilling.Read.All`, with admin consent | Read billed and unbilled Azure usage and invoice reconciliation data |
| Client secret | Credential for DigiUsher |

Nothing else: no storage account, no Azure role assignments, no billing roles,
no access to customer tenants. Microsoft writes each export to its own storage
and returns a time-limited link. See [INGESTION_SPEC.md](INGESTION_SPEC.md).

## Prerequisites

- Run as a partner **Global Administrator** or **Privileged Role
  Administrator** (needed to grant admin consent for a Microsoft Graph
  application permission).
- The partner's Partner Center billing currency.
- Azure CLI logged in to the partner tenant, and Terraform.

## Deploy

```bash
cp terraform.tfvars.example terraform.tfvars   # fill in tenant_id and billing_currency
terraform init
terraform apply
terraform output -json digiusher_onboarding > digiusher_credentials.json
```

Send `digiusher_credentials.json` to DigiUsher over a secure channel.

## Optional: billed history

The Graph API exports billed data per invoice, but cannot list invoices. To
let DigiUsher list invoices (for billed data and history before onboarding),
the partner adds the app in Partner Center:

1. Partner Center > Settings > Account settings > User management >
   Microsoft Entra applications.
2. Add the app shown by `terraform output application_id`.

Without this step, DigiUsher reads unbilled data only: the current billing
period and the last one.

## Not covered

- Legacy CSP Azure subscriptions (offer MS-AZR-0145P)
- Subscriptions that a customer bought outside this partner
- Non-Azure products (Microsoft 365, Dynamics) and Marketplace SaaS

## Remove access

```bash
terraform destroy
```

This deletes the app, its secret and the permission.
