# Ingestion spec: CSP partner billing data (Partner Center billing API)

This spec describes how DigiUsher ingests the Azure costs of all of a CSP
partner's customers through the Microsoft Graph partner billing API. The
Terraform in this folder creates the service principal that it uses.

The data feeds cost explorer and forecasting. It does not need to be FOCUS.

## 1. Scope

| In scope | Out of scope |
|---|---|
| Azure plan consumption for every customer of the partner (daily, per resource and meter) | Resource inventory, metrics, recommendations |
| Azure reservation and savings plan charges, and their cost spread over the usage that they cover | Non-Azure products (Microsoft 365, Dynamics, seats), Marketplace SaaS |
| Customer and subscription mapping | Legacy CSP Azure offer (MS-AZR-0145P): not in the v2 API |

Who can use it: Microsoft direct-bill partners and indirect providers (the
partners that are billed by Microsoft). An indirect reseller cannot; its
indirect provider must run the Terraform.

## 2. Where the data is

There is no storage account in the partner tenant. Each export request runs as
a job at Microsoft. When the job is done, Microsoft has written the files to a
directory in **Microsoft's own** Azure Blob storage, and the API returns a
manifest with:

- `rootDirectory`: the blob directory URL
- `sasToken`: a time-limited, read-only SAS token for that directory
- `blobs[]`: the file names (`part-*.json.gz`)
- `eTag`: the data version; a new eTag means new data
- `dataFormat`: `compressedJSONLines` (gzip, one JSON object per line)

DigiUsher downloads the files with the SAS token and stores its own copy. The
manifest link and the SAS token expire (Microsoft does not document how long
they last), so download right after the job completes. An expired manifest
returns `410 Gone`: request a new export.

## 3. Authentication

- Client credentials in the partner tenant:
  `POST https://login.microsoftonline.com/{tenant_id}/oauth2/v2.0/token`
  with `scope=https://graph.microsoft.com/.default`.
- The app has the application permission `PartnerBilling.Read.All` with admin
  consent. No signed-in user, MFA flow or refresh token is needed.
- Values come from `terraform output -json digiusher_onboarding`: `tenant_id`,
  `application_id`, `client_secret`, `secret_expires`, `billing_currency`.
- Track `secret_expires` and ask the partner for a new secret before it expires.
- Public cloud only. The API is not available in Azure Government or 21Vianet.

## 4. Datasets and endpoints

Base URL: `https://graph.microsoft.com/v1.0/reports/partners/billing`

| Dataset | Request | Body |
|---|---|---|
| Unbilled daily rated usage | `POST /usage/unbilled/export` | `{"billingPeriod": "current" or "last", "currencyCode": "<billing_currency>", "attributeSet": "full"}` |
| Billed daily rated usage | `POST /usage/billed/export` | `{"invoiceId": "<id>", "attributeSet": "full"}` |
| Unbilled invoice reconciliation | `POST /reconciliation/unbilled/export` | `{"billingPeriod": "current" or "last", "currencyCode": "<billing_currency>", "attributeSet": "full"}` |
| Billed invoice reconciliation | `POST /reconciliation/billed/export` | `{"invoiceId": "<id>", "attributeSet": "full"}` |

Always send `"attributeSet": "full"`. The `basic` set leaves out the meter
fields, resource group, location, tags, customer domain and subscription name.

Daily rated usage holds Azure plan consumption only. Microsoft states that it
does not include charges for Azure reservations, Azure savings plans, Office,
Dynamics, Power Apps, perpetual software, software subscriptions and
Marketplace SaaS. Reservation and savings plan charges are in the invoice
reconciliation datasets.

## 5. Export flow (the same for every dataset)

1. `POST` the export request. The response is `202 Accepted` with a `Location`
   header: `.../reports/partners/billing/operations/{id}`.
2. `GET` the operation URL. While `status` is `notStarted` or `running`, the
   response has a `Retry-After` header: wait that long, then poll again.
3. When the job is done, follow `resourceLocation` (a manifest:
   `.../reports/partners/billing/manifests/{id}`). Treat both `succeeded` and
   `completed` as done: the Graph docs use `succeeded` in the example response
   and `completed` in the resource definition.
