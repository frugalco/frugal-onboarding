# Frugal GCP Setup

This script helps you create a Google Cloud Platform (GCP) service account with read-only access to various services for monitoring and cost analysis purposes.

## Overview

The `frugal-gcp-setup.sh` script automates the process of:
- Creating a GCP service account with read-only permissions
- Setting up service account impersonation for secure access from Frugal's infrastructure
- Configuring access to billing data, logs, metrics, and other GCP resources
- Auditing your GKE clusters for Kubernetes cost analysis (via `frugal-gke-setup.sh`)

## Prerequisites

### Required Tools

- **gcloud CLI**: The Google Cloud SDK must be installed and authenticated
  - Install: https://cloud.google.com/sdk/docs/install
  - Verify installation: `gcloud --version`
  - Authenticate: `gcloud auth login`
  - Set default project: `gcloud config set project PROJECT_ID`

### Required Permissions

The user running this script needs the following permissions in the primary project (and all additional projects if using `--additional-projects`):

**Minimum Required Roles:**
- `roles/iam.serviceAccountAdmin` - Create and manage service accounts
- `roles/iam.roleAdmin` - Create custom IAM roles
- `roles/resourcemanager.projectIamAdmin` - Grant IAM roles to service accounts

**OR**

- `roles/owner` - Full project access (includes all required permissions)

**How to check your permissions:**
```bash
# Check your current roles in a project
gcloud projects get-iam-policy PROJECT_ID \
  --flatten="bindings[].members" \
  --filter="bindings.members:user:$(gcloud config get-value account)" \
  --format="value(bindings.role)"
```

### Multi-Project Setup Requirements

If using `--additional-projects`, you need:
- The same IAM permissions listed above in **each additional project**
- Ability to list and access each project
- Projects must have billing enabled to access billing export data

### Optional Tools

These tools improve functionality but are not required:
- **jq** - JSON processor for better billing table detection
  - Install: `brew install jq` (macOS) or `apt-get install jq` (Linux)
- **bq** - BigQuery CLI (part of gcloud SDK)
  - The script will fall back to `gcloud alpha bq` if `bq` is not available

### GKE Cost Analysis Prerequisites

If you run Google Kubernetes Engine, three extra things are needed before Frugal can report the cost of each Kubernetes workload (instead of a single cluster total) and flag workloads whose CPU/memory requests far exceed actual usage:

1. **GKE Cost Allocation** enabled on each cluster — off by default, free to enable
2. **Detailed** BigQuery billing export (`gcp_billing_export_resource_v1_*`) — the standard export is not sufficient
3. **Monitoring access in every project that hosts a cluster** — pass them all to `--additional-projects`

> **⚠️ Enable GKE Cost Allocation as early as possible.** There is **no backfill** — data only accrues from the moment you enable it, and it takes **up to 3 days** to appear in BigQuery. Enabling it on the day of an analysis yields nothing.

Full details, cost impact, and the `frugal-gke-setup.sh` reference: **[GKE Cost Analysis Prerequisites →](GKE_COST_TRAPS.md)**

## Quick Start

### For Frugal Integration (Recommended)

```bash
./frugal-gcp-setup.sh <service-account-name> <project-id> --impersonate <frugal-service-account>
```

Example:
```bash
./frugal-gcp-setup.sh frugal-gcp-readonly my-project-123 --impersonate frugal-console@sample-123456.iam.gserviceaccount.com
```

This sets up service account impersonation, allowing Frugal's infrastructure to securely access your GCP resources without requiring service account keys.

**Get the Frugal service account email from**: Frugal UI → Setup → GCP Integration

### Multi-Project Setup

To grant access across multiple GCP projects:

```bash
./frugal-gcp-setup.sh <service-account-name> <primary-project-id> \
  --impersonate <frugal-service-account> \
  --additional-projects "project-2,project-3,project-4"
```

Example:
```bash
./frugal-gcp-setup.sh frugal-readonly my-primary-project \
  --impersonate frugal-console@sample-123456.iam.gserviceaccount.com \
  --additional-projects "dev-project,staging-project,prod-project"
```

