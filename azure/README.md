# Frugal Azure Setup

This script helps you configure Microsoft Azure with read-only access to various services for monitoring and cost analysis purposes.

## Overview

The `frugal-azure-setup.sh` script automates the process of:
- Creating an Entra ID app registration and service principal with comprehensive read-only permissions
- Setting up Workload Identity Federation (WIF) for secure cross-cloud access from GCP
- Configuring access to cost data via Azure Cost Management and Billing
- Assigning the built-in `Reader` role to monitor resources across all Azure services
- Extending the built-in roles with a custom `FrugalExtendedReadOnly` role for cost queries, Advisor, Log Analytics and metrics
- Granting PromQL read access to Azure Monitor workspaces (managed Prometheus), so Frugal can break Azure Monitor Metrics costs down per metric
- Repeating the role assignments across any number of subscriptions in the same Entra ID tenant

### How AWS concepts map to Azure

If you have used `frugal-aws-setup.sh`, the Azure script follows the same flow with these equivalents:

| AWS | Azure |
|-----|-------|
| Account | Subscription (cost and resource boundary) |
| AWS Organizations / OUs | Entra ID tenant + management groups |
| IAM role trusting Google OIDC (WIF) | App registration + service principal + federated identity credential |
| IAM user + access keys | App registration + service principal + client secret |
| AWS managed policies | Built-in Azure RBAC roles (`Reader`, `Cost Management Reader`, ...) |
| Custom `FrugalExtendedReadOnly` policy (one per account) | Custom `FrugalExtendedReadOnly` role definition (one per tenant, assignable in each subscription) |
| AssumeRole chaining into member accounts | Not needed - one service principal is valid tenant-wide; roles are assigned per subscription |

## Prerequisites

- **Azure CLI**: The Azure Command Line Interface (`az`) must be installed and signed in
- **jq**: Command-line JSON processor (required for parsing Azure API responses)
- **Active Azure Subscription**: You need a subscription in the Entra ID tenant where the service principal will live
- **Permissions**:
  - **Owner**, **User Access Administrator** or **Role Based Access Control Administrator** on every subscription you want to monitor. Creating the custom role definition additionally requires `Microsoft.Authorization/roleDefinitions/write`, which RBAC Administrator lacks — Owner or User Access Administrator is recommended
  - Permission to **register applications** in the Entra ID tenant (the *Application Developer* role, or the tenant default "Users can register applications" = Yes)

### Installing Required Tools

**Azure CLI:**
```bash
# macOS
brew install azure-cli

# Linux (Debian/Ubuntu)
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash

# Windows
# Download and run the MSI installer from https://aka.ms/installazurecliwindows
```

**jq (JSON processor):**
```bash
# macOS
brew install jq

# Ubuntu/Debian
sudo apt-get install jq

# CentOS/RHEL
sudo yum install jq

# Windows
# Download from https://jqlang.github.io/jq/download/
```

### Signing in to Azure

```bash
# Sign in to the tenant that owns the subscriptions you want to monitor
az login --tenant <tenant-id>

# Verify who you are and which subscriptions you can see
az account show
az account list -o table
```

The script never changes your CLI's default subscription - every command it runs passes `--subscription` explicitly.

## Quick Start

### For Frugal Integration with WIF (Recommended)

```bash
./frugal-azure-setup.sh <app-name> <subscription-id> --wif <gcp-service-account>:<subject-id>
```

Example:
```bash
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000 \
  --wif frugal-console@sample-123456.iam.gserviceaccount.com:107454444650754356467
```

This creates an app registration with a **federated identity credential** that trusts Google's OIDC issuer, allowing Frugal's GCP-based infrastructure to securely access your Azure resources without long-lived credentials.

**Get the GCP service account email and subject ID from**: Frugal UI → Setup → Azure Integration

**Note**: The format is `service-account-email:subject-id`. Entra ID matches the token's `sub` claim against the service account's numeric unique ID (not the project number used by AWS).

### Multi-Subscription Setup

Frugal supports monitoring multiple Azure subscriptions from a single integration. Because a service principal is valid across the whole Entra ID tenant, no trust relationships or role chaining are needed - the script simply assigns the same roles in each subscription.