4. For each blob in `blobs[]`, download `{rootDirectory}/{blob.name}?{sasToken}`,
   gunzip it and read it as JSON Lines.
5. If `status` is `failed`, or the manifest returns `410 Gone`, log it and
   start again from step 1 with backoff. Do not cap the number of polls in
   step 2: follow `Retry-After` until the job finishes or fails. Do not retry
   more than a few times a day for the same dataset.

Store the raw files first, then parse them:

```
raw/<partner_tenant_id>/<dataset>/<period_key>/<eTag>/part-*.json.gz
```

`dataset` is one of `usage_unbilled`, `usage_billed`, `recon_unbilled` or
`recon_billed`. `period_key` is the billing period start (`YYYY-MM-01`) for
unbilled data and the invoice ID for billed data. If the eTag did not change
since the last run, skip parsing.

## 6. Schedule

| When | What |
|---|---|
| Daily | Unbilled usage (`current`) and unbilled reconciliation (`current`) |
| Days 1 to 10 of each month | Also unbilled usage (`last`) and unbilled reconciliation (`last`). Microsoft delivers last month's billed data first, so this month's unbilled data can be late in the first days. |
| When a new invoice appears | Billed usage and billed reconciliation for that invoice. Billed data is final: it replaces the unbilled data for that billing period. |
| Onboarding | Backfill: billed usage and billed reconciliation for each past invoice |

Data is available up to 24 hours after usage, sometimes later.

**Replace, do not append.** Each unbilled export is a full snapshot of its
billing period. Delete the parsed rows of that dataset and billing period, then
load the new snapshot. Do the same per invoice for billed data.

### Invoice IDs (billed data and history)

The billed exports need an invoice ID. The Graph API cannot list invoices. The
Partner Center API can:

```
GET https://api.partnercenter.microsoft.com/v1/invoices
```

- Token: client credentials with `resource=https://api.partnercenter.microsoft.com`.
  This is a different token from the Graph token: a Graph token is not valid
  for the Partner Center API.
- Microsoft documents app-only access for this call. The app must also be
  known to Partner Center: the partner adds it under Account settings
  (User management > Microsoft Entra applications, or App management). This is a
  manual step in the Partner Center portal; Terraform cannot do it.
- The page notes that, for invoices after 15 May 2025, the old line-item
  download path in the response is "deprecated". The invoice list itself should
  still be usable. Use the invoice `id` with the Graph billed exports above.
  Confirm this on the first real call.

Microsoft's billing sample notes that only invoices from September 2023
onward are available through the billed exports.

**Without invoice access**, DigiUsher keeps only unbilled data: the current
period, plus the last period until it rolls off. The final `last` snapshot is
close to the billed data (small rounding differences), which is good enough for
cost explorer and forecasting. History before onboarding is then not
available.

## 7. Usage rows: field mapping

Source: daily rated usage (billed or unbilled), `full` attribute set.

| DigiUsher field | Source | Notes |
|---|---|---|
| `usage_date` | `UsageDate` | Date part only (UTC) |
| `customer_id` | `CustomerId` | The customer's Entra tenant ID |
| `customer_name` | `CustomerName` | |
| `customer_domain` | `CustomerDomainName` | |
| `reseller_mpn_id` | `Tier2MpnId` | Indirect reseller, if any |
| `subscription_id` | `EntitlementId` | The Azure subscription ID |
| `subscription_name` | `EntitlementDescription` | |
| `azure_plan_id` | `SubscriptionId` | Partner Center Azure plan ID, not the Azure subscription |
| `resource_id` | `ResourceURI` | Lower case, remove whitespace |
| `resource_group` | `ResourceGroup` | Lower case |
| `region` | `ResourceLocation` | |
| `service` | `MeterCategory` | |
| `service_detail` | `MeterSubCategory` | |
| `meter_id`, `meter_name` | `MeterId`, `MeterName` | |
| `consumed_service` | `ConsumedService` | For example `Microsoft.Compute` |
| `quantity`, `unit` | `Quantity`, `Unit` | |
| `billed_cost` | `BillingPreTaxTotal` | Partner's cost after partner earned credit, in `BillingCurrency` |
| `list_cost` | `Quantity * UnitPrice * PCToBCExchangeRate` | Price-list (retail) cost, converted to the billing currency |
| `currency` | `BillingCurrency` | |
| `pec_percent` | `PartnerEarnedCreditPercentage` | 0 or 15 |
| `tags` | `Tags` | Parse as JSON; keep the raw value if it does not parse |
| `invoice_id` | `InvoiceNumber` | Billed data only |
| `reservation_order_id` | `AdditionalInfo.ReservationOrderId` | Parse `AdditionalInfo` as JSON. See section 9 |
| `benefit_order_id`, `benefit_type` | `BenefitOrderId`, `BenefitType` | Savings plan. See section 9 |
| `amortized_cost` | computed | See section 9 |

