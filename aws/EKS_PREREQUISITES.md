# EKS Cost Analysis Prerequisites

This guide covers the four things your AWS environment needs before Frugal can analyse the cost of your Amazon EKS workloads.

## What this unlocks

With these prerequisites in place, Frugal reports the exact cost of each Kubernetes workload instead of a single cluster total, and flags workloads whose CPU and memory requests are far larger than what they actually use — the reserved-but-idle capacity you are paying for every hour.

> **⚠️ AWS is not GCP here.** On GCP the equivalent telemetry is free and on by default, so a missing prerequisite costs you *precision*. On AWS it is **opt-in and billed**, and it is the **only** source — so a missing prerequisite costs you **whole categories of analysis**. See [Why the AWS story is different](#why-the-aws-story-is-different) before deciding what to enable.

> **⚠️ Start today, not on analysis day.** Neither Container Insights nor Split Cost Allocation Data has a **backfill**. Container Insights data accrues from the moment the addon starts; the CUR takes **up to 24 hours** to redeliver with the new columns. Frugal's right-sizing analysis needs a **7-day window** to compute a trustworthy p95. Enabling any of this the morning of an analysis produces nothing.

## Prerequisites at a glance

| # | Prerequisite | Scope | Enabled by default? | Costs money? | How to enable |
|---|--------------|-------|---------------------|--------------|---------------|
| 1 | Container Insights (`amazon-cloudwatch-observability`) | Per cluster | No | **Yes** | `./frugal-eks-setup.sh` |
| 2 | Split Cost Allocation Data + an hourly CUR with resource IDs | Per payer account | No | Marginal (S3) | `./frugal-cur-setup.sh` **+ prerequisite 4** |
| 3 | The `aws:eks:*` and `karpenter.sh/nodepool` cost allocation tags, activated | Per payer account | No | No | `./frugal-cur-setup.sh --tags-only --enable` |
| 4 | Read access to the CUR bucket (`s3:GetObject`, `s3:ListBucket`, `s3:GetBucketLocation`) | Per payer account | No | No | `./frugal-aws-setup.sh --cur-bucket` |
| 4b | `cur:DescribeReportDefinitions`, to find the report | Per payer account | No | No | Granted by **every** `./frugal-aws-setup.sh` run |

Prerequisite 1 buys **utilisation**. Prerequisites 2–4 buy **precise cost attribution**. They are independent: neither substitutes for the other, and each is useful without the other.

**Prerequisite 3 is independent of prerequisite 2.** Activating the cost allocation tags needs no CUR and no S3 bucket — only `ce:ListCostAllocationTags` to read the tags' status and `ce:UpdateCostAllocationTagsStatus` to change it, plus the script's payer check (`sts:GetCallerIdentity`, `organizations:DescribeOrganization`); the backfill offer also uses `ce:ListCostAllocationTagBackfillHistory` and `ce:StartCostAllocationTagBackfill`. On an estate that skips the CUR entirely (no prerequisite 2), activating `aws:eks:cluster-name` — or, on a Karpenter estate, `karpenter.sh/nodepool` (see [when that works](#the-karpenter-tag-if-you-have-no-awseksclustername)) — still gives Frugal a bill-measured EKS cost trend from Cost Explorer alone. Run `./frugal-cur-setup.sh --tags-only --enable` to activate just the tags, skipping every bucket/CUR step.

---

## Why the AWS story is different

Frugal's Kubernetes cost analysis reads two things: what a workload **costs**, and what it actually **uses**. On GCP both are free and on by default, so a missing piece costs you precision. On AWS the usage side is opt-in and billed, and it is the **only** source — so a missing piece costs you whole categories of analysis.

|  | GCP / GKE | AWS / EKS |
|---|---|---|
| Usage data | free, on by default | **Container Insights — opt-in and billed** |
| Cost attribution | one free per-cluster toggle | a payer toggle + a CUR + one IAM permission |
| Missing a layer costs you | precision | **whole categories of analysis** |

On GKE, a cluster with nothing configured still produces findings — less exact ones. On EKS, a cluster with nothing configured produces **no** right-sizing findings at all, because there is no second source to fall back on:

- Split cost allocation data records what pods **requested**, never what they used. Measured on a live cluster, `splitLineItem/ActualUsage` was empty on every split row while the workload was consuming 997m against a 200m request.
- Cost Explorer resolves only the cluster name — the other five `aws:eks:*` tags return empty there, because they exist solely on split line items.
- The EKS and EC2 describe APIs report **shape**, not consumption.

### What each prerequisite unlocks

| Analysis | Needs Container Insights? | Needs SCAD? |
|---|---|---|
| Right-sizing over-provisioned CPU/memory requests | **Yes — cannot run without it** | No (sharpens the savings figure) |
| Finding abandoned workloads | **Yes — cannot run without it** | No (sharpens the savings figure) |
| Flagging non-production workloads that could run on Spot | **No** — reads the bill only | Helps: resolves mixed Spot/on-demand clusters |

The Spot analysis is the exception worth knowing about: it answers "is this workload already on Spot?" from the bill and the node group's `capacityType`, never from telemetry. It is therefore **the one thing that still produces findings on a cluster with Container Insights switched off.**

**A clean report is not the same as a healthy cluster.** On a cluster without Container Insights, the right-sizing analysis returns nothing because it measured nothing. Frugal does not let that silence read as a pass: your report states how many clusters carried spend but no telemetry, and how many dollars a month sit on them, so an unexamined cluster appears as a priced number rather than an absence. The waste is still there and still unpriced; you are told how much of it there is.

> **⚠️ One gap this does not cover: an account Frugal cannot reach at all.** Everything above works by comparing what the bill says against what telemetry says. If Frugal's IAM role is missing from an account — or its trust policy rejects the assume — then that account's clusters are absent from *both* sides, so there is nothing to compare and nothing to report. The result is a genuinely empty section, and it is the one case that does look like a healthy estate. **Run `frugal-aws-setup.sh` in every account that hosts a cluster, not just the first one.** If you expect findings and see none at all, verify the role exists in each account before assuming the clusters are clean.

---

## 1. Container Insights

### What it is

The `amazon-cloudwatch-observability` EKS addon. It deploys two agents to your cluster: **cloudwatch-agent**, which publishes pod- and container-level CPU and memory metrics to the CloudWatch `ContainerInsights` namespace, and **fluent-bit**, which ships container logs to CloudWatch Logs.

### Why Frugal needs it

It is the only source of actual Kubernetes resource consumption on AWS. Without it, Frugal can see exactly what an EKS cluster costs and nothing about whether that spend is justified.

### ⚠️ It is not free — and the logs usually cost more than the metrics

This is the one place this page diverges sharply from its GKE counterpart. GKE Cost Allocation is free; this is not. Two separate charges:

1. **CloudWatch metrics** — billed per observed resource, scaling with your pod and node count.
2. **CloudWatch Logs ingestion** — fluent-bit ships container logs. **On most clusters this exceeds the metrics charge**, sometimes by a wide margin, and it scales with how chatty your applications are rather than with cluster size.

Two things follow.

**Enable it deliberately, sized against what the cluster already costs.** The EKS control plane alone is $0.10/hour ($73/month) per cluster. On a small cluster that is the majority of the bill: on the two-node cluster this guide was measured against, it was 79.4% of total spend. A cluster whose entire monthly cost is under a few hundred dollars may not justify the telemetry needed to right-size it. `frugal-eks-setup.sh` prints the control-plane cost of the clusters it found immediately before the enablement offer for exactly this reason — it is the one EKS number that is fixed and knowable in advance.

**Set a log-group retention policy in the same change.** The addon creates its log groups with retention set to **Never Expire**. Left alone, log storage accumulates indefinitely and silently, and the storage bill outlives any decision you make about the metrics. `frugal-eks-setup.sh` applies a 7-day retention by default; set a different value with `--retention-days`, or `--retention-days 0` to leave retention alone entirely.

**It only ever sets a retention policy where there is none.** A log group already carrying an explicit retention is never changed — not lengthened, and above all never shortened, since that would silently delete logs the customer chose to keep. So re-running with a different `--retention-days` does not retune groups that are already configured; the script prints the `aws logs put-retention-policy` command for those instead.

### There is no backfill, and the analysis needs 7 days

Metrics appear within roughly five minutes of the addon becoming active — CPU lands about 45 seconds after memory. But a single day of data is not enough to right-size anything: Frugal computes a **p95 over a 7-day window**, long enough to cover a full weekly cycle including weekends and weekly batch jobs. A p95 taken over a Tuesday is not a p95.

Nothing backfills. Enable this on day one of onboarding.

### No `kubectl`, no kubeconfig, no Kubernetes RBAC

Worth stating plainly because it is the opposite of what most people expect from a cluster agent: the CloudWatch agent authenticates through the **node instance role**, not through a Kubernetes service account. `serviceAccountRoleArn` is null on this addon. Enabling Container Insights is a pure AWS API change — you do not need cluster access, a kubeconfig, or any RBAC grant.

### How to check

```bash
aws eks list-addons --cluster-name CLUSTER_NAME --region REGION \
  --query "addons[?@=='amazon-cloudwatch-observability']" --output text
```

Empty output means it is not installed.

### How to enable

Every distinct node group **instance role** needs `CloudWatchAgentServerPolicy`. Node groups commonly share one role — de-duplicate before attaching:

```bash
aws iam attach-role-policy \
  --role-name NODE_INSTANCE_ROLE \
  --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy

aws eks create-addon \
  --cluster-name CLUSTER_NAME --region REGION \
  --addon-name amazon-cloudwatch-observability

aws eks wait addon-active \
  --cluster-name CLUSTER_NAME --region REGION \
  --addon-name amazon-cloudwatch-observability

# Only after the addon is ACTIVE — it creates the log groups.
aws logs put-retention-policy \
  --log-group-name /aws/containerinsights/CLUSTER_NAME/application \
  --retention-in-days 7 --region REGION
```

Or let the script find every cluster and walk you through it — see [Using the scripts](#using-the-scripts).

### Edge cases

- **Fargate-only clusters** have no node instance role, so the policy step does not apply and the addon cannot be installed this way. `frugal-eks-setup.sh` detects and skips them.
- **Karpenter-managed nodes** carry the role on the `EC2NodeClass` rather than on an EKS node group. Read it from the instance profile of a running node.
- Re-running `create-addon` on a cluster that already has it is a **success**, not an error.

---

## 2. Split Cost Allocation Data (SCAD)

### What it is

An AWS Cost Management preference. When it is on, AWS adds **split line items** to your Cost and Usage Report: for each pod, the share of its node's cost attributable to that pod, based on its CPU and memory reservations.

Those rows carry six `aws:eks:*` tags (`cluster-name`, `namespace`, `node`, `workload-name`, `workload-type`, `deployment`) — the only thing that ties a line of AWS spend to a specific Kubernetes workload.

### Why Frugal needs it

Without it, EKS cost arrives as a per-cluster total that must be **estimated** across workloads by their resource requests. With it, Frugal reads the actual node-price-aware per-pod cost.

**Split line items are delivered only inside the CUR file itself; AWS publishes no API that returns them.** Reading SCAD therefore means reading that object out of your S3 bucket — which is why enabling the preference is not sufficient on its own, and why prerequisite 4 exists. `cur:DescribeReportDefinitions` locates the report; it never returns its contents.

It also exposes `splitLineItem/UnusedCost` — the portion of each node nobody reserved. On the two-node cluster this guide was measured against that was **40.2% of node spend**, a bin-packing figure with no GKE equivalent.

### What it does *not* buy

**Utilisation.** The CUR's `splitLineItem/ActualUsage` column was empty on every split row we measured. SCAD tells you what pods reserved, never what they used, so it cannot substitute for prerequisite 1.

### If you will not grant read access to the bucket

Some organisations will not grant object reads on a billing bucket, and that is a supported outcome rather than a dead end. Frugal falls back to estimating each workload's share of its cluster's cost from the CPU and memory it requested.

You keep per-workload cost figures, and the right-sizing analysis still runs — it depends on Container Insights (prerequisite 1), not on this. What you lose is precision: the figures are apportioned rather than read from the bill, and `splitLineItem/UnusedCost` — the share of each node nobody reserved, **40.2%** on the two-node cluster this guide was measured against — has no substitute and simply goes unreported.

### Three requirements, not one

Enabling the preference alone is not sufficient. The CUR must also be configured to carry the data:

1. **The preference** — Billing and Cost Management → Cost Management Preferences → Split cost allocation data → enable for EKS.
2. **A CUR with `SPLIT_COST_ALLOCATION_DATA` and `RESOURCES`, at `HOURLY` granularity.** All three matter: without `RESOURCES` there are no resource IDs to join the control-plane cost on, and daily granularity collapses the split rows.
3. **The six `aws:eks:*` tags activated** as cost allocation tags — see prerequisite 3.

### ⚠️ Up to 24 hours, no backfill

A new or modified report definition takes up to 24 hours to deliver with the new columns, and AWS does not retroactively add split line items to periods before the preference was enabled. Same rule as Container Insights: day one, not analysis day.

### It only exists in the payer account

Split cost allocation data is configured on the **management (payer) account** of your AWS Organization, and the CUR is delivered there. Running the setup in the member account that hosts the cluster does nothing. `frugal-cur-setup.sh` refuses to run outside the payer for exactly this reason — it is the single most common way this step goes wrong.

### How to check

```bash
aws cur describe-report-definitions --region us-east-1 \
  --query "ReportDefinitions[].{Name:ReportName,Artifacts:AdditionalArtifacts,Schema:AdditionalSchemaElements,Granularity:TimeUnit}"
```

You are looking for a report whose `AdditionalSchemaElements` contains both `SPLIT_COST_ALLOCATION_DATA` and `RESOURCES`, with `TimeUnit` of `HOURLY`.

### How much data is this?

More than people expect, and worth measuring before you commit. A **two-node, eleven-workload cluster over 2.5 days** produced a CUR of **10 MB gzipped, 362 MB uncompressed, 385,892 rows**, and 4,515 split line items. Legacy CUR redelivers the **full month to date on every delivery**, so the file grows through the month and resets.

`frugal-cur-setup.sh --audit-only` reports your report's actual size and row count. That number is the input to a real decision, so read it before enabling anything on a large estate.

---

## 3. The `aws:eks:*` cost allocation tags

### What it is

AWS-generated cost allocation tags are **inactive by default**. An inactive tag still appears on the resource; it simply does not appear as a column in the CUR. All six `aws:eks:*` tags must be activated explicitly.

This prerequisite is independent of prerequisite 2 above — activating it needs no CUR and no S3 bucket — only `ce:ListCostAllocationTags` to read the tags' status and `ce:UpdateCostAllocationTagsStatus` to change it, plus the script's payer check (`sts:GetCallerIdentity`, `organizations:DescribeOrganization`); the backfill offer also uses `ce:ListCostAllocationTagBackfillHistory` and `ce:StartCostAllocationTagBackfill`. If `ce:ListCostAllocationTags` is denied, `--tags-only --enable` stops with an error rather than activating nothing. On an estate that never sets up the CUR at all, activating these tags (or, on a Karpenter estate, the `karpenter.sh/nodepool` tag — see below) is what gives Frugal a bill-measured EKS cost trend from Cost Explorer, instead of an estimate with no bill to anchor it. Run it on its own with:

```bash
./frugal-cur-setup.sh --tags-only --enable
```

`--tags-only` is a scope modifier: it combines with `--audit-only`, `--enable` or `--undo` and skips every bucket/CUR step, touching only the cost allocation tags.

### The failure mode

This is the one that produces the most confusing symptom. With SCAD enabled but the tags inactive, the CUR **does** contain split line items — so the report looks correctly configured — but every row's workload identity is blank. Frugal then sees cluster-level cost with no way to attribute it, which is indistinguishable from SCAD being off.

### The Karpenter tag, if you have no `aws:eks:cluster-name`

Karpenter stamps `karpenter.sh/nodepool=<pool>` on every EC2 instance and EBS volume it launches. It's a `UserDefined` cost allocation tag, not `AWSGenerated`, so it doesn't appear in the six-tag list above — `./frugal-cur-setup.sh --audit-only` checks it separately and reports it if it's present but inactive, offering to activate it in `--enable`. Frugal maps its pool names to clusters via the live topology, which gives a bill-measured EKS trend on a Karpenter estate even with `aws:eks:cluster-name` never activated.

It works only when two things hold:

- **Karpenter v1.** Earlier versions tag `karpenter.sh/provisioner-name`, which Frugal doesn't read.
- **Pool names that tell clusters apart.** Cost Explorer reports dollars per tag *value*, so a pool name used in several clusters (a `default` pool everywhere) can't be split between them; its dollars stay unattributed. Frugal uses the tag only when pools unique to one cluster reach at least half the estate's clusters; otherwise it stays on its estimate.

If your pool names repeat across clusters, add a cluster tag to each `EC2NodeClass` instead (`spec.tags`, any key whose **value** is the cluster name) and activate that key the same way.

### How to check and enable

```bash
aws ce list-cost-allocation-tags --type AWSGenerated \
  --query "CostAllocationTags[?starts_with(TagKey,'aws:eks:')].[TagKey,Status]" --output table

aws ce list-cost-allocation-tags --type UserDefined \
  --query "CostAllocationTags[?TagKey=='karpenter.sh/nodepool'].[TagKey,Status]" --output table

aws ce update-cost-allocation-tags-status --cost-allocation-tags-status \
  TagKey=aws:eks:cluster-name,Status=Active \
  TagKey=aws:eks:namespace,Status=Active \
  TagKey=aws:eks:node,Status=Active \
  TagKey=aws:eks:workload-name,Status=Active \
  TagKey=aws:eks:workload-type,Status=Active \
  TagKey=aws:eks:deployment,Status=Active \
  TagKey=karpenter.sh/nodepool,Status=Active
```

### Unlike the rest of this page, these tags CAN be backfilled

Activation applies from the current month forward by default, but AWS lets the **management account** backfill a cost allocation tag's *current* activation status for **up to 12 months**:

```bash
aws ce start-cost-allocation-tag-backfill --backfill-from 2025-10-01T00:00:00Z
```

Limits:
- **one request per 24 hours**, and none while another is already in progress — check with `aws ce list-cost-allocation-tag-backfill-history` (`BackfillStatus`: `PROCESSING` / `SUCCEEDED` / `FAILED`);
- `--backfill-from` must be the **first of a month**, and the twelve months include the current one — requesting in December, the earliest start is January of the same year;
- it only recovers cost where the tag was **actually on the resource** at the time — a tag activated today doesn't retroactively appear on a resource that never carried it;
- a backfill re-applies the **current status of every active cost allocation tag**, not only the EKS/Karpenter ones — deactivating an unrelated tag and then backfilling removes it from history too;
- Cost Explorer, the CUR and Data Exports all refresh within about 24 hours of the backfill succeeding.

`./frugal-cur-setup.sh --enable` (with or without `--tags-only`) offers this backfill automatically right after a successful tag activation, honors `--yes`, and skips the offer if one is already `PROCESSING`. A denied or rate-limited backfill call is reported as a warning, not a failure — the tag activation itself already succeeded.

Extra IAM permissions needed for this: `ce:StartCostAllocationTagBackfill` and `ce:ListCostAllocationTagBackfillHistory`.

See [AWS docs: Backfill cost allocation tags](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/cost-allocation-backfill.html) and the [CLI reference](https://docs.aws.amazon.com/cli/latest/reference/ce/start-cost-allocation-tag-backfill.html).

**Split Cost Allocation Data (§2) and Container Insights (§1) still have no backfill** — this is specific to cost allocation tags.

---

## 4. Read access to the CUR bucket

### What it is

The CUR is a gzipped CSV in an S3 bucket. Frugal reads it by streaming that object — no Athena, no Glue catalog, no workgroup, and none of the `athena:*` / `glue:*` permissions those would need.

What it does need is **read access to the CUR bucket** — `s3:GetObject` to read the report, plus `s3:ListBucket` and `s3:GetBucketLocation` to find the current delivery among the dated partitions and address the bucket in the right region. None of the three is in the base grant `frugal-aws-setup.sh` creates. The base grant includes `s3:GetEncryptionConfiguration` (bucket metadata) but deliberately no object reads.

### Discovery is a separate permission from reading

Before Frugal can read the CUR it has to **find** it — which bucket, which prefix, which columns are enabled. That is `cur:DescribeReportDefinitions`, and it is granted unconditionally by `frugal-aws-setup.sh` rather than by `--cur-bucket`, because requiring the bucket name in order to look up the bucket name would be circular. On its own it reveals only report definitions, never their contents.

**It must be granted in the account that owns the CUR — normally the payer.** Report definitions are account-local: called in a member account, `DescribeReportDefinitions` succeeds and returns an empty list, which is indistinguishable from "no CUR configured". So if Frugal's role exists only in member accounts, run `frugal-aws-setup.sh` in the payer account too, even though that account may run no workloads of its own. Frugal probes every connected account and uses whichever one answers.

Without this permission the CUR is undiscoverable and Frugal falls back to the request-weighted `computed-split` tier — correct numbers, lower precision, and no `splitLineItem/UnusedCost`.

### Cross-account needs two grants, not one

The CUR bucket lives in the payer account; Frugal's role may not. Cross-account S3 access requires **both** sides to allow it:

1. **The IAM policy** on Frugal's role — added by `./frugal-aws-setup.sh <role> <account> --cur-bucket BUCKET`, scoped to that one bucket.
2. **The bucket policy** on the CUR bucket — added by `./frugal-cur-setup.sh --enable`, granting Frugal's role ARN.

Granting only one of the two produces `AccessDenied` with nothing in the IAM policy to explain it. If Frugal's role and the CUR bucket are in the same account, the IAM policy alone is enough.

### Scope

All three actions are scoped to the CUR bucket **only** — never to `*`. They are not restricted to a prefix within it, so within that one bucket `s3:GetObject` can read any object. If your CUR shares a bucket with other data, move the CUR to its own bucket before granting.

**`s3:GetObject` is the only new capability here.** Be precise about what the other two add, because the baseline already covers most of it: the AWS-managed `ViewOnlyAccess` policy that `frugal-aws-setup.sh` attaches already grants `s3:ListAllMyBuckets` and `s3:ListBucket` on `*`, so Frugal can already see every bucket name in the account and list the object keys in them. `GetBucketLocation` on this bucket is genuinely new; `ListBucket` here is redundant with the baseline and is included so the statement stands on its own. What no policy grants until you pass `--cur-bucket` is the ability to read the **contents** of an object — anywhere in the account.

---

## Using the scripts

Two scripts, matching the two independent rails.

### `frugal-eks-setup.sh` — Container Insights

```
Usage: ./frugal-eks-setup.sh [options]

  --regions <a,b,c>                 Audit these regions (default: regions enabled for the account)
  --clusters <a,b,c>                Restrict to these cluster names
  --profile <name>                  AWS CLI profile to use
  --retention-days <n>              Log-group retention to apply (default 7; 0 = leave alone)
  --audit-only                      Audit and stop; never prompts, never changes anything
  --enable-container-insights       Skip the offer and go straight to per-cluster confirmation
  --no-enable-container-insights    Remove the addon (per-cluster confirmation)
  --undo                            Same as --no-enable-container-insights, and explains what remains
  --yes                             Non-interactive; requires an explicit enable/no-enable flag
  -h, --help                        Show help
```

**Default behaviour: audit, then offer.** With no mode flags the script discovers your clusters, reports addon state, node-role policy state and log-group retention, quotes the estimated cost, and — **only if a terminal is attached** — offers to enable.

Nothing is ever changed without two explicit confirmations: one to accept the offer, one per cluster. The gate is on **stdin**, so a pipeline, a cron job or `< /dev/null` reports and exits without offering. Redirecting only *output* (`&> setup.log`) does not suppress the offer, because stdin is still a terminal — the prompt is written to stderr, so under `&>` it lands in the log rather than on screen.

```bash
# Read-only audit — safe anywhere, including CI
./frugal-eks-setup.sh --audit-only

# Audit one region and offer to fix what it finds
./frugal-eks-setup.sh --regions us-east-1

# Non-interactive enable with a 14-day log retention
./frugal-eks-setup.sh --enable-container-insights --retention-days 14 --yes
```

**`--undo` removes the addon but not the bill.** Deleting the addon stops new metrics and new log ingestion, but the log groups it created — and their storage charges — **remain until you delete them**. The script says so and prints the delete commands rather than running them, because those logs may be the only copy you have.

### `frugal-cur-setup.sh` — SCAD, the CUR, and the tags

```
Usage: ./frugal-cur-setup.sh [options]

  --report-name <name>     CUR report name (default: frugal-cur)
  --bucket <name>          S3 bucket for the CUR (default: frugal-cur-<account-id>)
  --prefix <prefix>        S3 key prefix within the bucket (default: cur)
  --frugal-role-arn <arn>  Grant this principal s3:GetObject, s3:ListBucket and
                           s3:GetBucketLocation via the bucket policy
  --count-rows             Also count CUR rows - DOWNLOADS the report, can be slow
  --profile <name>         AWS CLI profile to use
  --audit-only             Audit and stop; never prompts, never changes anything (default)
  --enable                 Create/repair the CUR, activate the tags, grant bucket access
  --undo                   Remove what this script created; explains what it cannot undo
  --tags-only              Scope modifier: skip the bucket/CUR steps, touch only the
                           cost allocation tags (--undo deactivates them instead)
  --yes                    Non-interactive; requires --enable or --undo
  -h, --help               Show help
```

**It refuses to run outside the payer account.** The script compares `organizations:DescribeOrganization.MasterAccountId` against `sts:GetCallerIdentity.Account` and stops if they differ, naming the account you should be in.

```bash
# What is configured today, and how big is the report?
./frugal-cur-setup.sh --audit-only

# Configure everything, including the cross-account bucket grant
./frugal-cur-setup.sh --enable \
  --frugal-role-arn arn:aws:iam::123456789012:role/frugal-readonly

# Just the cost allocation tags - no CUR, no bucket, no S3 permissions needed
./frugal-cur-setup.sh --tags-only --enable
```

The audit reports the report definition's settings, whether split line items are **actually present in the latest manifest** (not merely requested), the tag activation state, the bucket policy state, and the report's size. Row count needs `--count-rows`, which downloads the report — it is left opt-in because on a large estate that is a slow and non-trivial transfer.

If a correctly configured CUR already exists under another name, the audit **adopts it** rather than proposing a second one. `--report-name` only matters when there is nothing suitable to adopt.

**`--undo` cannot undo the preference.** It removes the bucket-policy grant it added, and the report definition **only if this script created it**. A report that already existed and satisfied the requirements is adopted rather than replaced, and adopting it does not make it ours to delete — `--undo` leaves it alone and prints the command if you want it gone anyway. It also deliberately does not turn off the split cost allocation preference — that setting may predate Frugal and may feed other tooling — and it does not delete the bucket or its contents, which are your billing records.

**`--tags-only --undo` is the exception that does touch tags.** It deactivates every `aws:eks:*` tag the audit finds active — account-wide, and including tags that were active before Frugal, because the script keeps no record of which ones it activated. It leaves `karpenter.sh/nodepool` active, does not reverse a backfill that already ran, and prompts first unless `--yes`. A backfill requested after the undo would carry the deactivation into up to 12 months of history.

### They run automatically

`frugal-aws-setup.sh` invokes `frugal-eks-setup.sh --audit-only` at the end of a normal run, and **warns rather than fails** if the script is not next to it. Pass `--skip-eks` to handle EKS separately.

`frugal-cur-setup.sh` is **not** chained, because it must run in the payer account while `frugal-aws-setup.sh` usually runs per member account. Run it separately, once, against the payer.

---

## Manual path (without the scripts)

The complete sequence, per cluster for step 1 and once per payer account for the rest:

```bash
# 1. Container Insights (per cluster) — see the commands above.

# 2. Split cost allocation data: Billing and Cost Management →
#    Cost Management Preferences → Split cost allocation data → enable for EKS.
#    (Console only; there is no CLI for this preference.)

# 3. A CUR that carries it
#    The two regions are NOT the same thing: --region us-east-1 is fixed (the legacy
#    CUR API has only that endpoint), while S3Region must match your bucket's region.
aws cur put-report-definition --region us-east-1 --report-definition '{
  "ReportName": "frugal-cur",
  "TimeUnit": "HOURLY",
  "Format": "textORcsv",
  "Compression": "GZIP",
  "AdditionalSchemaElements": ["RESOURCES", "SPLIT_COST_ALLOCATION_DATA"],
  "S3Bucket": "YOUR_BUCKET",
  "S3Prefix": "cur",
  "S3Region": "YOUR_BUCKET_REGION",
  "RefreshClosedReports": true,
  "ReportVersioning": "OVERWRITE_REPORT"
}'

# 4. Activate the six tags — see prerequisite 3.

# 5. Grant Frugal s3:GetObject, s3:ListBucket and s3:GetBucketLocation on that
#    bucket — both the IAM policy
#    (./frugal-aws-setup.sh ... --cur-bucket YOUR_BUCKET) and, cross-account,
#    the bucket policy.
```

The bucket must already allow `billingreports.amazonaws.com` to write to it (`GetBucketAcl`, `GetBucketPolicy`, `PutObject`), or `put-report-definition` fails validation. `frugal-cur-setup.sh --enable` writes that policy for you.

---

## Troubleshooting

| Symptom | Likely cause | What to do |
|---------|--------------|------------|
| No EKS data at all | Frugal's role cannot reach the region, or the cluster is in an account that was never onboarded | Check `--additional-accounts` on `frugal-aws-setup.sh`; confirm the region is enabled |
| Cost appears per cluster but not per workload | SCAD off, the CUR lacks `SPLIT_COST_ALLOCATION_DATA`/`RESOURCES`, or the tags are inactive | Run `./frugal-cur-setup.sh --audit-only` — it distinguishes all three |
| Split rows exist but every workload is blank | The `aws:eks:*` tags are inactive | [Prerequisite 3](#3-the-awseks-cost-allocation-tags) |
| No right-sizing findings, no errors | Container Insights is off — the cluster is counted in *cluster coverage*, not reported as healthy | Check the coverage figures for cost-only clusters; then [prerequisite 1](#1-container-insights) |
| Nothing at all for a whole account | Frugal's role is missing there, so its clusters are in neither the cost nor the usage side | Run `./frugal-aws-setup.sh` in that account |
| Findings appeared, then a rollout made them vanish | Nothing is wrong — `aws:eks:workload-name` embeds the ReplicaSet hash and changes on every rollout | Frugal keys on `aws:eks:deployment` for this reason; the effect is transient |
| `AccessDenied` reading the CUR | Only one of the two grants is in place | [Prerequisite 4](#4-read-access-to-the-cur-bucket) — the IAM policy **and** the bucket policy |
| Addon installed but no metrics after 15 minutes | The node instance role is missing `CloudWatchAgentServerPolicy`, or the nodes are Karpenter-managed and the role lives elsewhere | `./frugal-eks-setup.sh --audit-only` reports the per-role policy state |
| CloudWatch bill jumped after enabling | fluent-bit log ingestion, and log groups created with retention *Never Expire* | `aws logs put-retention-policy`; see [the cost section](#️-it-is-not-free--and-the-logs-usually-cost-more-than-the-metrics) |
| CUR is enormous / times out | Legacy CUR redelivers the full month to date on every delivery | Report the size from `--audit-only` to Frugal — very large estates may need a different read path |

## Related

- [AWS Setup Guide](README.md) — role creation, WIF, and multi-account onboarding
- [GKE Cost Analysis Prerequisites](../gcp/GKE_COST_TRAPS.md) — the GCP equivalent, and a useful contrast