> **⚠️ IMPORTANT: Cost Visibility Across Subscriptions**
>
> Roles are assigned **per subscription**. Frugal will see the costs of every subscription configured by this script, through the Cost Management APIs at subscription scope.
>
> **Invoice-level data** for an Enterprise Agreement (EA) or Microsoft Customer Agreement (MCA) lives at the **billing account** scope, which uses separate billing roles that cannot be granted with subscription RBAC. If you need it, grant the service principal a billing role (e.g. *Billing account reader*) in the Azure portal → **Cost Management + Billing** → your billing account → **Access control (IAM)**. The script prints your visible billing accounts as a reminder when you run a multi-subscription setup.
>
> All subscriptions must belong to the **same Entra ID tenant** as the primary subscription. For other tenants, sign in with `az login --tenant <other-tenant>` and run the script again there.

#### Option 1: Selective Monitoring (Manually Specify Subscriptions)

Best for: Tenants with many subscriptions but only monitoring a subset

```bash
./frugal-azure-setup.sh <app-name> <primary-subscription-id> \
  --wif <gcp-service-account>:<subject-id> \
  --additional-subscriptions "11111111-1111-1111-1111-111111111111,22222222-2222-2222-2222-222222222222"
```

#### Option 2: Tenant-Wide Monitoring (Auto-Discover All Subscriptions)

Best for: Tenants with < 10 subscriptions or monitoring all subscriptions

```bash
./frugal-azure-setup.sh <app-name> <primary-subscription-id> \
  --wif <gcp-service-account>:<subject-id> \
  --tenant-subscriptions all
```

Discovery only finds subscriptions that are **visible to the signed-in identity** (`az account list --refresh`). If a subscription is missing, ask its owner to grant you access first.

#### Option 3: Filtered Monitoring (Pattern-Based Discovery)

Best for: Organized tenants where you want to monitor subscriptions matching specific criteria

**Filter by subscription name pattern:**
```bash
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000 \
  --wif frugal-console@sample-123456.iam.gserviceaccount.com:107454444650754356467 \
  --tenant-subscriptions 'Name=*-prod*'
```

**Filter by management group (recursive):**
```bash
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000 \
  --wif frugal-console@sample-123456.iam.gserviceaccount.com:107454444650754356467 \
  --tenant-subscriptions 'mg:production-mg'
```

**Filter by subscription state:**
```bash
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000 \
  --wif frugal-console@sample-123456.iam.gserviceaccount.com:107454444650754356467 \
  --tenant-subscriptions 'State=Enabled'
```

**Available tenant filters:**
- `all` - All enabled subscriptions you can see in the tenant
- `mg:<management-group-id>` - Subscriptions under a management group, including nested groups
- `Name=*pattern*` - Filter by subscription name (supports wildcards, case-insensitive)
- `State=Enabled` - Filter by subscription state

#### Multi-Subscription Prerequisites

**For --additional-subscriptions (Manual List):**
- Every subscription must be in the same tenant you are signed in to
- You need Owner, User Access Administrator or Role Based Access Control Administrator on each subscription
- The script verifies your access to the first additional subscription before continuing

**For --tenant-subscriptions (Tenant Discovery):**
- `mg:` filters need `Microsoft.Management/managementGroups/read` on the management group
- Subscriptions the signed-in identity cannot see are skipped with a warning

#### Adding Subscriptions Later

The script is idempotent - just re-run with the new subscription:

```bash
# Add a new subscription to an existing setup
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000 \
  --wif frugal-console@sample-123456.iam.gserviceaccount.com:107454444650754356467 \
  --additional-subscriptions "11111111-1111-1111-1111-111111111111,33333333-3333-3333-3333-333333333333"  # New subscription added
```

Existing roles are detected and skipped; the custom role definition's assignable scopes are extended to include the new subscription.

### Service Principal with Client Secret

**Single Subscription:**
```bash
./frugal-azure-setup.sh <app-name> <subscription-id>
```

Example:
```bash
./frugal-azure-setup.sh frugal-readonly 00000000-0000-0000-0000-000000000000
```

**Multi-Subscription:**
```bash
./frugal-azure-setup.sh <app-name> <subscription-id> \
  --additional-subscriptions "11111111-1111-1111-1111-111111111111,22222222-2222-2222-2222-222222222222"
```

