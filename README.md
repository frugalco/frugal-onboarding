# Frugal Onboarding

Welcome to the Frugal onboarding repository! This repository contains scripts and documentation to help you connect your cloud infrastructure to Frugal for cost monitoring and analysis.

## Overview

Frugal is a cloud cost monitoring and optimization platform that provides insights into your cloud spending across multiple providers. Our onboarding scripts automate the process of setting up secure, read-only access to your cloud accounts.

## Architecture

The following diagram shows how Frugal connects to various platforms with **read-only access** to collect cost, usage, and operational data:

```mermaid
graph TB
    F[Frugal Code<br/>Read-Only Access]

    subgraph cloud[☁️ Cloud Providers]
        GCP[🔵 Google Cloud Platform<br/>+ GKE Workload Costs]
        AWS[🟠 Amazon Web Services]
        AZ[🔷 Microsoft Azure]
    end

    subgraph obs[📊 Observability Platforms]
        DD[🟣 Datadog]
        NR[🟢 New Relic]
        CX[🟣 Coralogix]
    end

    subgraph devops[🔧 Source Control]
        GL[🔴 GitLab]
        GH[⚫ GitHub]
    end

    F --> cloud
    F --> obs
    F --> devops

    style F fill:#4A90E2,stroke:#2E5C8A,stroke-width:3px,color:#fff
    style cloud fill:#E8F4F8,stroke:#4A90E2,stroke-width:2px
    style obs fill:#F0E8F8,stroke:#632CA6,stroke-width:2px
    style devops fill:#FFF4E6,stroke:#FF9900,stroke-width:2px
```

### Integration Summary

| Service | Authentication Method | Data Collected (Read-Only) |
|---------|----------------------|-----------------------------|
| 🔵 **Google Cloud Platform** | Service Account Impersonation | Billing Data, Logs, Metrics, Configuration, GKE Per-Workload Cost & Utilization |
| 🟠 **Amazon Web Services** | Workload Identity Federation | Billing Data, Logs, Metrics, Configuration |
| 🔷 **Microsoft Azure** | Workload Identity Federation | Billing Data, Logs, Metrics, Configuration |
| 🟣 **Datadog** | API + Application Keys | Billing Data, Logs, Metrics, Configuration |
| 🟢 **New Relic** | User API Key | Billing Data, Logs, Metrics, Configuration |
| 🟣 **Coralogix** | Team API Key (Bearer) | Usage Units, Logs, Metrics |
| 🔴 **GitLab** | Personal Access Token | Repository Data, CI/CD Pipelines |
| ⚫ **GitHub** | Personal Access Token | Repository Data, Actions Workflows |