Parse every JSON value (`Tags`, `AdditionalInfo`, `PriceBenefits`) leniently.
Microsoft states that it can add, change or remove attributes inside these
values without notice.

## 8. Customers and subscriptions

Build the customer and subscription dimensions from the data:

- customer: `CustomerId` (key), `CustomerName`, `CustomerDomainName`, `Tier2MpnId`
- subscription: `EntitlementId` (key), `EntitlementDescription`, `CustomerId`

A customer with no Azure usage does not appear. That is acceptable for cost
explorer and forecasting.

## 9. Reservations and savings plans

### What the data contains

- **Covered usage is in daily rated usage.** For reservations, `AdditionalInfo`
  has a `ReservationOrderId` property. For savings plans, `BenefitType` is
  `SavingsPlan` and `BenefitOrderId` is set.
- **Covered usage has no cost.** Microsoft documents this for both: "Azure
  reservation: Usage is shown, but charges appear only when usage exceeds the
  prepurchased capacity limit", and the same for savings plans ("Understand
  your bill and reconciliation files"). Savings plan rows show zero in
  `BillingPreTaxTotal`.
- **The charge is in invoice reconciliation.** Commitment lines have
  `TermAndBillingCycle` that contains "Reservation" or "Savings Plan", and a
  `ReservationOrderId`. Other fields: `CustomerId`, `Subtotal` (pretax, billing
  currency), `ChargeType`, `ChargeStartDate`, `ChargeEndDate`,
  `SubscriptionStartDate`, `SubscriptionEndDate`, `BillingFrequency` (blank for
  one-time payments and for all unbilled lines).
- **Matching** (documented by Microsoft):
  `recon.ReservationOrderId = usage.AdditionalInfo.ReservationOrderId` for
  reservations, and `recon.ReservationOrderId = usage.BenefitOrderId` for
  savings plans.
- In CSP, a reservation or savings plan belongs to one customer and applies
  only inside that customer. Cost never moves between customers.

### Which invoice reconciliation lines to load

Load only the commitment lines: `TermAndBillingCycle` contains "Reservation" or
"Savings Plan". Skip all other lines. The Azure plan consumption lines in
invoice reconciliation repeat the daily rated usage, and other products are out
of scope.

### Two cost views

Every row has two cost values, so that both views add up over time:

| Row | `billed_cost` (cash view) | `amortized_cost` |
|---|---|---|
| Pay-as-you-go usage | `BillingPreTaxTotal` | same as `billed_cost` |
| Usage covered by a reservation or savings plan | 0 | its share of the commitment (step 3 below) |
| Commitment charge (from invoice reconciliation) | `Subtotal`, on `ChargeStartDate` | 0 |
| Unused commitment (computed) | 0 | the part of the commitment that no usage used |

- Cash view: matches the invoice. Monthly-paid commitments are a flat monthly
  charge. Upfront commitments are one large charge.
- Amortized view: a smooth daily cost. Use it for cost explorer and
  forecasting by default.

### Amortization algorithm

For each commitment order `o` (one `ReservationOrderId`), per customer:

1. **Daily amount.** For each commitment line `l` of `o`, including refunds and
   exchanges (negative `Subtotal`):
   - `days(l)` = number of days from `ChargeStartDate` to `ChargeEndDate`, inclusive
   - for each day `d` in that range: `daily[o][d] += l.Subtotal / days(l)`

   For a monthly-paid order, the charge period is the month. For an upfront
   order, the charge period is expected to cover the term. If an upfront line
   has a one-month charge period, use `SubscriptionStartDate` to
   `SubscriptionEndDate` instead (to confirm on real data).

2. **Covered rows.** `rows[o][d]` = the usage rows on day `d` that match order
   `o` (see Matching).

