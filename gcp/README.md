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

- **jq**: JSON processor
  - Install: `brew install jq` (macOS) or `apt-get install jq` (Linux)

### Required Permissions

The user running this script needs the following permissions in the primary project (and all additional projects if using `--additional-projects`):

**Minimum Required Roles:**
- `roles/iam.serviceAccountAdmin` - Create and manage service accounts
- `roles/iam.roleAdmin` - Create custom IAM roles
- `roles/resourcemanager.projectIamAdmin` - Grant IAM roles to service accounts

**OR**

- `roles/owner` - Full project access (includes all required permissions)

**For billing access**, on the project that holds the BigQuery billing export:
- Permission to change the billing-export dataset's sharing, for example BigQuery Data Owner or BigQuery Admin on that dataset
- Permission to run a query job there (`bigquery.jobs.create`, for example BigQuery Job User); the grant is made with a SQL `GRANT` statement

`roles/owner` on that project covers both.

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
- Permission to enable APIs (`serviceusage.services.enable`, included in `roles/owner` and `roles/serviceusage.serviceUsageAdmin`) if you want the script to turn on the Recommender and BigQuery APIs there; without it the script prints the commands to run (see [Initial Setup](#1-initial-setup))

### Optional Tools

These tools improve functionality but are not required:
- **bq** - BigQuery CLI (part of gcloud SDK)
  - Needed to grant read access on the billing-export dataset; without it the script prints the command to run instead
  - Billing table detection falls back to `gcloud alpha bq` if `bq` is not available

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

### BigQuery Billing Access

Frugal reads your billing data from the BigQuery billing export. The service account gets **BigQuery Data Viewer on the billing-export dataset only**, not on the project, so no other dataset's tables are readable through it.

- **Found automatically:** the script looks for billing export tables in the primary and additional projects and offers to grant read access on the dataset that holds them. At a terminal it asks for each dataset. Run without a terminal (with `y` piped in for the setup confirmation), it grants a single dataset found and grants none when it finds several.
- **Named explicitly:** pass `--billing-dataset <project>.<dataset>` (comma-separated for more than one). Only the named datasets are granted. When you upgrade an existing setup, a project holding an export dataset you did not name keeps its old project-wide Data Viewer binding, and the script prints the command to remove it. Use this when the export lives in a project you are not passing to the script:

  ```bash
  ./frugal-gcp-setup.sh <service-account-name> <primary-project-id> \
    --impersonate <frugal-service-account> \
    --billing-dataset my-billing-project.billing_export
  ```

- **If the grant can't be made** (no `bq`, missing permission, nothing found), the script prints the command to run, and its summary says billing access is missing:

  ```bash
  bq --project_id=<billing-project> query --nouse_legacy_sql \
    'GRANT `roles/bigquery.dataViewer` ON SCHEMA `<billing-project>.<dataset>` TO "serviceAccount:<service-account-email>"'
  ```

BigQuery queries run as jobs in the primary project, so BigQuery Job User (`roles/bigquery.jobUser`) is granted there only.

**BigQuery cost analysis** (job history, and table, reservation and scheduled-query metadata) uses the custom role **Frugal BigQuery metadata reader** (`frugalBigQueryMetadataReader`). It is granted in every project the script configures and reads no table data. Pass `--skip-bigquery-metadata` to leave it out.

### Discovering GKE Projects from the Billing Export

GKE clusters often run in projects other than the one you pass in, and a cluster in a project the service account cannot read is invisible to Frugal: its cost shows up in the bill, but none of its workloads do. Pass `--discover-gke-projects` to find those projects automatically:

```bash
./frugal-gcp-setup.sh <service-account-name> <primary-project-id> \
  --impersonate <frugal-service-account> \
  --discover-gke-projects
```

Once the detailed billing export (`gcp_billing_export_resource_v1_*`) is found, the script queries it for every project with GKE spend in the last 30 days — Kubernetes Engine rows plus node VMs labelled `goog-k8s-cluster-name` — and lists the ones not already configured, with their 30-day gross cost. It then grants the same read-only roles in each of them and includes them in the GKE audit, exactly as if they had been passed to `--additional-projects`. As with those projects, the Recommender and BigQuery APIs are enabled there (best-effort) and the GKE APIs are not.

- **Without the flag**, an interactive run asks whether to look once a detailed export is found; a non-interactive run, or one with `--skip-gke`, skips discovery. The final list of configured projects is printed again once discovery adds any.
- **At a terminal**, the script asks for confirmation before granting in the discovered projects.
- **Projects your account cannot describe** are listed as skipped, with a warning; ask someone with access to run the script with `--additional-projects` for them.
- **If the query fails** (no `bq` CLI, no `bigquery.jobs.create` in the primary project, no read access to the export table), the script warns and finishes setup without discovery.
- **If the billing account cannot be read** (Cloud Billing API off, or your account cannot view it), the script warns and still searches the configured projects for the export tables.
- **If a role cannot be granted** in a discovered project, the script names the project in its summary; the roles that did land stay in place.
- The query reads only the last ~5 weeks of export partitions. It runs as your user, billed to the primary project.
- To remove only the discovered grants later, run the per-project `gcloud` commands the script prints after granting: they remove this service account's bindings in each discovered project, then (if no other account uses them) the custom roles. `--undo` is not a scoped removal: it deletes the service account, but removes its bindings only in the primary project and the `--additional-projects` passed to that undo run, so pass the discovered projects there too or run the printed commands (see below).

### Traditional Key-Based Authentication

```bash
./frugal-gcp-setup.sh <service-account-name> <project-id>
```

This creates a service account and downloads a JSON key file.

### Removing a Service Account

```bash
./frugal-gcp-setup.sh <service-account-name> <project-id> --undo \
  [--additional-projects proj-a,proj-b] [--billing-dataset <project>.<dataset>] \
  [--impersonate <frugal-service-account>]
```

Pass the same `--additional-projects` and `--billing-dataset` values you used at setup: undo only finds billing-export datasets in the projects it is given, and once the service account is deleted a dataset grant it missed can no longer be revoked by name.

This deletes the service account and its key files, revokes its read access on the billing-export datasets it finds (and on any `--billing-dataset` you pass), and offers to delete the custom roles in the primary project. With `bq` installed, if a billing dataset's access cannot be checked or revoked, undo stops after removing the role bindings and before deleting the service account (it asks at a terminal and exits non-zero without one): revoke the access with the printed `bq` command, then re-run `--undo`. Without `bq`, undo cannot check dataset access. It prints the `REVOKE` command for each `--billing-dataset` you pass and treats those datasets the same way. With none passed, it asks before deleting at a terminal, and without one warns and continues. Role bindings are removed in the primary project and in every project passed with `--additional-projects`, including any added by GKE discovery; bindings in projects you leave out stay behind.

## What the Script Does

### 1. Initial Setup
- Validates gcloud CLI is installed and authenticated, and that jq is installed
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
  - Recommender API (`recommender.googleapis.com`) for GCP's rightsizing, idle-resource and commitment recommendations, including Cloud SQL and AlloyDB rightsizing — best-effort
  - BigQuery API (`bigquery.googleapis.com`) for billing queries, job history and table metadata — best-effort
  - BigQuery Data Transfer API (`bigquerydatatransfer.googleapis.com`) for listing BigQuery scheduled queries — best-effort

  **Note**: the first six are required — setup stops if one cannot be enabled. The
  others are best-effort: if an org policy or a missing permission blocks them, the
  script warns and carries on. Without the GKE APIs the GKE audit degrades to whatever
  it can still see (they are skipped entirely under `--skip-gke`); without the
  Recommender API, Frugal has no provider recommendations for that project.

  The Recommender and BigQuery APIs are enabled the same best-effort way in every
  additional project (and every project added by GKE discovery), once you confirm the
  plan. With `--skip-bigquery-metadata`, the two BigQuery APIs are left alone outside the
  primary project.

  The GKE APIs are enabled in the primary project only. If you pass
  `--additional-projects`, enable `container.googleapis.com` and `monitoring.googleapis.com`
  yourself in each project that hosts clusters — otherwise those clusters are invisible to
  the GKE audit:

  ```bash
  gcloud services enable container.googleapis.com monitoring.googleapis.com \
    --project=<project-id>
  ```

### 2. Creates Custom Roles
- **storage.metadata.reader**: lists buckets and objects, and reads bucket settings and access policies. It does not read object contents.
  Permissions: `storage.buckets.get`, `storage.buckets.list`, `storage.buckets.getIamPolicy`, `storage.objects.list`
- **frugalBigQueryMetadataReader** ("Frugal BigQuery metadata reader"): reads BigQuery job history and dataset, table, routine, reservation and scheduled-query metadata. It does not read table data. Skipped with `--skip-bigquery-metadata`.
  Permissions: `bigquery.jobs.listAll`, `bigquery.datasets.get`, `bigquery.tables.list`, `bigquery.tables.get`, `bigquery.routines.list`, `bigquery.routines.get`, `bigquery.reservations.list`, `bigquery.capacityCommitments.list`, `bigquery.reservationAssignments.list`, `bigquery.bireservations.get`, `bigquery.transfers.get`
- **frugalResourceReader** ("Frugal resource reader"): lists AlloyDB clusters and instances and reads the cost figures on recommendations. It does not read database contents (`roles/alloydb.viewer` can run read-only SQL, so it isn't used).
  Permissions: `alloydb.clusters.list`, `alloydb.instances.list`, `billing.resourceCosts.get`
- Custom roles are created in the primary project and each additional project (if specified). An existing role with different permissions is updated in place.

### 3. Assigns Read-Only Roles

The following roles are granted in the primary project and all additional projects:

| Service | Role | Access Granted |
|---------|------|----------------|
| **Logging** | `roles/logging.viewer` | View logs and log-based metrics |
| **Monitoring** | `roles/monitoring.viewer` | View metrics, dashboards, and alerting policies |
| **Cloud Storage** | `storage.metadata.reader` (custom) | Bucket and object metadata, bucket access policies |
| **BigQuery** | `frugalBigQueryMetadataReader` (custom) | Job history, and dataset, table, reservation and scheduled-query metadata |
| | `roles/bigquery.jobUser` | Run BigQuery queries as jobs (primary project only) |
| | `roles/bigquery.dataViewer` | Read the billing export (on the billing-export dataset only, see [BigQuery Billing Access](#bigquery-billing-access)) |
| **Cloud Spanner** | `roles/spanner.viewer` | View instances and schemas |
| **Pub/Sub** | `roles/pubsub.viewer` | View topics and subscriptions |
| **Kubernetes Engine** | `roles/container.viewer` | View GKE clusters, node pools, and Kubernetes resources |
| **Compute Engine** | `roles/compute.viewer` | View instances, disks, and load balancers |
| **Cloud SQL** | `roles/cloudsql.viewer` | View instances and their settings |
| **AlloyDB** | `frugalResourceReader` (custom) | List clusters and instances |
| **Cloud Run** | `roles/run.viewer` | View services |
| **Cloud Functions** | `roles/cloudfunctions.viewer` | View functions |
| **Artifact Registry** | `roles/artifactregistry.reader` | View and pull container images |
| **Recommender** | `roles/recommender.viewer` | View rightsizing, idle-resource, and commitment recommendations |
| | `frugalResourceReader` (custom) | Cost figures on recommendations |
| **Projects** | `roles/browser` | View projects and their folder hierarchy |

The basic `roles/viewer` role is not granted: it can read Firestore documents, Bigtable rows, and, through the default access of new buckets and datasets, object contents and table rows.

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
- Grants the service account read access on the dataset holding the export (see [BigQuery Billing Access](#bigquery-billing-access))
- Displays found billing tables in an easy-to-copy format for use in Frugal
- Provides guidance if billing export needs to be set up

If you only have the standard export, enable the detailed one at **GCP Console → Billing → Billing export → Detailed usage cost**. Both can be enabled at the same time. See [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md) for why this matters.

When a detailed export is found and you pass `--discover-gke-projects` (or answer yes at the prompt), the script then looks in it for other projects that run GKE and grants roles there too — see [Discovering GKE Projects from the Billing Export](#discovering-gke-projects-from-the-billing-export).

### 6. GKE Cluster Audit

At the end of a normal run, the script chains into `frugal-gke-setup.sh`, which:
- Discovers your GKE clusters across the primary and additional projects
- Reports which clusters have GKE Cost Allocation enabled, and what your billing export costs in BigQuery today
- Offers (interactively only, with per-cluster confirmation) to enable Cost Allocation

Pass `--skip-gke` to `frugal-gcp-setup.sh` to suppress this and handle GKE separately. See [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md) for the full `frugal-gke-setup.sh` reference.

## Security Features

- **Read-only access**: Only viewer permissions are granted
- **No access to your stored data**: object contents, table rows, and database contents can't be read. The exceptions: every table in the billing-export dataset (keep the export in a dataset of its own), container images and packages in Artifact Registry, Kubernetes ConfigMaps and pod specs, log entries, and BigQuery job history, which includes query text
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
- Clusters in projects not listed in `--additional-projects` are silently invisible — re-run with `--discover-gke-projects` to find and add them from the billing export
- Full guide: [GKE Cost Analysis Prerequisites](GKE_COST_TRAPS.md)

## Upgrading an Existing Setup

Re-run the script with the same arguments. It:
- updates the custom roles to their current permissions (`storage.metadata.reader` no longer includes `storage.objects.get`)
- grants read access on the billing-export dataset, then removes the project-wide `roles/bigquery.dataViewer` binding. The project-wide binding stays in any project holding a billing dataset that could not be granted, and everywhere if none could, so billing access is never lost.
- grants the BigQuery metadata reader role, then removes the project-wide `roles/bigquery.metadataViewer` and `roles/bigquery.resourceViewer` bindings it replaces
- grants the per-service viewer roles above, then removes `roles/viewer`. It stays in any project where one of them could not be granted.

To make the same change by hand:

```bash
# 1. Read the billing export at dataset level.
bq --project_id=<billing-project> query --nouse_legacy_sql \
  'GRANT `roles/bigquery.dataViewer` ON SCHEMA `<billing-project>.<dataset>` TO "serviceAccount:<service-account-email>"'

# 2. Then remove the project-wide binding (in each project that has it).
gcloud projects remove-iam-policy-binding <project> \
  --member="serviceAccount:<service-account-email>" --role=roles/bigquery.dataViewer

# 3. Drop storage.objects.get from the storage role (in each project that has it).
gcloud iam roles update storage.metadata.reader --project=<project> \
  --permissions=storage.buckets.get,storage.buckets.list,storage.buckets.getIamPolicy,storage.objects.list

# 4. Create the frugalResourceReader role, grant the roles in the table above, then
#    remove roles/viewer (in each project that has it).
gcloud iam roles create frugalResourceReader --project=<project> \
  --title="Frugal resource reader" \
  --permissions=alloydb.clusters.list,alloydb.instances.list,billing.resourceCosts.get
gcloud projects remove-iam-policy-binding <project> \
  --member="serviceAccount:<service-account-email>" --role=roles/viewer

# 5. Unless you run the script with --skip-bigquery-metadata, create and grant the
#    BigQuery metadata reader role, then remove the two roles it replaces (in each
#    project where the grant succeeded).
gcloud iam roles create frugalBigQueryMetadataReader --project=<project> \
  --title="Frugal BigQuery metadata reader" \
  --permissions=bigquery.jobs.listAll,bigquery.datasets.get,bigquery.tables.list,bigquery.tables.get,bigquery.routines.list,bigquery.routines.get,bigquery.reservations.list,bigquery.capacityCommitments.list,bigquery.reservationAssignments.list,bigquery.bireservations.get,bigquery.transfers.get
gcloud projects add-iam-policy-binding <project> \
  --member="serviceAccount:<service-account-email>" \
  --role=projects/<project>/roles/frugalBigQueryMetadataReader
gcloud projects remove-iam-policy-binding <project> \
  --member="serviceAccount:<service-account-email>" --role=roles/bigquery.metadataViewer
gcloud projects remove-iam-policy-binding <project> \
  --member="serviceAccount:<service-account-email>" --role=roles/bigquery.resourceViewer
```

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