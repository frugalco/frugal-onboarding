# GKE Cost Analysis Prerequisites

This guide covers the three things your GCP environment needs before Frugal can analyse the cost of your Google Kubernetes Engine (GKE) workloads.

## What this unlocks

With these prerequisites in place, Frugal reports the exact cost of each Kubernetes workload instead of a single cluster total, and flags workloads whose CPU and memory requests are far larger than what they actually use — the reserved-but-idle capacity you are paying for every hour.

Without them, GKE spend arrives as one opaque line per cluster (or, in the worst case, does not arrive at all), and there is nothing to attribute or right-size.

> **⚠️ Start with prerequisite 1 today, not on analysis day.** GKE Cost Allocation has **no backfill** and takes **up to 3 days** to appear in BigQuery. Enabling it the morning of an analysis produces nothing.

## Prerequisites at a glance

| # | Prerequisite | Scope | Enabled by default? | How to enable |
|---|--------------|-------|---------------------|---------------|
| 1 | GKE Cost Allocation | Per cluster | No | `gcloud` or `./frugal-gke-setup.sh` |
| 2 | Detailed BigQuery billing export | Per billing account | No | GCP Console only |
| 3 | Monitoring access on every cluster-hosting project | Per project | Partially | `./frugal-gcp-setup.sh` |

---

## 1. GKE Cost Allocation

### What it is

A per-cluster GKE setting. When it is on, GKE adds Kubernetes namespace and workload labels to the rows your billing account exports to BigQuery. Those labels are the only thing that ties a line of GCP spend back to a specific Kubernetes workload.

### Why Frugal needs it

Without the labels, a cluster's compute cost is a single undifferentiated number. With them, Frugal can split that number across namespaces and workloads, and compare each workload's cost against its actual CPU and memory usage.