This grants the service account read-only access to the primary project and all additional projects listed.

### Traditional Key-Based Authentication

```bash
./frugal-gcp-setup.sh <service-account-name> <project-id>
```

This creates a service account and downloads a JSON key file.

### Removing a Service Account

```bash
./frugal-gcp-setup.sh <service-account-name> <project-id> --undo
```

This removes the service account and all associated permissions.

## What the Script Does

### 1. Initial Setup
- Validates gcloud CLI is installed and authenticated
- Sets the correct GCP project
- Enables required APIs:
  - IAM API (`iam.googleapis.com`) for service account management
  - Cloud Billing API (`cloudbilling.googleapis.com`) for billing export detection
  - Cloud Resource Manager API (`cloudresourcemanager.googleapis.com`) for project-level IAM management
  - Vertex AI API (`aiplatform.googleapis.com`) for AI/ML resource access
  - Cloud SQL Admin API (`sqladmin.googleapis.com`) for Cloud SQL instance metadata
  - AlloyDB API (`alloydb.googleapis.com`) for AlloyDB cluster metadata
  - Kubernetes Engine API (`container.googleapis.com`) for GKE cluster discovery — best-effort
  - Cloud Monitoring API (`monitoring.googleapis.com`) for workload utilization metrics — best-effort

  **Note**: the first six are required — setup stops if one cannot be enabled. The two
  GKE APIs are best-effort: if an org policy or a missing permission blocks them, the
  script warns and carries on, and the GKE audit degrades to whatever it can still see.
  They are skipped entirely under `--skip-gke`.

  APIs are enabled in the primary project only. If you pass `--additional-projects`,
  enable `container.googleapis.com` and `monitoring.googleapis.com` yourself in each of
  those projects — otherwise clusters hosted there are invisible to the GKE audit.

### 2. Creates Custom Roles
- **storage.metadata.reader**: Allows listing GCS buckets and viewing metadata without accessing file contents
- Custom roles are created in the primary project and each additional project (if specified)

### 3. Assigns Read-Only Roles

The following roles are granted in the primary project and all additional projects:

| Service | Role | Access Granted |
|---------|------|----------------|
| **Logging** | `roles/logging.viewer` | View logs and log-based metrics |
| **Monitoring** | `roles/monitoring.viewer` | View metrics, dashboards, and alerting policies |
| **Cloud Storage** | `storage.metadata.reader` (custom) | List buckets and view metadata only |
| **BigQuery** | `roles/bigquery.metadataViewer` | View dataset/table structure |
| | `roles/bigquery.resourceViewer` | View job history and performance stats |
| | `roles/bigquery.dataViewer` | View and query table data |
| | `roles/bigquery.jobUser` | Run BigQuery queries |
| **Cloud Spanner** | `roles/spanner.viewer` | View instances and schemas |
| **Pub/Sub** | `roles/pubsub.viewer` | View topics and subscriptions |
| **Vertex AI** | `roles/viewer` | Read-only access to Vertex AI resources |
| **General** | `roles/viewer` | Read-only access to all project resources |

### 4. Authentication Setup

#### Impersonation Mode (--impersonate)
- Grants Frugal's service account permission to impersonate your service account
- No key files needed - uses short-lived tokens
- Most secure option for production use

#### Service Account Key Mode (Default)
- Creates a JSON key file with secure permissions (600)
- Use by setting: `export GOOGLE_APPLICATION_CREDENTIALS='path/to/key.json'`

### 5. Billing Export Detection
The script automatically:
- Checks if BigQuery billing export is configured
- Searches for billing export tables in the primary project and all additional projects
- Identifies tables matching common billing export patterns:
  - `gcp_billing_export_resource_v1_*` — the **detailed usage cost** export. This is what Frugal wants: it carries the GKE Cost Allocation namespace/workload labels needed for per-workload Kubernetes cost.
  - `gcp_billing_export_v1_*` — the standard export. Usable for general cost tracking, but it does **not** carry the GKE Cost Allocation labels, so per-workload Kubernetes cost is not possible from it.