This creates the same app registration and service principal, but authenticates with a **client secret** (valid for 2 years) instead of a federated credential. The secret is saved to `<app-name>-credentials.json` with file permissions `600`.

**Note**: WIF mode is recommended for production use because no long-lived secret is stored anywhere.

### Updating an existing setup

When a new version of the script adds a role (for example `Monitoring Data Reader`), re-run it with the **same** arguments you used originally. In each subscription, missing roles are added and roles already held are skipped.

- **WIF**: repeat `--wif <sa-email>:<subject-id>`. Running without `--wif` against a WIF app registration takes the client-secret path and adds a client secret to it.
- **Client secret**: answer `N` to "Do you want to create a new client secret anyway?" to keep your current secret.

Or grant just the missing role, once per subscription:

```bash
az role assignment create --assignee-object-id <sp-object-id> \
  --assignee-principal-type ServicePrincipal \
  --role "Monitoring Data Reader" --scope /subscriptions/<subscription-id>
```

`<sp-object-id>` is the service principal's object ID (`az ad sp show --id <client-id> --query id -o tsv`).

### Removing Resources

```bash
./frugal-azure-setup.sh <app-name> <subscription-id> --undo
```

This removes the resources the script created: the seven Frugal role assignments at subscription scope in every subscription visible to the signed-in identity (any state, including disabled), the custom role definition (if nothing else uses it - you are asked first), the federated identity credential, the app registration (which deletes its service principal and secrets), and the local credentials file. Role assignments the script did not create (other roles, or grants at management-group/resource-group scope) are listed but left in place, and you are asked for confirmation before any step that would orphan them. `--undo` refuses to act on an app registration that does not carry the `CreatedBy:frugal-azure-setup` ownership tag. If some subscriptions cannot be listed, the script says so and asks before deleting the app registration, since unlisted assignments would be left behind as orphaned "Unknown" identities.

Deleted app registrations remain recoverable for 30 days under **Entra ID → App registrations → Deleted applications**.

## What the Script Does

### 1. Initial Setup
- Validates Azure CLI and jq are installed and that you are signed in
- Verifies the primary subscription is visible and belongs to the signed-in tenant (optionally enforced with `--tenant`)
- Shows a detailed plan of what will be created/modified and asks for confirmation

### 2. Resources Created

**Once per tenant:**
- 1 App registration (e.g. `frugal-readonly`), tagged `FrugalIntegration`
- 1 Service principal
- 1 Federated identity credential `frugal-gcp-wif` (WIF mode) **or** 1 client secret (secret mode)
- 1 Custom role definition `FrugalExtendedReadOnly`

**In each monitored subscription:**
- 7 Role assignments:
  - `Reader` (built-in)
  - `Cost Management Reader` (built-in)
  - `Billing Reader` (built-in)
  - `Monitoring Reader` (built-in)
  - `Log Analytics Reader` (built-in)
  - `Monitoring Data Reader` (built-in)
  - `FrugalExtendedReadOnly` (custom)
- The subscription is added to the custom role's assignable scopes

**Cost Impact**: These identity and RBAC resources are free. Azure does not charge for app registrations, service principals, role definitions or role assignments.

**Resource Efficiency**:
- If you have 30 subscriptions but only need to monitor 5, use `--additional-subscriptions` to specify only those 5
- Use `--tenant-subscriptions all` only when monitoring most/all subscriptions
- Azure limits each subscription to 4,000 role assignments; this script uses 7 per subscription

### 3. Assigns Read-Only Roles

Both authentication methods receive identical permissions:

| Role | Access Granted |
|------|----------------|
| `Reader` (built-in) | Read-only access to all resources: VMs, Storage, SQL, AKS, Functions, App Service, Azure OpenAI and every other resource provider (`*/read`) |
| `Cost Management Reader` (built-in) | Cost and usage data, budgets, reservation recommendations, Advisor recommendations |
| `Billing Reader` (built-in) | Billing information, invoices, billing periods and price sheets |
| `Monitoring Reader` (built-in) | Azure Monitor metrics, alerts, diagnostic settings and Application Insights (Azure Monitor Logs cost attribution). **Disclosure**: this built-in role also includes `Microsoft.Support/*`, which can create and update support tickets — see [Security Features](#security-features) |
| `Log Analytics Reader` (built-in) | KQL queries against Log Analytics workspaces (log samples, Functions memory analysis, `Usage` / `_BilledSize` queries for Azure Monitor Logs cost attribution). **Disclosure**: this built-in role also includes `Microsoft.Support/*` (create and update support tickets) and `Microsoft.OperationalInsights/workspaces/jobs/export/action`, which can create workspace data-export/search jobs — see [Security Features](#security-features) |
| `Monitoring Data Reader` (built-in) | PromQL queries against Azure Monitor workspaces (managed Prometheus): metric names, labels and sample counts, used to break Azure Monitor Metrics costs down per metric. This is a data-plane read (`Microsoft.Monitor/accounts/data/metrics/read`); without it Frugal shows workspace totals only |
| `FrugalExtendedReadOnly` (custom) | Cost Management query/forecast actions, Advisor recommendation generation, Log Analytics query actions, Azure Monitor Logs cost attribution reads (workspace/table/cluster inventory, diagnostic settings, alert rules, Application Insights), metrics, SQL query performance and storage encryption configuration |

**Extended Permissions Details** - the custom role grants these actions (it has no `DataActions` and no `NotActions`):

| Area | Actions |
|------|---------|
| Cost Management & Billing | `Microsoft.CostManagement/*/read`, `Microsoft.CostManagement/query/action`, `Microsoft.CostManagement/forecast/action`, `Microsoft.Consumption/*/read`, `Microsoft.Billing/*/read`, `Microsoft.Commerce/RateCard/read` |
| Advisor (rightsizing) | `Microsoft.Advisor/recommendations/read`, `Microsoft.Advisor/generateRecommendations/action`, `Microsoft.Advisor/generateRecommendations/read` |
| Log Analytics | `Microsoft.OperationalInsights/workspaces/read`, `Microsoft.OperationalInsights/workspaces/query/read`, `Microsoft.OperationalInsights/workspaces/analytics/query/action`, `Microsoft.OperationalInsights/workspaces/search/action`, `Microsoft.OperationalInsights/workspaces/tables/read`, `Microsoft.OperationalInsights/workspaces/query/*/read`, `Microsoft.OperationalInsights/clusters/read` |
| Azure Monitor | `Microsoft.Insights/metrics/read`, `Microsoft.Insights/metricDefinitions/read`, `Microsoft.Insights/logs/*/read`, `Microsoft.Insights/diagnosticSettings/read`, `Microsoft.Insights/scheduledQueryRules/read`, `Microsoft.Insights/components/read`, `Microsoft.Insights/components/*/read` |
| Azure SQL performance | `Microsoft.Sql/servers/databases/queryStore/read`, `Microsoft.Sql/servers/databases/topQueries/read` |
| Storage encryption | `Microsoft.Storage/storageAccounts/read`, `Microsoft.Storage/storageAccounts/encryptionScopes/read` |
| Pricing / SKUs | `Microsoft.Compute/skus/read` |

The Log Analytics and Azure Monitor rows cover Azure Monitor Logs cost attribution: workspace, table and cluster inventory, `Usage` / `_BilledSize` KQL queries (per-table `workspaces/query/*/read`), diagnostic settings, scheduled query (alert) rules and Application Insights sampling. `Reader`, `Monitoring Reader` and `Log Analytics Reader` already grant these reads; the custom role names them too so it covers the logs plane on its own if you drop one of those built-in roles.

Why a custom role is needed: the built-in `Reader` covers every `*/read` operation, but Azure models several read-only queries as **actions** (`.../query/action`, `.../forecast/action`, `.../generateRecommendations/action`, `.../search/action`) which `Reader` does not include. The custom role adds exactly those; it cannot create, modify or delete anything.

**Updating an existing setup**: when Frugal adds actions to the custom role (for example the Azure Monitor Logs reads above), re-run the same command you used originally, including `--wif <sa-email>:<subject-id>` if you set up WIF (see [Updating an existing setup](#updating-an-existing-setup)). The script compares the full permission set of `FrugalExtendedReadOnly` and updates the role definition (actions and description) in place; existing role assignments and the app registration are left as they are. On a client-secret setup, answer `N` to the new-secret prompt to keep your current secret.

### 4. Authentication Methods

#### Workload Identity Federation (--wif) - Recommended
- Adds a federated identity credential to the app registration with:
  - issuer `https://accounts.google.com`
  - subject = the numeric unique ID of Frugal's GCP service account
  - audience `api://AzureADTokenExchange`
- Frugal exchanges a Google-issued ID token for an Entra ID access token
- No long-lived credentials - uses short-lived tokens
- Most secure option for cross-cloud access

**Benefits of WIF:**
- No credential rotation needed
- Automatic token refresh
- Better security through temporary credentials
- Simplified credential management

#### Client Secret (Default)
- Creates a client secret on the app registration (2-year expiry, existing secrets are kept)
- Saves the credentials to a JSON file with secure permissions (600):
  ```json
  {
    "TenantId": "...",
    "ClientId": "...",
    "ClientSecret": "...",
    "SubscriptionId": "...",
    "AppName": "frugal-readonly",
    "AppObjectId": "...",
    "ServicePrincipalObjectId": "...",
    "SecretExpiresAt": "2028-08-26T15:04:53Z",
    "CreatedAt": "2026-08-26T15:04:54Z"
  }
  ```
- Re-running the script before the expiry date offers to create a new secret (rotation)

## Security Features

- **Read-only access**: Only reader roles and read-only query actions are granted, with two disclosed exceptions: the built-in `Monitoring Reader` and `Log Analytics Reader` roles both include `Microsoft.Support/*`, which can create and update Azure support tickets, and `Log Analytics Reader` also includes `Microsoft.OperationalInsights/workspaces/jobs/export/action`, which can create workspace data-export/search jobs. Neither exposes data beyond what the roles can already read, and Frugal uses neither — but they are actions, not reads. `Microsoft.Support/*` ships with both built-in roles and cannot be dropped without dropping the role itself. If your policy forbids the export action, remove `Log Analytics Reader` from the script's `READONLY_ROLES_WITH_DESC` array (or, for [manual setup](#4-assign-all-seven-roles-in-each-subscription), drop it from the step 4 loop): `FrugalExtendedReadOnly` already carries the Log Analytics query actions and the Azure Monitor Logs reads (tables, per-table queries, clusters, diagnostic settings, alert rules, Application Insights components) listed in the [Extended Permissions Details](#3-assigns-read-only-roles) table, so log cost attribution keeps working without it. Removing it from the array only stops new assignments: re-running setup never removes roles, so on an existing install also delete the assignment in each subscription: `az role assignment delete --assignee <client-id> --role "Log Analytics Reader" --scope /subscriptions/<subscription-id>`. After the array edit, `--undo` also no longer treats a remaining `Log Analytics Reader` assignment as created by the script: it lists it as left in place and asks before deleting the app registration, so delete it with the command above before running `--undo`
- **Metric data-plane read**: The built-in `Monitoring Data Reader` role lets Frugal read metric values and labels in every Azure Monitor workspace (managed Prometheus) in the subscription. It is a read-only data action (`Microsoft.Monitor/accounts/data/metrics/read`) with no actions, so it cannot change any workspace, rule or setting
- **No data modification**: The assigned roles grant no create/update/delete rights on resources (see the two disclosed exceptions above)
- **Temporary credentials with WIF**: Eliminates long-lived credential risks
- **Secure credential handling**: Client secrets (if used) are saved with restricted file permissions (600). The secret is displayed once, in the final summary, for pasting into Frugal — treat your terminal scrollback accordingly. It is never shown in the plan output
- **Confirmation prompts**: Shows all changes before applying them
- **Tenant and subscription verification**: Ensures operations happen in the intended tenant and subscription
- **Single-tenant app**: The app registration is created with `signInAudience = AzureADMyOrg`

## Using with Frugal

### With Workload Identity Federation

After running the script with `--wif`:

1. The script displays your **Tenant ID** and **Client (Application) ID**
2. Copy both values
3. Paste them into the Frugal Azure Setup interface
4. Frugal will use secure token exchange to access your Azure resources

### With a Client Secret

After running the script without `--wif`:

1. The script creates a credentials file
2. View the credentials:
   ```bash
   cat frugal-readonly-credentials.json
   ```
3. Copy the **Tenant ID**, **Client ID**, **Client Secret** and **Subscription ID**
4. Paste them into the Frugal Azure Setup interface

### Using the credentials in your own code

The credentials are a standard Entra ID service principal, so any Azure SDK works with the **OAuth 2.0 client-credentials flow**. In Node.js:

```js
import { ClientSecretCredential } from "@azure/identity";
import { SubscriptionClient } from "@azure/arm-subscriptions";
import { readFileSync } from "node:fs";

const { TenantId, ClientId, ClientSecret } =
  JSON.parse(readFileSync("frugal-readonly-credentials.json", "utf8"));

const credential = new ClientSecretCredential(TenantId, ClientId, ClientSecret);

// Lists every subscription the service principal was granted Reader on
for await (const s of new SubscriptionClient(credential).subscriptions.list()) {
  console.log(s.displayName, s.subscriptionId);
}
```

Multi-subscription discovery works the same way for Frugal: one token per tenant, then `GET /subscriptions` returns every subscription where the service principal holds a role.

## Manual Setup (Without the Script)

Everything the script does can be reproduced by hand, in the Azure portal or with `az`. The steps below are the complete recipe; replace the `<angle-bracket>` values with your own.

### 1. Create the app registration and service principal

```bash
az ad app create --display-name "<app-name>" --sign-in-audience AzureADMyOrg
# Note the "appId" (client ID) and "id" (object ID) in the output
az ad sp create --id <client-id>

# Recommended: tag the app so the script recognises it as Frugal-owned
# (re-runs and --undo refuse to touch same-named apps without this tag)
az rest --method PATCH --url "https://graph.microsoft.com/v1.0/applications/<app-object-id>" \
  --headers Content-Type=application/json \
  --body '{"tags":["FrugalIntegration","CreatedBy:frugal-azure-setup"]}'
```

### 2a. Workload Identity Federation (recommended)

```bash
az ad app federated-credential create --id <app-object-id> --parameters '{
  "name": "frugal-gcp-wif",
  "issuer": "https://accounts.google.com",
  "subject": "<numeric unique ID of Frugal'"'"'s GCP service account>",
  "description": "Frugal GCP service account (Workload Identity Federation)",
  "audiences": ["api://AzureADTokenExchange"]
}'
```

The subject is the GCP service account's **numeric unique ID** (shown in the Frugal UI → Setup → Azure Integration).

### 2b. Client secret (alternative)

```bash
az ad app credential reset --id <app-object-id> --append \
  --display-name frugal-azure-setup --years 2
# Record the "password" field from the output now — it can never be read back later
```

### 3. Create the custom role definition

Save the following as `frugal-extended-readonly.json`, adding one `/subscriptions/<id>` entry to `AssignableScopes` for **every** subscription you will monitor:

```json
{
  "Name": "FrugalExtendedReadOnly",
  "Description": "Extended read-only permissions for Frugal: Cost Management query/forecast, billing and price data, Advisor recommendations, Log Analytics queries, Azure Monitor Logs cost attribution (workspace, table and cluster inventory, diagnostic settings, alert rules, Application Insights sampling), Azure Monitor metrics, SQL query performance and storage encryption configuration",
  "Actions": [
    "Microsoft.CostManagement/*/read",
    "Microsoft.CostManagement/query/action",
    "Microsoft.CostManagement/forecast/action",
    "Microsoft.Consumption/*/read",
    "Microsoft.Billing/*/read",
    "Microsoft.Commerce/RateCard/read",
    "Microsoft.Advisor/recommendations/read",
    "Microsoft.Advisor/generateRecommendations/action",
    "Microsoft.Advisor/generateRecommendations/read",
    "Microsoft.OperationalInsights/workspaces/read",
    "Microsoft.OperationalInsights/workspaces/query/read",
    "Microsoft.OperationalInsights/workspaces/analytics/query/action",
    "Microsoft.OperationalInsights/workspaces/search/action",
    "Microsoft.OperationalInsights/workspaces/tables/read",
    "Microsoft.OperationalInsights/workspaces/query/*/read",
    "Microsoft.OperationalInsights/clusters/read",
    "Microsoft.Insights/metrics/read",
    "Microsoft.Insights/metricDefinitions/read",
    "Microsoft.Insights/logs/*/read",
    "Microsoft.Insights/diagnosticSettings/read",
    "Microsoft.Insights/scheduledQueryRules/read",
    "Microsoft.Insights/components/read",
    "Microsoft.Insights/components/*/read",
    "Microsoft.Sql/servers/databases/queryStore/read",
    "Microsoft.Sql/servers/databases/topQueries/read",
    "Microsoft.Storage/storageAccounts/read",
    "Microsoft.Storage/storageAccounts/encryptionScopes/read",
    "Microsoft.Compute/skus/read"
  ],
  "NotActions": [],
  "DataActions": [],
  "NotDataActions": [],
  "AssignableScopes": [
    "/subscriptions/<subscription-id>"
  ]
}
```

```bash
az role definition create --role-definition @frugal-extended-readonly.json
```

### 4. Assign all seven roles in each subscription

```bash
SP_OBJECT_ID=$(az ad sp show --id <client-id> --query id -o tsv)

for role in "Reader" "Cost Management Reader" "Billing Reader" \
            "Monitoring Reader" "Log Analytics Reader" "Monitoring Data Reader" \
            "FrugalExtendedReadOnly"; do
  az role assignment create \
    --assignee-object-id "$SP_OBJECT_ID" \
    --assignee-principal-type ServicePrincipal \
    --role "$role" \
    --scope "/subscriptions/<subscription-id>"
done
```

Repeat the loop for every subscription. Each subscription must also appear in the custom role's `AssignableScopes` (step 3) before `FrugalExtendedReadOnly` can be assigned there.

If your policy forbids the `Log Analytics Reader` export action (see [Security Features](#security-features)), drop `"Log Analytics Reader"` from the loop and assign the remaining six roles: `FrugalExtendedReadOnly` already covers log cost attribution without it.

### 5. Optional: EA/MCA invoice-level data

Subscription RBAC does not cover the billing account scope. In the Azure portal go to **Cost Management + Billing** → your billing account → **Access control (IAM)** and assign **Billing account reader** to the service principal.

### 6. Hand the values to Frugal

- **WIF**: Tenant ID + Client (Application) ID
- **Client secret**: Tenant ID + Client ID + Client Secret, plus the primary Subscription ID

## Troubleshooting

### Permission Errors

If you encounter permission errors:

1. Ensure your Azure user has:
   - **Owner** or **User Access Administrator** on the subscription (for `Microsoft.Authorization/roleAssignments/write` and `roleDefinitions/write`); **Role Based Access Control Administrator** can assign the roles but cannot create the custom role definition
   - **Application Developer** in Entra ID, or the tenant setting "Users can register applications" enabled
   - If your role is *eligible* through Privileged Identity Management (PIM), activate it before running the script

2. Check your Azure CLI is signed in to the right tenant:
   ```bash
   az account show
   az role assignment list --assignee <your-upn> --scope /subscriptions/<subscription-id> --include-inherited -o table
   ```

### "Application not yet replicated ... retrying"

Entra ID is eventually consistent. A newly created app registration can take from a few seconds to a couple of minutes before the service principal, federated credential or tagging APIs can see it. The script retries these steps automatically (up to 2 minutes for the service principal). If it still fails, just re-run the same command - the app registration is detected and the script continues from where it stopped.

### "Role 'FrugalExtendedReadOnly' doesn't exist"

The custom role definition takes a few seconds to propagate after creation. The script assigns it by resource ID and retries; on a re-run the existing definition is found and assigned immediately.

### `jq: parse error: Invalid numeric literal`

Some Azure CLI installations print Python `DeprecationWarning`/`ResourceWarning` lines on every call. The script exports `PYTHONWARNINGS=ignore` and keeps CLI stderr separate from the JSON it parses, so this should not occur. If you see it, make sure you are running the current version of the script and that `az --version` works without errors in your shell.

### Subscription Not Visible / Wrong Tenant

- `Subscription ... is not visible to the signed-in identity`: run `az account list --refresh` and confirm you have access; ask the subscription owner to grant it if not
- `Subscription ... belongs to tenant X, but you are signed in to Y`: run `az login --tenant X` and repeat. One service principal cannot span tenants - run the script once per tenant
- `Found N app registrations named ...`: Entra ID display names are not unique; delete the duplicates or choose a different app name

### WIF Setup Issues

If the federated identity credential is rejected:
- Verify the format: `service-account@project.iam.gserviceaccount.com:SUBJECT_ID` where the subject ID is the service account's numeric unique ID
- Each app registration supports at most 20 federated identity credentials
- Get both values from the Frugal UI → Setup → Azure Integration

### Cost Management Access

If cost data isn't accessible:
- Cost Management APIs are rate-limited; a `429` response is throttling, not a permission problem - retry after the `Retry-After` interval
- Verify the `FrugalExtendedReadOnly` role was created and assigned (`az role assignment list --assignee <client-id> --all`)
- Cost data for new subscriptions or new resources can take 8-24 hours to appear
- Invoice-level (billing account) data requires a billing role granted in the portal - see the multi-subscription note above

### Azure Monitor Metrics shows workspace totals but no per-metric costs

Frugal breaks managed Prometheus costs down per metric by querying each Azure Monitor workspace with PromQL. If it shows only workspace totals:
- **Role missing**: the service principal needs `Monitoring Data Reader` in the subscription. Setups created before this role was added do not have it - see [Updating an existing setup](#updating-an-existing-setup)
- **Role granted at the wrong scope**: a grant on a single workspace or resource group works for queries, but Frugal's permission check needs the role at subscription scope (or a management group above it) and reports it as missing otherwise
- **Public query access disabled**: an Azure Monitor workspace that only accepts queries over a private link refuses Frugal's queries regardless of roles. This is a network setting on the workspace, not a role assignment

### Client Secret Issues

If using a client secret:
- Secret values can never be read back from Entra ID; if the credentials file is lost, re-run the script to create a new secret
- Ensure the credentials file has proper permissions (600)
- Don't commit credentials to version control (`*credentials*.json` is ignored in this repository)
- Rotate the secret before `SecretExpiresAt`

## Best Practices

1. **Use Workload Identity Federation** for production environments
   - More secure than long-lived client secrets
   - Automatic credential rotation
   - No credential storage needed

2. **Enable cost visibility**
   - Grant a billing-account role for EA/MCA invoice data if you need it
   - Use tags or cost allocation rules for detailed tracking
   - Configure budget alerts in Cost Management

3. **Review permissions regularly**
   - Ensure least privilege access
   - Remove unused app registrations and role assignments (`--undo`)
   - Monitor sign-ins under Entra ID → Enterprise applications → the app → Sign-in logs

4. **Monitor usage**
   - Review the Activity Log for API activity by the service principal
   - Set up Azure Monitor alerts for unusual access patterns
   - Review cost anomalies in Cost Management

## Adding Custom Permissions

If you need to add additional read-only roles:

1. Edit the script's `READONLY_ROLES_WITH_DESC` array
2. Add your role in the format:
   ```bash
   "Role Name|Description of what it grants"
   ```
3. Run the script again - it will assign only the new roles

Example:
```bash
"Storage Blob Data Reader|Read blob contents (data plane) for storage cost analysis"
```

To add actions to the custom role instead, edit `extended_role_actions_json` and re-run: the script compares the definition and updates it in place.

## Script Options Reference

```bash
# Create service principal with client secret
./frugal-azure-setup.sh <name> <subscription-id> [credentials-file]

# Create service principal with WIF (recommended)
./frugal-azure-setup.sh <name> <subscription-id> --wif <sa-email>:<subject-id>

# Multi-subscription
./frugal-azure-setup.sh <name> <subscription-id> --additional-subscriptions "<id>,<id>"
./frugal-azure-setup.sh <name> <subscription-id> --tenant-subscriptions all|mg:<id>|'Name=*pattern*'|State=Enabled

# Guard against running in the wrong tenant
./frugal-azure-setup.sh <name> <subscription-id> --tenant <tenant-id>

# Remove all created resources
./frugal-azure-setup.sh <name> <subscription-id> --undo
```

## Support

For issues or questions:
- Check the script output for detailed error messages
- Verify prerequisites are met
- Ensure proper Azure RBAC and Entra ID permissions
- Review the Azure Activity Log and Entra ID audit logs for API errors

## Next Steps

After successful setup:
1. Verify the service principal can access your Azure resources
2. Grant billing-account access if you need invoice-level cost data
3. Set up any additional monitoring or alerting
4. Document the setup for your team