> **AI Instrumentation:** Frugal can also attribute your own application's AI/LLM
> spend per call site via the Frugal Metrics SDK — a *push* integration, separate
> from the read-only connectors above. See [AI Instrumentation](#ai-instrumentation).
>
> **AI Assistants (MCP):** Connect Claude Code, Claude Desktop, Codex, or Cursor to your
> Frugal project to explore cost traps and fixes from your editor. See
> [AI Assistants (MCP)](#ai-assistants-mcp).

## Supported Cloud Providers

### 🔵 Google Cloud Platform (GCP)
Located in `gcp/` directory

- **Scripts**: `frugal-gcp-setup.sh`, `frugal-gke-setup.sh`
- **Features**:
  - Service account creation with read-only permissions
  - Service account impersonation (recommended)
  - Multi-project support for organization-wide monitoring
  - Access to billing data, metrics, logs, and resource metadata
  - Vertex AI and AI Platform access
  - Automatic BigQuery billing export detection across all projects
  - Custom storage metadata role for secure bucket listing
  - GKE cluster audit for per-workload Kubernetes cost and utilization, run automatically at the end of setup (suppress with `--skip-gke`)
  - GKE project discovery from the detailed billing export, granting roles in every project that runs GKE (`--discover-gke-projects`)

[View GCP Setup Guide →](gcp/README.md)

[View GKE Cost Analysis Prerequisites →](gcp/GKE_COST_TRAPS.md)

### 🟠 Amazon Web Services (AWS)
Located in `aws/` directory

- **Scripts**: `frugal-aws-setup.sh`, `frugal-eks-setup.sh`, `frugal-cur-setup.sh`
- **Features**:
  - IAM role creation for Workload Identity Federation (recommended)
  - **Multi-account support via AWS Organizations** with auto-discovery
  - Organization-wide monitoring (`--org-accounts all`)
  - Filtered account discovery (by name pattern, OU, or status)
  - Selective account monitoring (`--additional-accounts`)
  - AssumeRole-based cross-account access (no manual profile configuration)
  - IAM user with access keys (alternative option, now supports multi-account)
  - ViewOnlyAccess policy for comprehensive read permissions
  - Custom Cost Explorer policy for billing data access, plus load-balancer tag reads for the EKS load-balancer cost trap (CT_K8S_016)
  - Re-running setup upgrades the custom policy in place, so existing connectors pick up newly added permissions
  - Secure cross-cloud authentication from GCP
  - EKS cluster audit for Kubernetes utilization telemetry, run automatically at the end of setup (suppress with `--skip-eks`)
  - Payer-account audit for the Cost and Usage Report and split cost allocation data, which attribute EKS spend per workload

[View AWS Setup Guide →](aws/README.md)

[View EKS Cost Analysis Prerequisites →](aws/EKS_PREREQUISITES.md)

### 🔷 Microsoft Azure
Located in `azure/` directory

- **Script**: `frugal-azure-setup.sh`
- **Features**:
  - App registration + service principal with Workload Identity Federation (recommended)
  - **Multi-subscription support** with tenant-wide auto-discovery
  - Tenant-wide monitoring (`--tenant-subscriptions all`)
  - Filtered subscription discovery (by name pattern, management group, or state)
  - Selective subscription monitoring (`--additional-subscriptions`)
  - No role chaining needed — one service principal is valid tenant-wide
  - Client secret authentication (alternative option)
  - Built-in Reader + cost/monitoring/log roles for comprehensive read permissions
  - Custom `FrugalExtendedReadOnly` role for Cost Management query/forecast access, plus Log Analytics and Azure Monitor Logs reads for log cost attribution
  - Secure cross-cloud authentication from GCP

[View Azure Setup Guide →](azure/README.md)

### 🟢 New Relic
Located in `newrelic/` directory

- **Script**: `frugal-newrelic-setup.sh`
- **Features**:
  - API key validation and testing
  - Account access verification
  - Data source detection (APM, Infrastructure, Synthetics)
  - Secure credential storage
  - Guided setup process for creating dedicated users

[View New Relic Setup Guide →](newrelic/README.md)

### 🟣 Datadog
Located in `datadog/` directory

- **Script**: `frugal-datadog-setup.sh`
- **Features**:
  - Service account-based authentication with API and Application Keys
  - Custom role creation with minimal read-only permissions
  - Comprehensive API endpoint testing and validation
  - Data source detection (Metrics, Monitors, Logs, Usage)
  - Secure credential storage and management

[View Datadog Setup Guide →](datadog/README.md)

### 🟣 Coralogix
Located in `coralogix/` directory

- **Setup**: Documentation-based — connect directly in the Frugal UI (no script)
- **Features**:
  - Team API key authentication, read-only via `DataQuerying` + `DataUsage` presets
  - Automatic region detection from your Coralogix login URL
  - Usage-unit, log, and metric collection for cost attribution
  - Unit-based cost model with configurable unit price

[View Coralogix Setup Guide →](coralogix/README.md)

### 🔴 GitLab
Located in `gitlab/` directory

- **Script**: `frugal-gitlab-setup.sh`
- **Features**:
  - Personal Access Token setup with read-only permissions
  - Access to repository files and commit history
  - View issues, merge requests, and CI/CD pipelines
  - Support for both GitLab.com and self-hosted instances
  - Secure credential storage and token validation

[View GitLab Setup Guide →](gitlab/README.md)

## AI Instrumentation

Beyond connecting to providers for **read-only** cost data, Frugal can also
instrument your own application to attribute **AI/LLM spend down to the exact
file and function** that issued each model call. Unlike the integrations above,
this is a *push* model: you add a lightweight SDK to your service and it emits
telemetry to Frugal — there's no cloud account to grant access to.

### 🤖 Frugal Metrics
Located in `frugal-metrics/` directory

- **Setup**: Documentation-based — install the SDK and wrap your AI clients (no script)
- **Features**:
  - One-line wrap for OpenAI, Anthropic, and AWS Bedrock clients (Node.js & Python)
  - Per-call-site attribution (file + function) of tokens, latency, errors, and cost
  - Proportional dollar attribution from real provider billing — accurate, not estimated
  - Safe by default: no-op when unconfigured, never alters your model traffic
  - Powers targeted, dollar-quantified **Frugal Fixes** (prompt caching, trimming, …)

[View Frugal Metrics Setup Guide →](frugal-metrics/README.md)

## AI Assistants (MCP)

Connect your AI assistant to Frugal so it can answer questions about your
project's cost data from your editor or chat. Frugal hosts the MCP server — your
assistant pulls data from it, and there's nothing to install or run.

### 🔌 MCP Connect
Located in `mcp/` directory

- **Setup**: Documentation-based — copy a URL or command from the Frugal UI (no script)
- **Features**:
  - Hosted MCP server — nothing to install or run
  - Works with Claude Code, Claude Desktop / claude.ai, Codex CLI, Codex Desktop, and Cursor
  - Browser sign-in with your Frugal login — no API keys to create or rotate
  - Ask about cost traps, fixes, and AI call-site spend right from your assistant
  - Built-in `investigate` and `review` prompts for cost research and branch reviews

[View MCP Connect Setup Guide →](mcp/README.md)

## Quick Start

### For GCP Users
```bash
cd gcp
./frugal-gcp-setup.sh <service-account-name> <project-id> --impersonate <frugal-service-account>
```

For multi-project setup:
```bash
cd gcp
./frugal-gcp-setup.sh <service-account-name> <project-id> \
  --impersonate <frugal-service-account> \
  --additional-projects "project-2,project-3"
```

**GKE users**: pass `--discover-gke-projects` to find every project with GKE spend in the detailed billing export and grant roles there too. The script chains into `frugal-gke-setup.sh` at the end to audit your clusters (pass `--skip-gke` to suppress). To run the audit on its own, read-only:
```bash
cd gcp
./frugal-gke-setup.sh <service-account-name> <project-id> \
  --additional-projects "project-2,project-3" \
  --audit-only
```

> **⚠️ Enable GKE Cost Allocation as early as possible** — there is no backfill and up to a 3-day lag. See the [GKE Cost Analysis Prerequisites](gcp/GKE_COST_TRAPS.md).

### For AWS Users

> **💡 Multi-Account Cost Visibility**: For organization-wide cost data, run the script from your **AWS Organizations management account**. Member accounts can only see their own costs.

**Single account:**
```bash
cd aws
./frugal-aws-setup.sh <role-name> <account-id> --wif <gcp-service-account>:<project-number>
```

**Multi-account (organization-wide):**
```bash
cd aws
./frugal-aws-setup.sh <role-name> <account-id> \
  --wif <gcp-service-account>:<project-number> \
  --org-accounts all
```

**Multi-account (selective):**
```bash
cd aws
./frugal-aws-setup.sh <role-name> <account-id> \
  --wif <gcp-service-account>:<project-number> \
  --additional-accounts "111111111111,222222222222,333333333333"
```

**Multi-account (filtered by pattern):**
```bash
cd aws
./frugal-aws-setup.sh <role-name> <account-id> \
  --wif <gcp-service-account>:<project-number> \
  --org-accounts 'Name=*-prod*'
```

**EKS users**: the script chains into `frugal-eks-setup.sh --audit-only` at the end to audit your clusters (pass `--skip-eks` to suppress). Per-workload Kubernetes analysis needs two independent things, and they live in different accounts:

```bash
cd aws
# Utilization — per member account, wherever the clusters are
./frugal-eks-setup.sh --audit-only

# Cost attribution — in the PAYER account only; the script refuses to run elsewhere
./frugal-cur-setup.sh --audit-only
```

> **⚠️ Enable both as early as possible** — Container Insights and split cost allocation data have no backfill, the CUR takes up to 24 hours, and the right-sizing analysis needs a 7-day window. The cost allocation tags are the exception: they can be backfilled up to 12 months after activation (`./frugal-cur-setup.sh --tags-only --enable`), so even a customer who skips the CUR can get a bill-measured EKS trend. Unlike GKE, the telemetry here is **opt-in and billed**, so a missing prerequisite removes whole categories of analysis rather than making them less precise. See the [EKS Cost Analysis Prerequisites](aws/EKS_PREREQUISITES.md).

### For Azure Users

> **💡 Multi-Subscription Cost Visibility**: Roles are assigned per subscription. For EA/MCA invoice-level data, additionally grant the service principal a billing role in the Azure portal (Cost Management + Billing).

**Single subscription:**
```bash
cd azure
./frugal-azure-setup.sh <app-name> <subscription-id> --wif <gcp-service-account>:<subject-id>
```

**Multi-subscription (tenant-wide):**
```bash
cd azure
./frugal-azure-setup.sh <app-name> <subscription-id> \
  --wif <gcp-service-account>:<subject-id> \
  --tenant-subscriptions all
```

**Multi-subscription (selective):**
```bash
cd azure
./frugal-azure-setup.sh <app-name> <subscription-id> \
  --wif <gcp-service-account>:<subject-id> \
  --additional-subscriptions "11111111-...,22222222-..."
```

**Multi-subscription (filtered by pattern or management group):**
```bash
cd azure
./frugal-azure-setup.sh <app-name> <subscription-id> \
  --wif <gcp-service-account>:<subject-id> \
  --tenant-subscriptions 'Name=*-prod*'   # or: mg:<management-group-id>
```

### For New Relic Users
```bash
cd newrelic
./frugal-newrelic-setup.sh <account-id>
```

### For Datadog Users
```bash
cd datadog
./frugal-datadog-setup.sh
```

### For Coralogix Users

Coralogix is connected directly in the Frugal UI — there's no script to run.
Create a team API key in Coralogix (see the [Coralogix guide](coralogix/README.md)),
then paste your Coralogix login URL and key into the Coralogix card on Frugal's
onboarding screen. Frugal detects your region from the URL automatically.

### For GitLab Users
```bash
cd gitlab
./frugal-gitlab-setup.sh <username-or-group>
```

## Security Model

All our onboarding scripts follow security best practices:

- **Read-only access**: No ability to modify your infrastructure
- **Least privilege**: Only permissions necessary for cost monitoring
- **No long-lived credentials**: Preference for token-based authentication
- **Transparent operations**: Scripts show all changes before applying them
- **Easy removal**: `--undo` flag to cleanly remove all created resources. Two scripts qualify what "all" means rather than overstating it: `frugal-gke-setup.sh` creates no resources and [explains why disabling GKE Cost Allocation is not a safe rollback](gcp/GKE_COST_TRAPS.md#why---undo-refuses-to-do-anything), and `frugal-eks-setup.sh` / `frugal-cur-setup.sh` list what they deliberately leave behind — your log groups and your billing records

## Authentication Architecture

### GCP → GCP Access
- Uses service account impersonation
- Frugal's GCP service account impersonates your service account
- No keys exchanged

### GCP → AWS Access
- Uses Workload Identity Federation
- AWS trusts Google's OIDC provider
- Frugal's GCP service account assumes AWS IAM role
- No AWS credentials stored

### GCP → Azure Access
- Uses Workload Identity Federation
- Entra ID trusts Google's OIDC issuer via a federated identity credential
- Frugal's GCP service account exchanges its Google ID token for an Entra ID token
- No Azure credentials stored

### GCP → New Relic Access
- API key-based authentication
- Keys stored securely in GCP Secret Manager
- Regular key rotation supported
- User-based permissions model

### GCP → Datadog Access
- Service account-based API key authentication
- API Key and Application Key pair for secure access
- Custom roles with least privilege permissions
- Keys stored securely with restricted file permissions

### GCP → Coralogix Access
- Team API key authentication (Bearer token)
- Read-only via `DataQuerying` + `DataUsage` permission presets
- Key stored securely (encrypted at rest), never in plaintext
- Region auto-detected from the tenant login URL

## Prerequisites

### For GCP Setup
- `gcloud` CLI installed and authenticated (`gcloud auth login`)
- `jq` command-line JSON processor installed
- IAM permissions in target project(s):
  - `roles/iam.serviceAccountAdmin` (create service accounts)
  - `roles/iam.roleAdmin` (create custom roles)
  - `roles/resourcemanager.projectIamAdmin` (grant IAM roles)
  - OR `roles/owner` (includes all required permissions)
- Active GCP project with billing enabled
- For multi-project setup: same permissions in each additional project
- For GKE per-workload cost analysis:
  - **GKE Cost Allocation** enabled per cluster — off by default. **There is no backfill and it takes up to 3 days to appear in BigQuery**, so enable it as early as possible; enabling it on the day of an analysis yields nothing
  - The **detailed** BigQuery billing export (`gcp_billing_export_resource_v1_*`) — the standard export does not carry the GKE Cost Allocation labels
  - Cloud Monitoring access in **every project that hosts a cluster** (list them all in `--additional-projects`)
  - See [GKE Cost Analysis Prerequisites](gcp/GKE_COST_TRAPS.md)

### For AWS Setup
- `aws` CLI installed and configured
- `jq` command-line JSON processor installed
- IAM permissions to create roles/users and attach policies
- Valid AWS account ID
- **For multi-account setups**: Access to the AWS Organizations management account (for consolidated billing/cost visibility)
- For EKS per-workload cost analysis:
  - **Container Insights** (`amazon-cloudwatch-observability`) enabled per cluster — off by default, and **it bills you**, mostly for fluent-bit log ingestion rather than metrics. It is the *only* source of Kubernetes utilization on AWS, so without it the right-sizing analysis cannot run at all
  - **Split cost allocation data** plus a CUR carrying `SPLIT_COST_ALLOCATION_DATA` and `RESOURCES` at `HOURLY` granularity — configured in the **payer** account
  - The six `aws:eks:*` cost allocation tags **activated** — they are inactive by default, and an inactive tag never becomes a CUR column
  - Read access to the CUR bucket — `s3:GetObject`, `s3:ListBucket`, `s3:GetBucketLocation` (`--cur-bucket`); cross-account also needs a bucket-policy grant
  - See [EKS Cost Analysis Prerequisites](aws/EKS_PREREQUISITES.md)

### For Azure Setup
- `az` CLI installed and signed in (`az login --tenant <tenant-id>`)
- `jq` command-line JSON processor installed
- Owner, User Access Administrator or Role Based Access Control Administrator on every subscription to monitor (custom-role creation needs Owner/UAA)
- Permission to create app registrations in the Entra ID tenant
- **For multi-subscription setups**: all subscriptions must be in the same Entra ID tenant

### For New Relic Setup
- Active New Relic account
- Account administrator access (to create users)
- New Relic account ID

### For Datadog Setup
- Active Datadog account
- Admin permissions to create service accounts and roles
- Access to Settings → Access Management

### For Coralogix Setup
- Active Coralogix account
- Permission to create a team-level API key (Data Flow → API Keys)
- Your Coralogix login URL (e.g. `https://yourteam.app.us2.coralogix.com`)

### For GitLab Setup
- Active GitLab account (GitLab.com or self-hosted)
- Permissions to create Personal Access Tokens
- Access to the repositories/projects you want to monitor
- `curl` and optionally `jq` installed

## Support

If you encounter any issues during onboarding:

1. Check the detailed README in each provider's directory
2. Review the script output for specific error messages
3. Ensure you have the necessary permissions in your cloud account
4. Contact Frugal support with any error messages

## Contributing

This repository is maintained by Frugal. If you find issues or have suggestions for improvements, please open an issue or submit a pull request.

## License

These onboarding scripts are provided under the MIT License to facilitate integration with Frugal's platform. See the [LICENSE](LICENSE) file for full details.