3. **Allocate.** For each row `r` in `rows[o][d]`:
   - `weight(r) = r.Quantity * r.UnitPrice`
   - if `UnitPrice` is empty or 0 on covered rows, use the retail price for
     `MeterId` and `ResourceLocation` from the public Azure Retail Prices API
     (`https://prices.azure.com/api/retail/prices`), and as a last resort use
     `Quantity`
   - `r.amortized_cost = daily[o][d] * weight(r) / sum(weights of rows[o][d])`

   Weight by price, not by quantity: a reservation with instance size
   flexibility covers several VM sizes, and a larger VM uses more of it per
   hour.

4. **Unused.** `unused = daily[o][d] - sum(r.amortized_cost)`. If it is not 0,
   add one row: customer = the order's `CustomerId`, subscription = the
   subscription with the most covered usage of `o` in the period (empty if
   none), service = `Reservation (unused)` or `Savings plan (unused)`,
   `amortized_cost = unused`, `billed_cost = 0`.

5. **Currency.** `Subtotal` and `BillingPreTaxTotal` are both in the billing
   currency. The weights only need one currency inside an order: use
   `UnitPrice` (pricing currency, USD for Azure plan) for all rows of that order.

6. **Timing.** An upfront commitment has amortized cost on future days. Keep
   these rows: forecasting can use them. Days without usage data yet show only
   the unused row until the usage arrives, so recompute the amortization of an
   order each time its usage or commitment lines change.

### Savings plan overage

Usage above the savings plan commitment has `BenefitType` = `Charge`. It is
billed at pay-as-you-go prices and is normal usage: `amortized_cost` =
`billed_cost`.

## 10. Checks

- Per invoice: sum of `billed_cost` of usage rows + sum of loaded commitment
  `Subtotal` ≈ the Azure part of the invoice. Small rounding differences are
  expected: Microsoft rounds per invoice line.
- Per order, over its whole term: sum of `amortized_cost` = sum of `Subtotal`.
- Alert if a daily unbilled export has not succeeded for 2 days.
- Alert 30 days before `secret_expires`.

## 11. Limits and errors

- The export jobs are asynchronous. Honour `Retry-After` on both the operation
  status and on HTTP 429.
- Files are split by line count. Download them in parallel.
- `401`/`403` from Graph: the secret expired, admin consent was removed, or
  the app was deleted. Ask the partner to run `terraform apply` again.

## 12. To confirm with the first real data

1. The shape of `AdditionalInfo` and the name of the `ReservationOrderId` key.
2. Whether `UnitPrice` is set on covered rows.
3. The format of `Tags`.
4. `ChargeStartDate`/`ChargeEndDate` on upfront commitment lines.
5. How long the SAS token in the manifest lasts.
6. That `GET /v1/invoices` lists invoices after 15 May 2025 with the app-only
   token, after the partner adds the app in Partner Center.
7. Whether unbilled `last` still returns data after that period's invoice is
   issued.
8. The value of `status` for a finished export: `succeeded` or `completed`.

## References (Microsoft Learn)

- Daily rated usage reconciliation file:
  https://learn.microsoft.com/partner-center/billing/daily-rated-usage-recon-files
- Billed and unbilled daily rated usage reconciliation API v2:
  https://learn.microsoft.com/partner-center/developer/get-billed-unbilled-usage-reconciliation
- New Commerce invoice reconciliation file:
  https://learn.microsoft.com/partner-center/billing/modern-invoice-reconciliation-file
- How to use your reconciliation files (finding the subscription of a
  reservation or savings plan):
  https://learn.microsoft.com/partner-center/billing/use-the-reconciliation-files
- Azure savings plan billing:
  https://learn.microsoft.com/partner-center/billing/azure-savings
- Microsoft Graph partner billing API:
  https://learn.microsoft.com/graph/api/resources/partners-billing-api-overview
- Understand your bill and reconciliation files (reservation usage at zero charge):
  https://learn.microsoft.com/partner-center/billing/read-your-bill
- Microsoft billing sample (C#): https://github.com/microsoft/Partner-Center-Billing-Recon-Samples
- Get a collection of invoices:
  https://learn.microsoft.com/partner-center/developer/get-a-collection-of-invoices