- Displays found billing tables in an easy-to-copy format for use in Frugal
- Provides guidance if billing export needs to be set up

If you only have the standard export, enable the detailed one at **GCP Console → Billing → Billing export → Detailed usage cost**. Both can be enabled at the same time. See [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md) for why this matters.

### 6. GKE Cluster Audit

At the end of a normal run, the script chains into `frugal-gke-setup.sh`, which:
- Discovers your GKE clusters across the primary and additional projects
- Reports which clusters have GKE Cost Allocation enabled, and what your billing export costs in BigQuery today
- Offers (interactively only, with per-cluster confirmation) to enable Cost Allocation

Pass `--skip-gke` to `frugal-gcp-setup.sh` to suppress this and handle GKE separately. See [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md) for the full `frugal-gke-setup.sh` reference.

## Security Features

- **Read-only access**: Only viewer permissions are granted
- **No data modification**: Cannot create, update, or delete resources
- **Impersonation support**: Eliminates the need for long-lived credentials
- **Secure key handling**: Key files (if used) are created with restricted permissions
- **Confirmation prompts**: Shows all changes before applying them

## Using with Frugal

After running the script with `--impersonate`, you'll see output like this:

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Next steps: Copy and paste the following into the Frugal GCP Setup:

Service Account Email:
  frugal-gcp-readonly@my-project-123.iam.gserviceaccount.com

Primary Project ID:
  my-project-123

BigQuery Billing Export Table(s) Found:
  my-project-123.billing_dataset.gcp_billing_export_resource_v1_01C382_962BAA_264210

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

To complete the setup:

1. Copy the **Service Account Email** and paste it into the Frugal GCP Setup interface
2. Copy the **Primary Project ID** and paste it into Frugal
3. If billing tables are found, copy the **BigQuery Billing Export Table** name(s) and paste into Frugal
4. Frugal will use secure impersonation to access your GCP resources

**Note**: If multiple billing tables are found across different projects, you can configure them all in Frugal for comprehensive cost tracking.

**Note**: If the only table found matches `gcp_billing_export_v1_*`, that is the standard export. It works for general cost tracking, but per-workload Kubernetes cost needs the detailed export (`gcp_billing_export_resource_v1_*`) — see [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md).

## Troubleshooting

### Permission Errors
- Ensure you have the necessary IAM permissions in your GCP project
- Check that the project ID is correct
- You need permissions to create service accounts and assign roles

### API Not Enabled
- The script will attempt to enable required APIs automatically
- If it fails, you may need to enable them manually in the GCP Console

### Billing Export Not Found
- The script checks for BigQuery billing export tables in all configured projects
- If not found, you'll need to configure billing export in the GCP Console
- Visit: https://console.cloud.google.com/billing/YOUR_BILLING_ACCOUNT_ID/export
- Billing exports can be in any of your projects - use `--additional-projects` to search multiple projects

### No GKE / Kubernetes Data
- Check the export type: per-workload Kubernetes cost requires the **detailed** export (`gcp_billing_export_resource_v1_*`), not the standard one
- Check that GKE Cost Allocation is enabled on each cluster (it is off by default and set per cluster)
- Allow up to 3 days after enabling — there is no backfill, so no data exists for any period before you enabled it
- Clusters in projects not listed in `--additional-projects` are silently invisible
- Full guide: [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md)

## Adding More Permissions

To add additional read-only roles:
1. Edit the script's `READONLY_ROLES_WITH_DESC` array
2. Add your role in the format: `"roles/service.viewer|Description"`
3. Run the script again - it will add only the new roles

## Best Practices

1. **Use impersonation mode** for production environments (more secure than key files)
2. **Enable the detailed billing export** to BigQuery for cost analysis (`gcp_billing_export_resource_v1_*`)
3. **Enable GKE Cost Allocation early** if you run GKE — there is no backfill and a 3-day lag ([details](GKE_COST_TRAPS.md))
4. **Review permissions regularly** to ensure least privilege access
5. **Monitor usage** through GCP audit logs