Enabling it is free — see [The cost story](#the-cost-story) for the BigQuery side of the bill.

### ⚠️ There is no backfill

This is the most important thing on the page:

- Cost Allocation data **only accrues from the moment you enable it**. Enabling it today tells you nothing about last month.
- After enabling, it takes **up to 3 days** for the labelled rows to start appearing in BigQuery.
- If you turn it off, the gap in your cost history is **permanent and unrepairable** — turning it back on later does not fill it in.

**Enable it as early as you can**, ideally as soon as you start your Frugal onboarding, even if the analysis is weeks away.

### How to check

```bash
gcloud container clusters list \
  --project PROJECT_ID \
  --format='value(name,location,costManagementConfig.enabled)'
```

An empty third column means Cost Allocation is off for that cluster.

### How to enable

Per cluster:

```bash
gcloud container clusters update CLUSTER_NAME \
  --location LOCATION \
  --enable-cost-allocation
```

`--location` accepts both a zone (for zonal clusters) and a region (for regional clusters), so the same command shape works everywhere. Use the `location` value from the `clusters list` output above.

Or let the script find every cluster and walk you through it — see [Using the script](#using-the-script).

---

## 2. Detailed BigQuery billing export

### What it is

GCP offers more than one BigQuery billing export. Frugal needs the **detailed usage cost** export, not the standard one.

> GCP detailed billing export is not enabled. GKE per-workload cost attribution requires the detailed usage cost export (`gcp_billing_export_resource_v1_*`), which carries the GKE Cost Allocation namespace/workload labels. The standard export (`gcp_billing_export_v1_*`) does not. Enable it at: **GCP Console → Billing → Billing export → Detailed usage cost**.

### Why this is the one people miss

The two exports look almost identical in the BigQuery console, and the standard one is far more common. But only the detailed export carries per-resource rows, and only per-resource rows carry the Kubernetes namespace and workload labels from prerequisite 1.

Both exports can be enabled at the same time and they do not conflict. **Having a standard export configured does not satisfy this prerequisite** — check the table name pattern, not just that "billing export is on".

### The failure mode

With only the standard export, Frugal sees zero per-workload rows. That result is **indistinguishable from having no GKE clusters at all** — there is no error, no warning, just an empty Kubernetes section. This is exactly why it is worth checking the export type explicitly rather than assuming.

### How to check

Look at the table names in your billing dataset:

- `gcp_billing_export_resource_v1_<BILLING_ACCOUNT_ID>` — detailed. This is the one Frugal wants.
- `gcp_billing_export_v1_<BILLING_ACCOUNT_ID>` — standard. Not sufficient for per-workload Kubernetes cost.

```bash
bq ls --format=pretty PROJECT_ID:BILLING_DATASET
```

### How to enable

There is **no gcloud command** for this — it is Console-only:

1. Open **GCP Console → Billing → Billing export**.
2. Select the **Detailed usage cost** tab.
3. Click **Edit settings**, choose a project and BigQuery dataset, and save.

The first rows typically land within 24-48 hours. Combined with prerequisite 1's lag, budget up to 3 days before per-workload cost is queryable.

---

## 3. Monitoring access on every cluster-hosting project

### What it is

Cost comes from BigQuery, but *utilization* — the CPU and memory your workloads actually consume — is read from Cloud Monitoring, **per hosting project**. If a cluster lives in `prod-workloads-1`, Frugal must be able to read metrics from `prod-workloads-1` specifically. Access to the project where the service account was created is not enough.

### Why it matters

Clusters in projects Frugal cannot read are **silently invisible**. They do not appear as errors; they simply do not appear.

### How to check

Confirm the Monitoring API is on in each project that hosts a cluster:

```bash
gcloud services list --enabled \
  --project PROJECT_ID \
  --filter='config.name:monitoring.googleapis.com'
```

And that the service account can read metrics there:

```bash
gcloud projects get-iam-policy PROJECT_ID \
  --flatten='bindings[].members' \
  --filter='bindings.members:serviceAccount:frugal-readonly@my-project.iam.gserviceaccount.com' \
  --format='value(bindings.role)'
```

### How to enable

1. Enable the API: `gcloud services enable monitoring.googleapis.com --project PROJECT_ID`
2. Grant the service account `roles/monitoring.viewer`, or any role containing the `monitoring.timeSeries.list` permission (`roles/viewer` includes it).
3. **List every cluster-hosting project** in `--additional-projects` when you run the setup scripts:

```bash
./frugal-gcp-setup.sh frugal-readonly my-primary-project \
  --impersonate frugal-console@sample-123456.iam.gserviceaccount.com \
  --additional-projects "prod-workloads-1,prod-workloads-2,staging-workloads"
```

Pass the same list to `frugal-gke-setup.sh` so the audit covers those projects too:

```bash
./frugal-gke-setup.sh frugal-readonly my-primary-project \
  --additional-projects "prod-workloads-1,prod-workloads-2,staging-workloads" \
  --audit-only
```

---

## The cost story

Enabling GKE Cost Allocation is **free**. GKE does not charge for it. What it does cost you is BigQuery, in two places:

1. **Storage** — the detailed export table gains additional rows (one set of labelled rows per workload, per SKU, per day).
2. **Query** — those extra rows mean more bytes scanned every time the table is queried, by Frugal and by anything else you run against it.

### The volume cannot be measured in advance

The extra row count scales with your namespace × workload count, and **the incremental rows do not exist until you enable it**. There is no query that can measure them beforehand.

`frugal-gke-setup.sh` therefore reports what your export table costs *today* — a real measurement, taken with a BigQuery dry run that scans nothing — and stops there. It deliberately does not quote a delta, because any such number would be a guess dressed up as a measurement.

### Reference rates

The following are **on-demand list prices for the US multi-region**, given only so you can do your own arithmetic:

| Item | Reference rate |
|------|----------------|
| Query (bytes scanned) | $6.25 per TiB |
| Active logical storage | $0.023 per GiB per month |

Important caveats:

- **BigQuery Editions reservations**: if the queries run against a reservation rather than on-demand, the per-byte query cost is **$0**. The extra rows still consume slot time, but they do not add a per-byte charge.
- **Physical storage billing**: if the dataset is configured for physical (compressed) storage billing, the rate is **$0.04 per GiB** applied to compressed bytes — typically 5–10x less data than the logical figure, so often cheaper overall despite the higher headline rate.
- **Rates change.** Do not treat the table above as current truth. Check the authoritative page: https://cloud.google.com/bigquery/pricing

---

## Using the script

`frugal-gke-setup.sh` audits your clusters, reports Cost Allocation state and what your billing export costs in BigQuery today, and — only if you agree — enables Cost Allocation cluster by cluster.

```
Usage: ./frugal-gke-setup.sh <service-account-name> <project-id> [options]

  --additional-projects <a,b,c>    Also audit these projects (comma-separated)
  --service-account-email <email>  Audit this identity instead of the derived one
  --billing-table <proj:ds.table>  Skip billing-table discovery
  --lookback-days <n>              Days of history for the cost estimate (default 30)
  --audit-only                     Audit and stop; never prompts, never changes anything
  --enable-cost-allocation         Skip the offer and go straight to per-cluster confirmation
  --no-enable-cost-allocation      Disable Cost Allocation (per-cluster confirmation)
  --undo                           Explain why this is not reversible, then exit
  --yes                            Non-interactive; requires an explicit enable/disable flag
  -h, --help                       Show help
```

### Default behaviour: audit, then offer

Run with no mode flags and the script:

1. Discovers your clusters and your billing export table.
2. Reports which clusters have Cost Allocation on, which do not, and what your billing export table costs in BigQuery today.
3. **Only if a terminal is attached**, offers to enable Cost Allocation.

```bash
./frugal-gke-setup.sh frugal-readonly my-project-123
```

**Nothing is ever changed without two explicit confirmations** — one to accept the offer, and one per cluster. The gate is on **stdin**: if stdin is not a terminal (a pipeline, a cron job, `< /dev/null`), the script reports and exits without offering anything.

Note that redirecting only *output* (`&> setup.log`) does not suppress the offer, because stdin is still a terminal. The prompt is written to stderr, so under `&>` it lands in the log file rather than on screen. Redirect stdin as well (`< /dev/null`) — or pass `--audit-only` — for a run that is guaranteed not to prompt.

### Read-only audit

```bash
./frugal-gke-setup.sh frugal-readonly my-project-123 --audit-only
```

`--audit-only` is strictly read-only: it never prompts and never changes anything. This is the mode to use in CI or when you want a report to circulate internally before deciding.

### Non-interactive enable

```bash
./frugal-gke-setup.sh frugal-readonly my-project-123 --enable-cost-allocation --yes
```

`--yes` suppresses prompts, and therefore **requires** an explicit `--enable-cost-allocation` or `--no-enable-cost-allocation`. There is no default action for `--yes` on its own; the script will not guess.

### It runs automatically

`frugal-gcp-setup.sh` invokes `frugal-gke-setup.sh` at the end of a normal run. If you would rather handle GKE separately, pass `--skip-gke`:

```bash
./frugal-gcp-setup.sh frugal-readonly my-project-123 \
  --impersonate frugal-console@sample-123456.iam.gserviceaccount.com \
  --skip-gke
```

### Why `--undo` refuses to do anything

Every other script in this repository has an `--undo` that cleanly reverses what it created. This one cannot, and says so instead of pretending otherwise.

Disabling Cost Allocation is not an undo. Because there is **no backfill**, turning it off and later turning it back on leaves a permanent hole in your cost history covering the entire off period — a hole nothing can repair. An `--undo` that quietly did this would be destroying data while appearing to be a safe rollback.

So `--undo` explains this and exits without changing anything. If you genuinely want Cost Allocation off, use `--no-enable-cost-allocation`, which is explicit about what it does and still confirms per cluster.

---

## Manual path (without the script)

If you would rather not run the script, these are the only two commands it needs.

**List clusters and their Cost Allocation state:**

```bash
gcloud container clusters list \
  --project PROJECT_ID \
  --format='value(name,location,costManagementConfig.enabled)'
```

Repeat for each project that hosts clusters. An empty third column means Cost Allocation is off.

**Enable Cost Allocation on a cluster:**

```bash
gcloud container clusters update CLUSTER_NAME \
  --location LOCATION \
  --enable-cost-allocation
```

`LOCATION` is the value from the second column above — a zone for zonal clusters, a region for regional ones.

**Then, in the Console:** enable the detailed billing export at **Billing → Billing export → Detailed usage cost** (prerequisite 2 — there is no CLI equivalent).

---

## Troubleshooting

| Symptom | Likely cause | What to do |
|---------|--------------|------------|
| No GKE data at all | The billing export is the standard one (`gcp_billing_export_v1_*`), not the detailed one | Check the table name pattern; enable **Billing → Billing export → Detailed usage cost** |
| Some clusters missing, others fine | Those clusters live in projects that were never passed to `--additional-projects`, or `container.googleapis.com` is not enabled there | Add every cluster-hosting project to `--additional-projects` on both scripts; verify the Kubernetes Engine API is enabled in each |
| Cost Allocation is enabled but still nothing appears | The 3-day lag, or you are looking at a period before it was enabled | Wait up to 3 days. Remember there is no backfill — no data exists for any time before you enabled it |
| Costs appear per cluster but not per workload | Cost Allocation is off on that specific cluster | It is per cluster, not per project — check every cluster with the `clusters list` command above |
| Utilization is missing but costs are correct | `monitoring.googleapis.com` is disabled, or the service account lacks `monitoring.timeSeries.list` in the hosting project | See [prerequisite 3](#3-monitoring-access-on-every-cluster-hosting-project) |

## Related

- [GCP Setup Guide](README.md) — service account creation, impersonation, and billing export detection
