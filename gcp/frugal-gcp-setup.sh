#!/bin/bash

# Script to generate Google Cloud credentials with read-only access to various services
# Supports both service account key creation and service account impersonation
# Usage: ./frugal-gcp-credentials-simple.sh <service-account-name> <project-id> [options]

set -euo pipefail

# Frugal GCP source service account for impersonation will be passed as parameter
# Get this from the Frugal UI: Setup → GCP Integration → Copy the trusted service account

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Function to print colored output
print_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

# Function to display usage
show_usage() {
    echo "Usage: $0 <service-account-name> <project-id> [options]"
    echo ""
    echo "Options:"
    echo "  --impersonate <frugal-service-account>  Set up impersonation (recommended)"
    echo "  --additional-projects <project-ids>     Comma-separated list of additional project IDs"
    echo "  --skip-gke                               Skip the GKE cost-analysis prerequisite audit"
    echo "  --discover-gke-projects                  Find projects with GKE spend in the detailed billing"
    echo "                                           export (last 30 days) and grant roles there too"
    echo "                                           (without the flag, an interactive run asks first)"
    echo "  --billing-dataset <project.dataset>      BigQuery dataset holding the billing export, granted"
    echo "                                           read access (comma-separated for several). Without"
    echo "                                           it, the datasets of the billing tables found are used"
    echo "  --skip-bigquery-metadata                 Do not grant the Frugal BigQuery metadata reader role"
    echo "                                           (BigQuery job history, table and reservation metadata)"
    echo "  --undo                                   Remove service account and permissions"
    echo "  [key-file-path]                          Path for service account key (direct auth mode)"
    echo ""
    echo "Examples:"
    echo "  Single project with impersonation:"
    echo "    $0 readonly-monitor my-project --impersonate frugal-sa@project.iam.gserviceaccount.com"
    echo ""
    echo "  Multiple projects with impersonation:"
    echo "    $0 readonly-monitor my-project --impersonate frugal-sa@project.iam.gserviceaccount.com \\"
    echo "       --additional-projects 'project-2,project-3,project-4'"
    echo ""
    echo "  Also grant roles in every project with GKE spend in the billing export:"
    echo "    $0 readonly-monitor my-project --impersonate frugal-sa@project.iam.gserviceaccount.com \\"
    echo "       --discover-gke-projects"
    echo ""
    echo "  Name the billing-export dataset explicitly (for example, when it lives in another project):"
    echo "    $0 readonly-monitor my-project --impersonate frugal-sa@project.iam.gserviceaccount.com \\"
    echo "       --billing-dataset billing-project.billing_export"
    echo ""
    echo "  Direct authentication with key:"
    echo "    $0 readonly-monitor my-project /path/to/key.json"
    echo ""
    echo "  Undo (remove service account):"
    echo "    $0 readonly-monitor my-project --undo"
    echo ""
    echo "Get the Frugal service account from: Frugal UI → Setup → GCP Integration"
}

# Check if required arguments are provided
if [ $# -lt 2 ]; then
    print_error "Insufficient arguments"
    show_usage
    exit 1
fi

SERVICE_ACCOUNT_NAME="$1"
PROJECT_ID="$2"
SERVICE_ACCOUNT_EMAIL="${SERVICE_ACCOUNT_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

# Initialize variables
GCP_SOURCE_SA=""
ADDITIONAL_PROJECTS=()
UNDO_MODE=false
IMPERSONATE_MODE=false
KEY_FILE_PATH=""
SKIP_GKE=false
DISCOVER_GKE_PROJECTS=false
BILLING_DATASETS=()
SKIP_BIGQUERY_METADATA=false

# Parse arguments
shift 2  # Remove first two args (sa-name and project-id)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --undo)
            UNDO_MODE=true
            KEY_FILE_PATH="${SERVICE_ACCOUNT_NAME}-key.json"
            shift
            ;;
        --impersonate)
            IMPERSONATE_MODE=true
            GCP_SOURCE_SA="$2"
            if [[ -z "$GCP_SOURCE_SA" ]]; then
                print_error "Frugal service account required after --impersonate"
                print_error "Get this from the Frugal UI: Setup → GCP Integration"
                show_usage
                exit 1
            fi
            # Validate service account email format
            if [[ ! "$GCP_SOURCE_SA" =~ ^.+@.+\.iam\.gserviceaccount\.com$ ]]; then
                print_error "Invalid service account format: $GCP_SOURCE_SA"
                print_error "Expected format: name@project.iam.gserviceaccount.com"
                exit 1
            fi
            shift 2
            ;;
        --additional-projects)
            IFS=',' read -ra ADDITIONAL_PROJECTS <<< "$2"
            shift 2
            ;;
        --skip-gke)
            SKIP_GKE=true
            shift
            ;;
        --discover-gke-projects)
            DISCOVER_GKE_PROJECTS=true
            shift
            ;;
        --billing-dataset)
            if [[ -z "${2:-}" ]]; then
                print_error "A dataset is required after --billing-dataset (format: project.dataset)"
                exit 1
            fi
            IFS=',' read -ra BILLING_DATASETS <<< "$2"
            shift 2
            ;;
        --skip-bigquery-metadata)
            SKIP_BIGQUERY_METADATA=true
            shift
            ;;
        *)
            # Assume it's a key file path (direct auth mode)
            KEY_FILE_PATH="$1"
            shift
            ;;
    esac
done

# Set default key path if not specified and not in impersonate mode
if [[ "$IMPERSONATE_MODE" = false ]] && [[ -z "$KEY_FILE_PATH" ]]; then
    KEY_FILE_PATH="${SERVICE_ACCOUNT_NAME}-key.json"
fi

# Define read-only roles for various services with descriptions
# Format: "role|description"
READONLY_ROLES_WITH_DESC=(
    # Logging
    "roles/logging.viewer|View logs and log-based metrics"
    
    # Monitoring/Metrics
    "roles/monitoring.viewer|View metrics, dashboards, and alerting policies"
    
    # Cloud Storage - custom role, see STORAGE_ROLE_PERMISSIONS
    "projects/${PROJECT_ID}/roles/storage.metadata.reader|Bucket and object metadata, bucket policies; no contents"

    # BigQuery is not in this list: roles/bigquery.jobUser is granted in the primary
    # project only, the metadata reader role per project (unless skipped), and billing
    # access on the billing-export dataset only. See grant_roles_to_project and
    # grant_billing_dataset_access.

    # Cloud Spanner
    "roles/spanner.viewer|View Spanner instances, databases, and schemas (no data)"
    
    # Pub/Sub
    "roles/pubsub.viewer|View topics, subscriptions, and snapshots (no messages)"

    # Kubernetes Engine
    "roles/container.viewer|View GKE clusters, node pools, and Kubernetes resources"

    # Per-service viewer roles in place of the basic roles/viewer, which also reads data:
    # Firestore/Datastore entities, Bigtable rows, AlloyDB and Cloud SQL read-only SQL,
    # and, through the default access of new buckets and datasets, object contents and
    # table rows. None of the roles below can read that data. roles/artifactregistry.reader
    # can pull images and packages: image provenance reads manifests and configs.
    "roles/browser|View projects and their folder hierarchy"
    "roles/cloudsql.viewer|View Cloud SQL instances and their settings"
    "roles/recommender.viewer|View rightsizing, idle-resource and commitment recommendations"
    "roles/run.viewer|View Cloud Run services"
    "roles/cloudfunctions.viewer|View Cloud Functions"
    "roles/compute.viewer|View Compute Engine instances, disks and load balancers"
    "roles/artifactregistry.reader|View and pull container images (image provenance)"

    # Custom role, see RESOURCE_ROLE_PERMISSIONS
    "projects/${PROJECT_ID}/roles/frugalResourceReader|AlloyDB clusters and instances, recommendation costs"
)

# Earlier versions of this script granted the basic roles/viewer. A re-run removes it once
# every role above is bound in that project (see migrate_project_legacy_bindings).
LEGACY_VIEWER_ROLE="roles/viewer"

# Custom roles. Each is kept in sync on every run: an existing role whose permissions
# differ is updated in place, so re-running the script upgrades an older setup.
#
# storage.objects.get is deliberately absent: it reads object contents, not just
# metadata. Object listings (storage.objects.list) carry the per-object metadata Frugal
# reads. storage.buckets.getIamPolicy reads a bucket's access policy, to detect public
# buckets.
STORAGE_ROLE_NAME="storage.metadata.reader"
STORAGE_ROLE_TITLE="Storage Metadata Reader"
STORAGE_ROLE_DESCRIPTION="List buckets and objects and read bucket settings and access policies, without object contents"
STORAGE_ROLE_PERMISSIONS="storage.buckets.get,storage.buckets.list,storage.buckets.getIamPolicy,storage.objects.list"

# Read-only BigQuery metadata: job history, dataset/table/routine metadata,
# reservations, commitments, assignments, BI Engine and Data Transfer configs. No
# table data. roles/bigquery.resourceViewer does not replace it: it lacks
# datasets.get, tables.list, tables.get and transfers.get.
BIGQUERY_METADATA_ROLE_NAME="frugalBigQueryMetadataReader"
BIGQUERY_METADATA_ROLE_TITLE="Frugal BigQuery metadata reader"
BIGQUERY_METADATA_ROLE_DESCRIPTION="Read BigQuery job history and dataset, table, routine, reservation and transfer metadata, without table data"
BIGQUERY_METADATA_ROLE_PERMISSIONS="bigquery.jobs.listAll,bigquery.datasets.get,bigquery.tables.list,bigquery.tables.get,bigquery.routines.list,bigquery.routines.get,bigquery.reservations.list,bigquery.capacityCommitments.list,bigquery.reservationAssignments.list,bigquery.bireservations.get,bigquery.transfers.get"

# Read-only permissions with no data-free predefined role: roles/alloydb.viewer also
# carries alloydb.instances.executeSqlReadOnly, and billing.resourceCosts.get (the cost
# figures on recommendations) is in no viewer role except roles/viewer.
RESOURCE_ROLE_NAME="frugalResourceReader"
RESOURCE_ROLE_TITLE="Frugal resource reader"
RESOURCE_ROLE_DESCRIPTION="List AlloyDB clusters and instances and read recommendation cost figures, without database contents"
RESOURCE_ROLE_PERMISSIONS="alloydb.clusters.list,alloydb.instances.list,billing.resourceCosts.get"

BIGQUERY_JOB_USER_ROLE="roles/bigquery.jobUser"
BIGQUERY_DATA_VIEWER_ROLE="roles/bigquery.dataViewer"
# Project-wide BigQuery bindings granted by earlier versions of this script. A re-run
# removes them once their replacement is in place (see migrate_project_legacy_bindings).
LEGACY_BIGQUERY_METADATA_ROLES=("roles/bigquery.metadataViewer" "roles/bigquery.resourceViewer")

# Extract just the role names for easy access
READONLY_ROLES=()
for role_desc in "${READONLY_ROLES_WITH_DESC[@]}"; do
    READONLY_ROLES+=("${role_desc%%|*}")
done

# Function to check if gcloud is installed
check_gcloud() {
    if ! command -v gcloud &> /dev/null; then
        print_error "gcloud CLI is not installed. Please install it first:"
        echo "  https://cloud.google.com/sdk/docs/install"
        exit 1
    fi
    # Custom-role sync and the dataset-level billing grant and revoke all parse JSON;
    # without jq they would silently do nothing.
    if ! command -v jq &> /dev/null; then
        print_error "jq is not installed. Please install it first:"
        echo "  brew install jq (macOS) or apt-get install jq (Linux)"
        exit 1
    fi
}

# Function to check if user is authenticated
check_auth() {
    if ! gcloud auth list --filter=status:ACTIVE --format="value(account)" | grep -q .; then
        print_error "No active gcloud authentication found. Please run:"
        echo "  gcloud auth login"
        exit 1
    fi
}

# Function to set the project
set_project() {
    print_info "Setting project to ${PROJECT_ID}..."
    if ! gcloud config set project "${PROJECT_ID}" 2>/dev/null; then
        print_error "Failed to set project. Make sure the project ID is correct."
        exit 1
    fi
}

# Enables one API, in the ACTIVE project or the one given. Returns non-zero if it could
# not be enabled; the caller decides whether that is fatal.
enable_api() {
    local api="$1"
    local target_project="${2:-}"
    local project_args=()
    local where=""
    if [ -n "${target_project}" ]; then
        project_args=(--project="${target_project}")
        where=" in ${target_project}"
    fi

    # Check if API is enabled. (Guarded: bash 3.2 with set -u treats an empty array as unbound.)
    if gcloud services list --enabled ${project_args[@]+"${project_args[@]}"} --filter="config.name:${api}" --format="value(config.name)" 2>/dev/null | grep -q "${api}"; then
        print_info "API ${api} is already enabled${where}"
        return 0
    fi

    print_info "Enabling API ${api}${where}..."
    if ! gcloud services enable "${api}" ${project_args[@]+"${project_args[@]}"}; then
        return 1
    fi
    print_info "API ${api} enabled successfully${where}"
    # Wait a bit for the API to be fully enabled
    sleep 5
}

# Function to check and enable required APIs
check_and_enable_apis() {
    local required_apis=("iam.googleapis.com" "cloudbilling.googleapis.com" "cloudresourcemanager.googleapis.com" "aiplatform.googleapis.com" "sqladmin.googleapis.com" "alloydb.googleapis.com")

    # container.googleapis.com is what lets the audit enumerate GKE clusters at all -
    # without it the audit would report "no GKE here" on an estate full of clusters.
    # monitoring.googleapis.com is what Frugal reads workload utilization through.
    #
    # BEST-EFFORT, never required. An org policy that blocks the Container API, or a
    # missing serviceusage permission on it, must not abort onboarding for a customer
    # who may not even run GKE: the whole point of the GKE work is that it degrades
    # rather than fails, and the audit already treats a disabled Container API as the
    # legitimate verdict "no GKE here". Losing these costs the Kubernetes findings,
    # not the service account.
    #
    # Both are needed in EVERY project that hosts clusters, but this function only
    # acts on the active project (no --project below), so for --additional-projects
    # they must be enabled manually - see gcp/README.md.
    local gke_apis=()
    if [ "${SKIP_GKE}" != true ]; then
        gke_apis=("container.googleapis.com" "monitoring.googleapis.com")
    fi

    print_info "Checking required APIs..."

    local api
    for api in "${required_apis[@]}"; do
        if ! enable_api "${api}"; then
            print_error "Failed to enable API ${api}"
            print_info "You may need to enable this API manually:"
            echo "  gcloud services enable ${api}"
            exit 1
        fi
    done

    # Guarded: bash 3.2 with `set -u` treats "${empty_array[@]}" as an unbound variable.
    if [ ${#gke_apis[@]} -gt 0 ]; then
        for api in "${gke_apis[@]}"; do
            if ! enable_api "${api}"; then
                print_warning "Could not enable API ${api} - continuing without it"
                print_info "Frugal's Kubernetes cost analysis needs it. To enable it later:"
                echo "  gcloud services enable ${api}"
                print_info "If you do not run GKE, re-run with --skip-gke to stop checking for it."
            fi
        done
    fi

    # The Recommender and BigQuery APIs, best-effort like the GKE APIs: losing one costs
    # those findings, not the onboarding. The primary project is done here; additional and
    # discovered projects are done by grant_roles_to_project, after the plan is confirmed.
    enable_best_effort_apis "${PROJECT_ID}" true
}

# The best-effort APIs Frugal reads through, enabled in every configured project:
#   recommender.googleapis.com          GCP rightsizing, idle-resource and commitment
#                                       recommendations (including Cloud SQL and AlloyDB)
#   bigquery.googleapis.com             BigQuery jobs (billing and metadata queries run in
#                                       the primary project) and metadata reads
#   bigquerydatatransfer.googleapis.com BigQuery scheduled queries (bigquery.transfers.get)
# The BigQuery APIs follow the metadata reader role: skipped with --skip-bigquery-metadata,
# except bigquery.googleapis.com in the primary project, which the billing queries need.
# GKE's container and monitoring APIs are handled separately (primary project only).
best_effort_apis_for() {
    local is_primary="$1"
    echo "recommender.googleapis.com"
    if [ "${is_primary}" = true ] || [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
        echo "bigquery.googleapis.com"
    fi
    if [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
        echo "bigquerydatatransfer.googleapis.com"
    fi
}

# Enables the best-effort APIs in one project. Never fails: a blocked API (org policy, no
# serviceusage permission) is reported with the command to run, and setup carries on.
enable_best_effort_apis() {
    local target_project="$1"
    local is_primary="${2:-false}"
    local api
    # Always name the project: CLOUDSDK_CORE_PROJECT overrides the configured default.
    while IFS= read -r api; do
        [ -z "${api}" ] && continue
        if ! enable_api "${api}" "${target_project}"; then
            print_warning "Could not enable API ${api} in ${target_project} - continuing without it"
            print_info "Frugal reads $(describe_best_effort_api "${api}") through it. To enable it later:"
            echo "  gcloud services enable ${api} --project=${target_project}"
        fi
    done <<< "$(best_effort_apis_for "${is_primary}")"
}

describe_best_effort_api() {
    case "$1" in
        recommender.googleapis.com) echo "GCP rightsizing, idle-resource and commitment recommendations" ;;
        bigquery.googleapis.com) echo "BigQuery billing data, job history and table metadata" ;;
        bigquerydatatransfer.googleapis.com) echo "BigQuery scheduled queries" ;;
        *) echo "data" ;;
    esac
}

# Global variable to store found billing tables
FOUND_BILLING_TABLES=()

# The two billing export families, classified separately. Only the detailed export
# carries the GKE Cost Allocation namespace/workload labels, so a substring match on
# "billing_export" cannot tell a usable export from an unusable one.
# The detailed prefix must always be tested BEFORE the standard one.
DETAILED_BILLING_EXPORT_PREFIX="gcp_billing_export_resource_v1_"
STANDARD_BILLING_EXPORT_PREFIX="gcp_billing_export_v1_"
FOUND_DETAILED_BILLING_TABLES=()
FOUND_STANDARD_BILLING_TABLES=()
# True once check_billing_export actually searched for tables; it returns early (API off,
# no billing account, no permission to describe it), and then empty arrays mean "not
# looked", not "no export".
BILLING_EXPORT_SEARCHED=false

# Classifies a BigQuery table id as detailed / standard / other / none.
classify_billing_table() {
    local table_lower="$1"

    case "${table_lower}" in
        "${DETAILED_BILLING_EXPORT_PREFIX}"*)
            echo "detailed"
            ;;
        "${STANDARD_BILLING_EXPORT_PREFIX}"*)
            echo "standard"
            ;;
        *billing_export*)
            echo "other"
            ;;
        *billing*export*|*export*billing*)
            echo "other"
            ;;
        *)
            echo "none"
            ;;
    esac
}

# Shown whenever no DETAILED export was found - whether the customer has a standard
# export, an unrecognised one, or none at all. Keep this wording in sync with the skip
# reason Frugal reports for the same condition.
print_detailed_export_required_warning() {
    print_warning "GCP detailed billing export is not enabled."
    echo "  GKE per-workload cost attribution requires the detailed usage cost export"
    echo "  (${DETAILED_BILLING_EXPORT_PREFIX}*), which carries the GKE Cost Allocation"
    echo "  namespace/workload labels. The standard export"
    echo "  (${STANDARD_BILLING_EXPORT_PREFIX}*) does not."
    echo "  Enable it at: GCP Console -> Billing -> Billing export -> Detailed usage cost."
    echo
    echo "  Until it is enabled, Frugal sees no per-workload Kubernetes cost rows at all,"
    echo "  which is indistinguishable from running no clusters. There is no gcloud"
    echo "  command for this; the billing export is configured in the Console only."
}

BQ_LIST_MAX=100000   # upper bound for bq ls listings (datasets per project, tables per dataset)

# Function to search for billing tables in a specific project
search_billing_tables_in_project() {
    local target_project="$1"
    local found_tables=()

    # Check if BigQuery API is enabled in this project
    if ! gcloud services list --enabled --project="${target_project}" --filter="config.name:bigquery.googleapis.com" --format="value(config.name)" 2>/dev/null | grep -q "bigquery.googleapis.com"; then
        print_info "  BigQuery API is not enabled in project ${target_project}"
        return
    fi

    print_info "  Searching for billing export tables in project ${target_project}..."

    # Try to list all datasets in the project
    # bq ls returns 50 entries unless told otherwise; a missed export would let the
    # migration remove the project-wide binding it still needs.
    local all_datasets=""
    if command -v bq &>/dev/null; then
        all_datasets=$(bq ls --max_results="${BQ_LIST_MAX}" --project_id="${target_project}" --format=json 2>/dev/null | jq -r '.[].datasetReference.datasetId' 2>/dev/null || echo "")
    else
        all_datasets=$(gcloud alpha bq datasets list --project="${target_project}" --format="value(datasetReference.datasetId)" 2>/dev/null || echo "")
    fi

    if [ -z "${all_datasets}" ]; then
        print_info "    No datasets found in project ${target_project}"
        return
    fi

    # Check each dataset for billing tables
    while IFS= read -r dataset; do
        [ -z "${dataset}" ] && continue

        # Try to list tables in the dataset
        local tables=""
        if command -v bq &>/dev/null; then
            tables=$(bq ls --max_results="${BQ_LIST_MAX}" --project_id="${target_project}" --dataset_id="${dataset}" --format=json 2>/dev/null | jq -r '.[].tableReference.tableId' 2>/dev/null || echo "")
        else
            tables=$(gcloud alpha bq tables list --project="${target_project}" --dataset="${dataset}" --format="value(tableReference.tableId)" 2>/dev/null || echo "")
        fi

        [ -z "${tables}" ] && continue

        # Check for billing export tables
        while IFS= read -r table; do
            [ -z "${table}" ] && continue
            local table_lower=$(echo "${table}" | tr '[:upper:]' '[:lower:]')

            # Classify by prefix rather than by substring: the two export families are
            # not interchangeable, and printing them as equally valid is what leads a
            # customer to paste a standard export into Frugal and get silent zeros.
            local export_kind=$(classify_billing_table "${table_lower}")

            if [ "${export_kind}" != "none" ]; then
                local full_table_name="${target_project}.${dataset}.${table}"
                found_tables+=("${full_table_name}")

                local export_label="Unrecognised billing export naming pattern"
                case "${export_kind}" in
                    detailed)
                        export_label="Detailed usage cost (required for GKE per-workload cost)"
                        FOUND_DETAILED_BILLING_TABLES+=("${full_table_name}")
                        ;;
                    standard)
                        export_label="Standard usage cost (no GKE Cost Allocation labels)"
                        FOUND_STANDARD_BILLING_TABLES+=("${full_table_name}")
                        ;;
                esac

                echo
                print_info "    Found BigQuery billing export table:"
                echo "      Full table name: ${full_table_name}"
                echo "      Project: ${target_project}"
                echo "      Dataset: ${dataset}"
                echo "      Table: ${table}"
                echo "      Export type: ${export_label}"

                # Check if table name contains a billing account ID
                if [[ "${table}" =~ [0-9A-F]{6}_[0-9A-F]{6}_[0-9A-F]{6} ]]; then
                    echo "      Billing Account ID in table name: ${BASH_REMATCH[0]}"
                fi

                # Add to global array
                FOUND_BILLING_TABLES+=("${full_table_name}")
            fi
        done <<< "${tables}"
    done <<< "${all_datasets}"

    if [ ${#found_tables[@]} -eq 0 ]; then
        print_info "    No billing export tables found in project ${target_project}"
    fi
}

# Function to check BigQuery billing export
check_billing_export() {
    print_info "Checking BigQuery billing export configuration..."

    # The billing account only gives the console link below. Searching for the export
    # tables needs BigQuery alone, and the dataset-level billing grant depends on that
    # search, so a failed lookup (API off, no permission, or a transient error) is
    # reported and the search runs anyway.
    local billing_account="" billing_account_id=""
    if gcloud services list --enabled --filter="config.name:cloudbilling.googleapis.com" --format="value(config.name)" 2>/dev/null | grep -q "cloudbilling.googleapis.com"; then
        billing_account=$(gcloud billing projects describe "${PROJECT_ID}" --format="value(billingAccountName)" 2>/dev/null || echo "")
        if [ -z "${billing_account}" ]; then
            # One retry: this lookup has been seen to fail transiently.
            sleep 3
            billing_account=$(gcloud billing projects describe "${PROJECT_ID}" --format="value(billingAccountName)" 2>/dev/null || echo "")
        fi
    else
        print_warning "Cloud Billing API is not enabled; searching for billing export tables anyway."
    fi

    if [ -n "${billing_account}" ]; then
        billing_account_id="${billing_account##*/}"
        print_info "Found billing account: ${billing_account_id}"
        echo
        echo "To check BigQuery billing export configuration:"
        echo "  Visit: https://console.cloud.google.com/billing/${billing_account_id}/export"
        echo
    else
        print_warning "Could not read the billing account for ${PROJECT_ID} (none linked, or no permission); searching for billing export tables anyway."
    fi

    # Reset global arrays
    FOUND_BILLING_TABLES=()
    FOUND_DETAILED_BILLING_TABLES=()
    FOUND_STANDARD_BILLING_TABLES=()
    BILLING_EXPORT_SEARCHED=true

    # Search in primary project
    search_billing_tables_in_project "${PROJECT_ID}"

    # Search in additional projects
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        for additional_project in "${ADDITIONAL_PROJECTS[@]}"; do
            search_billing_tables_in_project "${additional_project}"
        done
    fi

    # Summary
    echo
    if [ ${#FOUND_BILLING_TABLES[@]} -gt 0 ]; then
        print_info "Summary: Found ${#FOUND_BILLING_TABLES[@]} billing export table(s) across all projects"

        # Report both families when both exist - customers commonly add the detailed
        # export later without removing the standard one, and the standard export's
        # presence must never mask the verdict.
        if [ ${#FOUND_DETAILED_BILLING_TABLES[@]} -gt 0 ]; then
            echo
            print_info "Detailed usage cost export found (${#FOUND_DETAILED_BILLING_TABLES[@]}):"
            for detailed_table in "${FOUND_DETAILED_BILLING_TABLES[@]}"; do
                echo "  ${detailed_table}"
            done
        fi
        if [ ${#FOUND_STANDARD_BILLING_TABLES[@]} -gt 0 ]; then
            echo
            print_info "Standard usage cost export found (${#FOUND_STANDARD_BILLING_TABLES[@]}):"
            for standard_table in "${FOUND_STANDARD_BILLING_TABLES[@]}"; do
                echo "  ${standard_table}"
            done
        fi
        # Warn whenever no DETAILED export was found, not just when a standard one was.
        # Tables that classify as "other" (a renamed or non-standard export) land in
        # FOUND_BILLING_TABLES but in neither family, and would otherwise produce a
        # reassuring "found N table(s)" with no verdict at all - the silent-zeros
        # outcome this classification was added to prevent.
        if [ ${#FOUND_DETAILED_BILLING_TABLES[@]} -eq 0 ]; then
            echo
            print_detailed_export_required_warning
        fi
    else
        print_info "No billing export tables found in any configured project."
        echo "Billing exports might be configured in a different project."
        echo "Check the billing export configuration at:"
        echo "  https://console.cloud.google.com/billing/${billing_account_id:-<billing-account-id>}/export"
        echo
        print_detailed_export_required_warning
    fi
}

# BigQuery billing access is granted on the billing-export dataset only, never project
# wide. These track what this run put (or found) in place.
BILLING_DATASETS_WITH_ACCESS=()       # project.dataset refs the service account can read
BILLING_DATASETS_WITHOUT_ACCESS=()    # chosen or found, but not granted (failed, declined, ambiguous)
BIGQUERY_METADATA_BOUND_PROJECTS=()   # projects where the metadata reader role is bound
VIEWER_REPLACED_PROJECTS=()           # projects where every role in READONLY_ROLES is bound
BILLING_REVOKE_INCOMPLETE=()          # undo: datasets whose access could not be checked or revoked
BILLING_REVOKE_UNCHECKED=false        # undo: bq missing, so no dataset access was checked

# project.dataset, optionally with a legacy "example.com:" project prefix.
BQ_DATASET_RE='^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]\.[A-Za-z0-9_]+$'

# Rejects a malformed --billing-dataset before anything is changed. The value is spliced
# into SQL, so it must match the pattern exactly.
validate_billing_datasets() {
    [[ ${#BILLING_DATASETS[@]} -eq 0 ]] && return 0
    local ref
    for ref in "${BILLING_DATASETS[@]}"; do
        if [[ ! "${ref}" =~ ${BQ_DATASET_RE} ]]; then
            print_error "Invalid --billing-dataset value: '${ref}' (expected <project>.<dataset>, e.g. my-billing-project.billing_export)"
            exit 1
        fi
    done
}

# Prints the GRANT statement for one dataset, for a person to run by hand.
print_billing_grant_command() {
    local dataset_ref="$1"
    local project="${dataset_ref%.*}"
    echo "  bq --project_id=${project} query --nouse_legacy_sql \\"
    echo "    'GRANT \`${BIGQUERY_DATA_VIEWER_ROLE}\` ON SCHEMA \`${dataset_ref}\` TO \"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\"'"
}

# True when the dataset's access list already gives the service account read access.
# Reads the list as the person running the script.
billing_dataset_has_access() {
    local project="$1" dataset="$2" dataset_json="$3"
    jq -e --arg sa "${SERVICE_ACCOUNT_EMAIL}" --arg member "serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        '[.access[]? | select((.userByEmail == $sa or .iamMember == $member)
                              and (.role == "READER" or .role == "roles/bigquery.dataViewer"
                                   or .role == "WRITER" or .role == "roles/bigquery.dataEditor"
                                   or .role == "OWNER" or .role == "roles/bigquery.dataOwner"))]
         | length > 0' <<< "${dataset_json}" >/dev/null 2>&1
}

# Grants roles/bigquery.dataViewer on one dataset. Returns 0 when access is in place.
#
# Uses the GRANT statement: dataset-level IAM through `bq add-iam-policy-binding
# --dataset` needs allowlisting, and gcloud has no dataset IAM command. The statement
# runs as a query job in the dataset's project and location, so the person running this
# needs bigquery.jobs.create there as well as permission to change the dataset's access.
grant_billing_dataset() {
    local dataset_ref="$1"
    local project="${dataset_ref%.*}"
    local dataset="${dataset_ref##*.}"

    local dataset_json
    if ! dataset_json=$(bq --project_id="${project}" show --format=json "${dataset}" 2>/dev/null); then
        print_error "  Cannot read dataset ${dataset_ref} (it may not exist, or your account cannot view it)"
        return 1
    fi
    if billing_dataset_has_access "${project}" "${dataset}" "${dataset_json}"; then
        print_info "  ✓ ${dataset_ref} (read access already granted)"
        return 0
    fi

    local location
    location=$(jq -r '.location // empty' <<< "${dataset_json}")
    print_info "  + Granting BigQuery Data Viewer on dataset ${dataset_ref}..."
    local sql="GRANT \`${BIGQUERY_DATA_VIEWER_ROLE}\` ON SCHEMA \`${dataset_ref}\` TO \"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\""
    local err_file
    err_file=$(mktemp "${TMPDIR:-/tmp}/frugal-bq-grant.XXXXXX" 2>/dev/null) || err_file=""
    if bq --quiet --synchronous_mode=true --project_id="${project}" ${location:+--location="${location}"} query \
        --nouse_legacy_sql "${sql}" >/dev/null 2>"${err_file:-/dev/null}"; then
        [ -n "${err_file}" ] && rm -f "${err_file}"
        print_info "  Granted"
        return 0
    fi
    print_error "  ✗ Failed to grant read access on ${dataset_ref}"
    if [ -n "${err_file}" ]; then
        sed 's/^/    /' "${err_file}" | head -5
        rm -f "${err_file}"
    fi
    return 1
}

# Grants read access on the billing-export dataset(s). Runs after check_billing_export.
#
# Which datasets: those named with --billing-dataset, else the datasets holding the
# detailed or standard export tables found. Tables with an unrecognised name are listed
# by check_billing_export but never granted automatically.
#
# At a terminal each discovered dataset is confirmed. Without one, a single discovered
# dataset is granted, and several are not: guessing would widen access. Nothing here
# aborts setup.
grant_billing_dataset_access() {
    echo
    print_info "=== BigQuery billing access ==="

    local candidates=() explicit=false ref table seen known
    if [[ ${#BILLING_DATASETS[@]} -gt 0 ]]; then
        explicit=true
        for ref in "${BILLING_DATASETS[@]}"; do
            [ -n "${ref}" ] && candidates+=("${ref}")
        done
        # Export datasets found but not named are left ungranted, so the migration keeps
        # the project-wide dataViewer binding in their project instead of cutting off
        # billing reads there.
        local found_unnamed=()
        if [[ ${#FOUND_DETAILED_BILLING_TABLES[@]} -gt 0 ]]; then
            found_unnamed+=("${FOUND_DETAILED_BILLING_TABLES[@]}")
        fi
        if [[ ${#FOUND_STANDARD_BILLING_TABLES[@]} -gt 0 ]]; then
            found_unnamed+=("${FOUND_STANDARD_BILLING_TABLES[@]}")
        fi
        if [[ ${#found_unnamed[@]} -gt 0 ]]; then
            for table in "${found_unnamed[@]}"; do
                ref="${table%.*}"
                known=false
                if [[ ${#candidates[@]} -gt 0 ]]; then
                    for seen in "${candidates[@]}"; do
                        [ "${seen}" = "${ref}" ] && known=true
                    done
                fi
                if [[ ${#BILLING_DATASETS_WITHOUT_ACCESS[@]} -gt 0 ]]; then
                    for seen in "${BILLING_DATASETS_WITHOUT_ACCESS[@]}"; do
                        [ "${seen}" = "${ref}" ] && known=true
                    done
                fi
                if [ "${known}" = false ]; then
                    print_warning "Billing export dataset ${ref} was found but not named with --billing-dataset; not granting it."
                    BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
                fi
            done
        fi
    else
        local found=()
        if [[ ${#FOUND_DETAILED_BILLING_TABLES[@]} -gt 0 ]]; then
            found+=("${FOUND_DETAILED_BILLING_TABLES[@]}")
        fi
        if [[ ${#FOUND_STANDARD_BILLING_TABLES[@]} -gt 0 ]]; then
            found+=("${FOUND_STANDARD_BILLING_TABLES[@]}")
        fi
        if [[ ${#found[@]} -gt 0 ]]; then
            for table in "${found[@]}"; do
                ref="${table%.*}"
                known=false
                if [[ ${#candidates[@]} -gt 0 ]]; then
                    for seen in "${candidates[@]}"; do
                        [ "${seen}" = "${ref}" ] && known=true
                    done
                fi
                [ "${known}" = false ] && candidates+=("${ref}")
            done
        fi
    fi

    if [[ ${#candidates[@]} -eq 0 ]]; then
        print_warning "No billing-export dataset was found, so no billing access was granted."
        echo "  Frugal cannot read your billing data until the service account can read the"
        echo "  billing-export dataset. Re-run with --billing-dataset <project>.<dataset>, or run:"
        print_billing_grant_command "<billing-project>.<billing_dataset>"
        return 0
    fi

    if ! command -v bq &>/dev/null; then
        print_warning "The bq CLI is not installed, so billing access cannot be granted from here."
        echo "  Run, for each billing-export dataset:"
        for ref in "${candidates[@]}"; do
            print_billing_grant_command "${ref}"
            BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
        done
        return 0
    fi

    local interactive=false
    [ -t 0 ] && interactive=true

    if [ "${explicit}" = false ] && [ "${interactive}" = false ] && [[ ${#candidates[@]} -gt 1 ]]; then
        print_warning "Billing export tables were found in ${#candidates[@]} datasets; not choosing between them without a terminal."
        echo "  Re-run with --billing-dataset <project>.<dataset>, or run for each dataset Frugal should read:"
        for ref in "${candidates[@]}"; do
            print_billing_grant_command "${ref}"
            BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
        done
        return 0
    fi

    echo "Frugal reads the billing export with BigQuery Data Viewer on its dataset only;"
    echo "no other dataset's tables are readable."
    for ref in "${candidates[@]}"; do
        if [[ ! "${ref}" =~ ${BQ_DATASET_RE} ]]; then
            print_warning "  Not a valid <project>.<dataset> reference, skipping: ${ref}"
            BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
            continue
        fi
        if [ "${explicit}" = false ] && [ "${interactive}" = true ]; then
            # A full line, so a typed "no" cannot leave keystrokes for the next prompt.
            # Enter or y/yes grants; EOF or any other answer declines.
            local answer="" answered=true
            read -r -p "Grant ${SERVICE_ACCOUNT_EMAIL} read access to billing dataset ${ref}? (Y/n): " answer || answered=false
            [ "${answered}" = false ] && echo
            if [ "${answered}" = false ] || [[ ! "${answer}" =~ ^([Yy]|[Yy][Ee][Ss])?$ ]]; then
                print_info "  Skipped ${ref}"
                BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
                continue
            fi
        fi
        if grant_billing_dataset "${ref}"; then
            BILLING_DATASETS_WITH_ACCESS+=("${ref}")
        else
            BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
            echo "  Ask someone who can change the dataset's access (for example BigQuery Data Owner"
            echo "  or BigQuery Admin on it) to run:"
            print_billing_grant_command "${ref}"
        fi
    done
}

# Removes, in one project, the bindings earlier versions of this script granted, once
# their replacements are in place. Never removes access Frugal still depends on:
#   - roles/viewer only where every role in READONLY_ROLES was bound by this run
#   - roles/bigquery.dataViewer only once some billing dataset is readable at dataset level
#     and no billing dataset in this project was left without a dataset-level grant
#   - metadataViewer / resourceViewer only where the metadata reader role is bound
# roles/bigquery.jobUser in an additional project is left alone: jobs run in the primary
# project, so it grants nothing Frugal uses there.
migrate_project_legacy_bindings() {
    local target_project="$1"
    local current_roles
    current_roles=$(gcloud projects get-iam-policy "${target_project}" \
        --flatten="bindings[].members" \
        --filter="bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        --format="value(bindings.role)" 2>/dev/null || echo "")

    local to_remove=() role p metadata_bound=false
    if echo "${current_roles}" | grep -qxF "${BIGQUERY_DATA_VIEWER_ROLE}"; then
        # The project-wide binding is what reads any billing dataset in this project
        # whose dataset-level grant failed or was declined, so it stays while one exists.
        local ungranted_here=""
        if [[ ${#BILLING_DATASETS_WITHOUT_ACCESS[@]} -gt 0 ]]; then
            for p in "${BILLING_DATASETS_WITHOUT_ACCESS[@]}"; do
                if [ "${p%.*}" = "${target_project}" ]; then
                    ungranted_here="${p}"
                fi
            done
        fi
        if [ -n "${ungranted_here}" ]; then
            print_warning "  ${target_project}: keeping the project-wide ${BIGQUERY_DATA_VIEWER_ROLE} binding,"
            echo "    because billing dataset ${ungranted_here} is not readable at dataset level (Frugal"
            echo "    would lose billing access). After granting it, remove the project-wide binding with:"
            echo "    gcloud projects remove-iam-policy-binding ${target_project} --member=\"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\" --role=${BIGQUERY_DATA_VIEWER_ROLE}"
        elif [[ ${#BILLING_DATASETS_WITH_ACCESS[@]} -gt 0 ]]; then
            to_remove+=("${BIGQUERY_DATA_VIEWER_ROLE}")
        else
            print_warning "  ${target_project}: keeping the project-wide ${BIGQUERY_DATA_VIEWER_ROLE} binding,"
            echo "    because no billing dataset is readable at dataset level yet (Frugal would lose"
            echo "    billing access). After granting it, remove the project-wide binding with:"
            echo "    gcloud projects remove-iam-policy-binding ${target_project} --member=\"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\" --role=${BIGQUERY_DATA_VIEWER_ROLE}"
        fi
    fi

    if echo "${current_roles}" | grep -qxF "${LEGACY_VIEWER_ROLE}"; then
        local viewer_replaced=false
        if [[ ${#VIEWER_REPLACED_PROJECTS[@]} -gt 0 ]]; then
            for p in "${VIEWER_REPLACED_PROJECTS[@]}"; do
                [ "${p}" = "${target_project}" ] && viewer_replaced=true
            done
        fi
        if [ "${viewer_replaced}" = true ]; then
            to_remove+=("${LEGACY_VIEWER_ROLE}")
        else
            print_warning "  ${target_project}: keeping ${LEGACY_VIEWER_ROLE}, because not every replacement"
            echo "    role was granted here (see above). Re-run once they are, or remove it with:"
            echo "    gcloud projects remove-iam-policy-binding ${target_project} --member=\"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\" --role=${LEGACY_VIEWER_ROLE}"
        fi
    fi

    if [[ ${#BIGQUERY_METADATA_BOUND_PROJECTS[@]} -gt 0 ]]; then
        for p in "${BIGQUERY_METADATA_BOUND_PROJECTS[@]}"; do
            [ "${p}" = "${target_project}" ] && metadata_bound=true
        done
    fi
    for role in "${LEGACY_BIGQUERY_METADATA_ROLES[@]}"; do
        if echo "${current_roles}" | grep -qxF "${role}"; then
            if [ "${metadata_bound}" = true ]; then
                to_remove+=("${role}")
            else
                print_info "  ${target_project}: keeping ${role} (the BigQuery metadata reader role is not bound here)"
            fi
        fi
    done

    if [[ ${#to_remove[@]} -eq 0 ]]; then
        return 0
    fi
    for role in "${to_remove[@]}"; do
        print_info "  - Removing project-wide ${role} from ${target_project} (replaced; see above)"
        if ! gcloud projects remove-iam-policy-binding "${target_project}" \
            --member="serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
            --role="${role}" \
            --condition=None \
            --quiet &>/dev/null; then
            print_warning "  Failed to remove ${role} from ${target_project}; remove it with:"
            echo "    gcloud projects remove-iam-policy-binding ${target_project} --member=\"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\" --role=${role}"
        fi
    done
}

# Runs the migration in the primary and every additional project.
migrate_legacy_bindings() {
    echo
    print_info "Checking for bindings from earlier setups (roles/viewer, project-wide BigQuery roles)..."
    migrate_project_legacy_bindings "${PROJECT_ID}"
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        local p
        for p in "${ADDITIONAL_PROJECTS[@]}"; do
            migrate_project_legacy_bindings "${p}"
        done
    fi
}

# Creates a project-level custom role, or brings an existing one to exactly the given
# permissions. Returns non-zero if the role could not be created or updated.
#
# A role whose permissions differ is updated in place, so a re-run upgrades a role made
# by an earlier version of this script (for example, removing storage.objects.get from
# storage.metadata.reader). A role deleted in the last 7 days still exists in a deleted
# state and blocks `create`, so it is undeleted first.
ensure_custom_role() {
    local target_project="$1"
    local role_name="$2"
    local title="$3"
    local description="$4"
    local permissions="$5"

    local role_json err=""
    if ! role_json=$(gcloud iam roles describe "${role_name}" --project="${target_project}" --format=json 2>/dev/null); then
        print_info "Creating custom role '${role_name}' in ${target_project}..."
        if err=$(gcloud iam roles create "${role_name}" \
            --project="${target_project}" \
            --title="${title}" \
            --description="${description}" \
            --permissions="${permissions}" \
            --stage=GA \
            --quiet 2>&1 >/dev/null); then
            print_info "Custom role '${role_name}' created in ${target_project}"
            return 0
        fi
        print_error "Failed to create custom role '${role_name}' in ${target_project}"
        print_command_error "${err}"
        print_info "Create it manually:"
        echo "  gcloud iam roles create ${role_name} --project=${target_project} --title=\"${title}\" --permissions=${permissions}"
        return 1
    fi

    if [ "$(jq -r '.deleted // false' <<< "${role_json}")" = "true" ]; then
        print_info "Custom role '${role_name}' in ${target_project} was deleted recently; restoring it..."
        if ! err=$(gcloud iam roles undelete "${role_name}" --project="${target_project}" --quiet 2>&1 >/dev/null); then
            print_error "Failed to restore custom role '${role_name}' in ${target_project}"
            print_command_error "${err}"
            return 1
        fi
    fi

    local current wanted
    current=$(jq -r '(.includedPermissions // []) | sort | join(",")' <<< "${role_json}")
    wanted=$(jq -rn --arg p "${permissions}" '$p | split(",") | sort | join(",")')
    if [ "${current}" = "${wanted}" ]; then
        print_info "Custom role '${role_name}' in ${target_project} is up to date"
        return 0
    fi

    print_info "Updating custom role '${role_name}' in ${target_project} to the current permissions..."
    if err=$(gcloud iam roles update "${role_name}" \
        --project="${target_project}" \
        --title="${title}" \
        --description="${description}" \
        --permissions="${permissions}" \
        --quiet 2>&1 >/dev/null); then
        print_info "Custom role '${role_name}' updated in ${target_project}"
        return 0
    fi
    print_error "Failed to update custom role '${role_name}' in ${target_project}"
    print_command_error "${err}"
    print_info "Update it manually:"
    echo "  gcloud iam roles update ${role_name} --project=${target_project} --permissions=${permissions}"
    return 1
}

create_custom_storage_role() {
    local target_project="${1:-${PROJECT_ID}}"
    ensure_custom_role "${target_project}" "${STORAGE_ROLE_NAME}" "${STORAGE_ROLE_TITLE}" \
        "${STORAGE_ROLE_DESCRIPTION}" "${STORAGE_ROLE_PERMISSIONS}"
}

create_custom_resource_role() {
    local target_project="${1:-${PROJECT_ID}}"
    ensure_custom_role "${target_project}" "${RESOURCE_ROLE_NAME}" "${RESOURCE_ROLE_TITLE}" \
        "${RESOURCE_ROLE_DESCRIPTION}" "${RESOURCE_ROLE_PERMISSIONS}"
}

create_custom_bigquery_metadata_role() {
    local target_project="${1:-${PROJECT_ID}}"
    ensure_custom_role "${target_project}" "${BIGQUERY_METADATA_ROLE_NAME}" "${BIGQUERY_METADATA_ROLE_TITLE}" \
        "${BIGQUERY_METADATA_ROLE_DESCRIPTION}" "${BIGQUERY_METADATA_ROLE_PERMISSIONS}"
}

# Function to create service account
create_service_account() {
    print_info "Checking service account '${SERVICE_ACCOUNT_NAME}'..."
    
    # Check if service account already exists
    if gcloud iam service-accounts describe "${SERVICE_ACCOUNT_EMAIL}" &>/dev/null; then
        print_info "Service account '${SERVICE_ACCOUNT_NAME}' already exists - will check and add missing roles"
    else
        # Create the service account
        print_info "Creating new service account '${SERVICE_ACCOUNT_NAME}'..."
        if ! gcloud iam service-accounts create "${SERVICE_ACCOUNT_NAME}" \
            --display-name="Read-only monitoring service account" \
            --description="Service account with read-only access to logs, metrics, storage metadata, BigQuery, and Spanner"; then
            print_error "Failed to create service account"
            exit 1
        fi
        print_info "Service account created successfully"
    fi
}

# Function to get current roles for service account
get_current_roles() {
    gcloud projects get-iam-policy "${PROJECT_ID}" \
        --flatten="bindings[].members" \
        --filter="bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        --format="value(bindings.role)" 2>/dev/null || echo ""
}

# Prints the last few non-blank lines of a command's captured stderr, indented.
print_command_error() {
    [ -z "$1" ] && return 0
    echo "$1" | grep -v '^\s*$' | tail -3 | sed 's/^/      /'
}

# Binds one role to the service account in a project. Retries with backoff only on the
# transient errors: a service account created seconds ago is not yet visible to IAM
# ("does not exist"), and two policy edits in quick succession can conflict. Any other
# error (permission denied, an invalid or missing role) fails at once. Prints the last
# error on failure.
add_project_binding() {
    local target_project="$1"
    local role="$2"
    local attempt delay err=""
    for attempt in 1 2 3 4; do
        if err=$(gcloud projects add-iam-policy-binding "${target_project}" \
            --member="serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
            --role="${role}" \
            --condition=None \
            --quiet 2>&1 >/dev/null); then
            return 0
        fi
        if ! echo "${err}" | grep -qiE 'does not exist|concurrent policy changes|etag'; then
            break
        fi
        case "${attempt}" in
            1) delay=5 ;;
            2) delay=10 ;;
            3) delay=20 ;;
            *) break ;;
        esac
        sleep "${delay}"
    done
    print_command_error "${err}"
    return 1
}

# Function to grant roles to service account in a specific project
grant_roles_to_project() {
    local target_project="$1"
    local is_primary="${2:-false}"

    if [[ "$is_primary" = true ]]; then
        print_info "Granting roles in PRIMARY project: ${target_project}..."
    else
        print_info "Granting roles in additional project: ${target_project}..."
        # The primary project's APIs are enabled by check_and_enable_apis.
        enable_best_effort_apis "${target_project}" false
    fi

    # Custom roles are project-scoped, so each project needs its own copy. A failure is
    # reported by ensure_custom_role and counted as a failed role: an existing binding to
    # a role that could not be brought up to date does not make it a replacement, so the
    # legacy bindings it replaces stay.
    local roles_failed=0 metadata_role_ready=true
    create_custom_storage_role "${target_project}" || roles_failed=$((roles_failed + 1))
    create_custom_resource_role "${target_project}" || roles_failed=$((roles_failed + 1))
    if [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
        if ! create_custom_bigquery_metadata_role "${target_project}"; then
            roles_failed=$((roles_failed + 1))
            metadata_role_ready=false
        fi
    fi

    # Get current roles for this project
    local current_roles=$(gcloud projects get-iam-policy "${target_project}" \
        --flatten="bindings[].members" \
        --filter="bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        --format="value(bindings.role)" 2>/dev/null || echo "")

    local roles_added=0
    local roles_skipped=0

    # BigQuery jobs (billing and metadata queries) run in the primary project only.
    local project_roles=("${READONLY_ROLES[@]}")
    if [[ "$is_primary" = true ]]; then
        project_roles+=("${BIGQUERY_JOB_USER_ROLE}")
    fi
    local bigquery_metadata_role="projects/${target_project}/roles/${BIGQUERY_METADATA_ROLE_NAME}"
    if [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
        project_roles+=("${bigquery_metadata_role}")
    fi

    local role
    for role in "${project_roles[@]}"; do
        # Replace the primary PROJECT_ID with the target project ID for custom roles
        # This handles the case where custom roles are scoped to specific projects
        local expanded_role="$role"
        if [[ "$role" == projects/${PROJECT_ID}/roles/* ]]; then
            # This is a custom role in the primary project, adapt it for the target project
            local role_suffix="${role#projects/${PROJECT_ID}/roles/}"
            expanded_role="projects/${target_project}/roles/${role_suffix}"
        fi

        local bound=false
        if echo "${current_roles}" | grep -qxF "${expanded_role}"; then
            print_info "  ✓ ${expanded_role} (already assigned)"
            roles_skipped=$((roles_skipped + 1))
            bound=true
        else
            print_info "  + Granting ${expanded_role}..."
            if add_project_binding "${target_project}" "${expanded_role}"; then
                roles_added=$((roles_added + 1))
                bound=true
            else
                print_error "  ✗ Failed to grant ${expanded_role}"
                roles_failed=$((roles_failed + 1))
            fi
        fi
        if [ "${bound}" = true ] && [ "${metadata_role_ready}" = true ] && [ "${expanded_role}" = "${bigquery_metadata_role}" ]; then
            BIGQUERY_METADATA_BOUND_PROJECTS+=("${target_project}")
        fi
    done

    print_info "  Summary: ${roles_added} new, ${roles_skipped} existing, ${roles_failed} failed"
    if [ "${roles_failed}" -eq 0 ]; then
        VIEWER_REPLACED_PROJECTS+=("${target_project}")
    fi
    [ "${roles_failed}" -eq 0 ]
}

# Function to grant roles to service account
grant_roles() {
    print_info "Checking and granting read-only roles to service account..."
    echo

    # Grant roles in primary project. A failed grant is reported, not fatal: the rest of
    # setup still applies (the script runs under set -e).
    if ! grant_roles_to_project "${PROJECT_ID}" true; then
        print_warning "Some roles could not be granted in ${PROJECT_ID}; check the output above."
    fi

    # Grant roles in additional projects
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        echo
        print_info "Processing ${#ADDITIONAL_PROJECTS[@]} additional project(s)..."
        for additional_project in "${ADDITIONAL_PROJECTS[@]}"; do
            # Verify project exists and is accessible
            if gcloud projects describe "${additional_project}" &>/dev/null; then
                if ! grant_roles_to_project "${additional_project}" false; then
                    print_warning "Some roles could not be granted in ${additional_project}; check the output above."
                fi
            else
                print_error "Cannot access project: ${additional_project}"
                print_warning "Skipping this project. Check project ID and permissions."
            fi
        done
    fi
}

# Function to create and download key
create_key() {
    print_info "Creating service account key..."
    
    # Check if key file already exists
    if [ -f "${KEY_FILE_PATH}" ]; then
        print_warning "Key file '${KEY_FILE_PATH}' already exists."
        read -p "Do you want to overwrite it? (y/N): " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            print_info "Skipping key creation"
            return
        fi
    fi
    
    # Create the key
    if ! gcloud iam service-accounts keys create "${KEY_FILE_PATH}" \
        --iam-account="${SERVICE_ACCOUNT_EMAIL}"; then
        print_error "Failed to create service account key"
        exit 1
    fi
    
    # Set appropriate permissions on the key file
    chmod 600 "${KEY_FILE_PATH}"
    
    print_info "Service account key saved to: ${KEY_FILE_PATH}"
}

# Function to setup service account impersonation for GCP-to-GCP
setup_service_account_impersonation() {
    print_info "Setting up Service Account Impersonation..."
    
    # Grant the Frugal source SA permission to impersonate the target SA
    print_info "Granting impersonation permission to ${GCP_SOURCE_SA}..."
    print_info "Target service account: ${SERVICE_ACCOUNT_EMAIL}"
    
    if ! gcloud iam service-accounts add-iam-policy-binding "${SERVICE_ACCOUNT_EMAIL}" \
        --member="serviceAccount:${GCP_SOURCE_SA}" \
        --role="roles/iam.serviceAccountTokenCreator"; then
        print_error "Failed to grant impersonation permission"
        exit 1
    fi
    
    print_info "Service Account Impersonation setup complete"
}

# Lists the primary and additional projects. Shared by display_summary and
# discover_gke_projects, which appends to ADDITIONAL_PROJECTS after the summary printed.
print_configured_projects() {
    echo "Projects configured:"
    echo "  PRIMARY: ${PROJECT_ID}"
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        for proj in "${ADDITIONAL_PROJECTS[@]}"; do
            echo "  ADDITIONAL: ${proj}"
        done
    fi
}

# Function to display summary
display_summary() {
    echo
    print_info "=== Setup Complete ==="
    echo "Service Account: ${SERVICE_ACCOUNT_EMAIL}"

    if [ "${IMPERSONATE_MODE}" = true ]; then
        echo "Authentication Method: Service Account Impersonation"
        echo "Frugal Service Account: ${GCP_SOURCE_SA}"
    else
        echo "Authentication Method: Service Account Key"
        echo "Key File: ${KEY_FILE_PATH}"
    fi

    echo
    print_configured_projects

    echo
    echo "Roles assigned to service account in PRIMARY project:"
    local current_roles=$(get_current_roles)
    if [ -n "${current_roles}" ]; then
        echo "${current_roles}" | while read -r role; do
            echo "  - ${role}"
        done
    else
        echo "  (none)"
    fi
    echo
    echo "To add more roles, edit the READONLY_ROLES array in this script and run again."

    echo
    echo "BigQuery billing access (dataset level):"
    local ref
    if [[ ${#BILLING_DATASETS_WITH_ACCESS[@]} -gt 0 ]]; then
        for ref in "${BILLING_DATASETS_WITH_ACCESS[@]}"; do
            echo "  ✓ ${ref}"
        done
    fi
    if [[ ${#BILLING_DATASETS_WITHOUT_ACCESS[@]} -gt 0 ]]; then
        for ref in "${BILLING_DATASETS_WITHOUT_ACCESS[@]}"; do
            echo "  ✗ ${ref} (not granted - see above)"
        done
    fi
    if [[ ${#BILLING_DATASETS_WITH_ACCESS[@]} -eq 0 ]]; then
        print_warning "Frugal cannot read billing data until a billing-export dataset is granted (see above)."
    fi

    # Show next steps
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    print_info "Next steps: Copy and paste the following into the Frugal GCP Setup:"
    echo

    if [ "${IMPERSONATE_MODE}" = true ]; then
        echo "Service Account Email:"
        echo "  ${SERVICE_ACCOUNT_EMAIL}"
    else
        echo "Key file location: ${KEY_FILE_PATH}"
        echo
        echo "To display the contents:"
        echo "  cat ${KEY_FILE_PATH}"
    fi

    echo
    echo "Primary Project ID:"
    echo "  ${PROJECT_ID}"

    # Display found billing tables if any
    if [ ${#FOUND_BILLING_TABLES[@]} -gt 0 ]; then
        echo
        echo "BigQuery Billing Export Table(s) Found:"
        for table in "${FOUND_BILLING_TABLES[@]}"; do
            echo "  ${table}"
        done
    fi

    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# GCP project IDs: 6-30 characters, a lowercase letter first, lowercase letters,
# digits and hyphens, no trailing hyphen. Legacy domain-scoped IDs carry an
# "example.com:" prefix. Anything the billing export returns is checked against this
# before it reaches a gcloud command.
GCP_PROJECT_ID_RE='^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$'
# project.dataset.table, as assembled from `bq ls` output - checked before it is
# spliced into SQL.
BQ_TABLE_RE='^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]\.[A-Za-z0-9_]+\.[A-Za-z0-9_]+$'

# Function to tell whether a project is already the primary or an additional project
is_configured_project() {
    local candidate="$1"
    local configured
    if [ "${candidate}" = "${PROJECT_ID}" ]; then
        return 0
    fi
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        for configured in "${ADDITIONAL_PROJECTS[@]}"; do
            if [ "${candidate}" = "${configured}" ]; then
                return 0
            fi
        done
    fi
    return 1
}

# Function to list the projects with GKE spend in one detailed billing export table.
# Prints CSV "project_id,gke_cost_30d" (header first), highest cost first.
#
# A project counts when it has Kubernetes Engine rows (the cluster fee, Autopilot) or
# rows labelled goog-k8s-cluster-name (the node VMs, billed under Compute Engine), so
# the cost hint reflects what the clusters actually cost rather than the fee alone.
# The partition filter keeps the scan to the last ~5 weeks of the export.
query_gke_projects_from_billing() {
    local table="$1"
    local sql="SELECT project.id AS project_id, ROUND(SUM(cost), 2) AS gke_cost_30d
FROM \`${table}\`
WHERE DATE(_PARTITIONTIME) >= DATE_SUB(CURRENT_DATE(), INTERVAL 35 DAY)
  AND usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
  AND project.id IS NOT NULL
  AND (service.description = 'Kubernetes Engine'
       OR EXISTS (SELECT 1 FROM UNNEST(labels) AS l WHERE l.key = 'goog-k8s-cluster-name'))
GROUP BY project_id
ORDER BY gke_cost_30d DESC"

    bq --quiet --project_id="${PROJECT_ID}" query \
        --use_legacy_sql=false \
        --format=csv \
        --max_rows=10000 \
        "${sql}"
}

# Searches a project that was not part of the billing search (one added by GKE discovery)
# for billing exports, and lists each one not granted at dataset level as ungranted, so
# the migration keeps that project's project-wide dataViewer binding. Leaves the found-
# table lists as they were.
note_ungranted_billing_exports() {
    local target_project="$1"
    local saved_all=() saved_detailed=() saved_standard=() found=() table ref seen known
    if [[ ${#FOUND_BILLING_TABLES[@]} -gt 0 ]]; then saved_all=("${FOUND_BILLING_TABLES[@]}"); fi
    if [[ ${#FOUND_DETAILED_BILLING_TABLES[@]} -gt 0 ]]; then saved_detailed=("${FOUND_DETAILED_BILLING_TABLES[@]}"); fi
    if [[ ${#FOUND_STANDARD_BILLING_TABLES[@]} -gt 0 ]]; then saved_standard=("${FOUND_STANDARD_BILLING_TABLES[@]}"); fi
    FOUND_BILLING_TABLES=()
    FOUND_DETAILED_BILLING_TABLES=()
    FOUND_STANDARD_BILLING_TABLES=()
    search_billing_tables_in_project "${target_project}" >/dev/null 2>&1 || true
    if [[ ${#FOUND_DETAILED_BILLING_TABLES[@]} -gt 0 ]]; then found+=("${FOUND_DETAILED_BILLING_TABLES[@]}"); fi
    if [[ ${#FOUND_STANDARD_BILLING_TABLES[@]} -gt 0 ]]; then found+=("${FOUND_STANDARD_BILLING_TABLES[@]}"); fi
    FOUND_BILLING_TABLES=()
    FOUND_DETAILED_BILLING_TABLES=()
    FOUND_STANDARD_BILLING_TABLES=()
    if [[ ${#saved_all[@]} -gt 0 ]]; then FOUND_BILLING_TABLES=("${saved_all[@]}"); fi
    if [[ ${#saved_detailed[@]} -gt 0 ]]; then FOUND_DETAILED_BILLING_TABLES=("${saved_detailed[@]}"); fi
    if [[ ${#saved_standard[@]} -gt 0 ]]; then FOUND_STANDARD_BILLING_TABLES=("${saved_standard[@]}"); fi

    if [[ ${#found[@]} -eq 0 ]]; then
        return 0
    fi
    for table in "${found[@]}"; do
        ref="${table%.*}"
        known=false
        if [[ ${#BILLING_DATASETS_WITH_ACCESS[@]} -gt 0 ]]; then
            for seen in "${BILLING_DATASETS_WITH_ACCESS[@]}"; do
                [ "${seen}" = "${ref}" ] && known=true
            done
        fi
        if [[ ${#BILLING_DATASETS_WITHOUT_ACCESS[@]} -gt 0 ]]; then
            for seen in "${BILLING_DATASETS_WITHOUT_ACCESS[@]}"; do
                [ "${seen}" = "${ref}" ] && known=true
            done
        fi
        if [ "${known}" = false ]; then
            print_warning "  Billing export dataset ${ref} is in discovered project ${target_project} and is not granted at dataset level."
            BILLING_DATASETS_WITHOUT_ACCESS+=("${ref}")
        fi
    done
    return 0
}

# Function to find projects that run GKE but are not configured here, and grant there.
#
# GKE clusters often live in projects other than the one that holds the billing export,
# and a cluster in a project the service account cannot read is invisible: Frugal sees
# its bill but none of its workloads. The detailed billing export already names every
# project with GKE spend, so it is the cheapest complete list available.
#
# Runs after check_billing_export (it needs FOUND_DETAILED_BILLING_TABLES) and before
# run_gke_audit, so projects added here are audited too. Nothing in here may abort
# setup: the service account already exists by now.
#
# --discover-gke-projects runs it without asking first; otherwise only an operator at a
# terminal is asked (and not under --skip-gke), so a piped or CI-driven run never widens
# its own grant scope.
discover_gke_projects() {
    if [ ${#FOUND_DETAILED_BILLING_TABLES[@]} -eq 0 ]; then
        if [ "${DISCOVER_GKE_PROJECTS}" = true ]; then
            echo
            if [ "${BILLING_EXPORT_SEARCHED}" = true ]; then
                print_warning "--discover-gke-projects needs the detailed billing export, and none was found. Skipping GKE project discovery."
            else
                print_warning "--discover-gke-projects needs the billing export check, which was skipped (see above). Skipping GKE project discovery."
                print_info "Pass the GKE projects with --additional-projects instead."
            fi
        fi
        return 0
    fi

    if [ "${DISCOVER_GKE_PROJECTS}" != true ]; then
        if [ ! -t 0 ] || [ "${SKIP_GKE}" = true ]; then
            return 0
        fi
        echo
        REPLY=""
        read -p "Look in the billing export for other projects that run GKE, to grant roles there too? (y/N): " -n 1 -r || REPLY=""
        echo
        if [[ ! "${REPLY}" =~ ^[Yy]$ ]]; then
            print_info "Skipping GKE project discovery (re-run with --discover-gke-projects to do it later)."
            return 0
        fi
    fi

    if ! command -v bq &>/dev/null; then
        echo
        print_warning "The bq CLI is not installed, so the billing export cannot be queried. Skipping GKE project discovery."
        return 0
    fi

    echo
    print_info "Discovering projects with GKE spend in the last 30 days..."

    local err_file
    err_file=$(mktemp "${TMPDIR:-/tmp}/frugal-gke-discovery.XXXXXX" 2>/dev/null) || err_file=""

    local table query_output err_line candidate cost seen known queried=false
    local candidates=()
    local candidate_costs=()
    for table in "${FOUND_DETAILED_BILLING_TABLES[@]}"; do
        if [[ ! "${table}" =~ ${BQ_TABLE_RE} ]]; then
            print_warning "  Unexpected billing table name, not querying it: ${table}"
            continue
        fi
        query_output=""
        if ! query_output=$(query_gke_projects_from_billing "${table}" 2>"${err_file:-/dev/null}"); then
            print_warning "  Querying ${table} failed; skipping it."
            if [ -n "${err_file}" ]; then
                while IFS= read -r err_line; do
                    echo "    ${err_line}"
                done < "${err_file}"
            fi
            continue
        fi
        queried=true

        while IFS=',' read -r candidate cost; do
            candidate="${candidate//$'\r'/}"
            cost="${cost//$'\r'/}"
            if [ -z "${candidate}" ] || [ "${candidate}" = "project_id" ]; then
                continue
            fi
            if [[ ! "${candidate}" =~ ${GCP_PROJECT_ID_RE} ]]; then
                print_warning "  Ignoring a malformed project ID from the billing export: ${candidate}"
                continue
            fi
            if is_configured_project "${candidate}"; then
                continue
            fi
            known=false
            if [[ ${#candidates[@]} -gt 0 ]]; then
                for seen in "${candidates[@]}"; do
                    if [ "${seen}" = "${candidate}" ]; then
                        known=true
                    fi
                done
            fi
            if [ "${known}" = false ]; then
                candidates+=("${candidate}")
                candidate_costs+=("${cost:-?}")
            fi
        done <<< "${query_output}"
    done
    if [ -n "${err_file}" ]; then
        rm -f "${err_file}"
    fi

    if [ "${queried}" = false ]; then
        print_warning "Could not query any detailed billing export. Skipping GKE project discovery."
        print_info "Querying needs bigquery.jobs.create in ${PROJECT_ID} and read access to the export table."
        return 0
    fi

    if [[ ${#candidates[@]} -eq 0 ]]; then
        print_info "Every project with GKE spend in the billing export is already configured here."
        return 0
    fi

    local accessible=()
    local i
    echo
    print_info "Projects with GKE spend that are not configured here (last 30 days, gross cost in the billing currency):"
    for i in "${!candidates[@]}"; do
        if gcloud projects describe "${candidates[$i]}" &>/dev/null; then
            printf "  %-40s %14s\n" "${candidates[$i]}" "${candidate_costs[$i]}"
            accessible+=("${candidates[$i]}")
        else
            printf "  %-40s %14s  (cannot access - skipped)\n" "${candidates[$i]}" "${candidate_costs[$i]}"
        fi
    done

    if [[ ${#accessible[@]} -lt ${#candidates[@]} ]]; then
        print_warning "Projects marked 'cannot access' are skipped: your account cannot describe them."
        print_info "Ask someone with access to re-run this script with --additional-projects listing them."
    fi
    if [[ ${#accessible[@]} -eq 0 ]]; then
        return 0
    fi

    if [ -t 0 ]; then
        echo
        REPLY=""
        read -p "Grant read-only roles to ${SERVICE_ACCOUNT_EMAIL} in these ${#accessible[@]} project(s)? (y/N): " -n 1 -r || REPLY=""
        echo
        if [[ ! "${REPLY}" =~ ^[Yy]$ ]]; then
            print_info "No roles granted in the discovered projects."
            return 0
        fi
    fi

    # A project with a failed grant still joins ADDITIONAL_PROJECTS: the roles that did
    # land are in place, so the GKE audit and the removal commands below must cover it.
    local incomplete=()
    for candidate in "${accessible[@]}"; do
        echo
        if ! grant_roles_to_project "${candidate}" false; then
            incomplete+=("${candidate}")
        fi
        note_ungranted_billing_exports "${candidate}"
        migrate_project_legacy_bindings "${candidate}"
        ADDITIONAL_PROJECTS+=("${candidate}")
    done

    local joined_discovered
    joined_discovered=$(IFS=','; echo "${accessible[*]}")
    echo
    print_info "Added ${#accessible[@]} project(s) from the billing export: ${joined_discovered}"
    if [[ ${#incomplete[@]} -gt 0 ]]; then
        print_warning "Some roles could not be granted in ${#incomplete[@]} of them: $(IFS=','; echo "${incomplete[*]}"). Check the output above and re-run."
    fi
    if [ "${SKIP_GKE}" != true ]; then
        print_info "Enable container.googleapis.com and monitoring.googleapis.com in each if the GKE audit reports them off."
    fi
    # The Recommender and BigQuery APIs were enabled (best-effort) in each by
    # grant_roles_to_project; any it could not enable are reported above.
    echo
    print_configured_projects
    echo

    # --undo deletes the service account but removes bindings only in the primary project
    # and the --additional-projects of that undo run, which never include these. So print
    # a scoped removal: this service account's bindings and the custom role, per project.
    print_info "To remove only these grants later, run for each project:"
    for candidate in "${accessible[@]}"; do
        echo "  for r in \$(gcloud projects get-iam-policy ${candidate} --flatten='bindings[].members' --filter='bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}' --format='value(bindings.role)'); do gcloud projects remove-iam-policy-binding ${candidate} --member='serviceAccount:${SERVICE_ACCOUNT_EMAIL}' --role=\"\$r\" --quiet; done"
    done
    print_info "Then, if no other account uses them, delete the custom roles too:"
    for candidate in "${accessible[@]}"; do
        echo "  gcloud iam roles delete ${STORAGE_ROLE_NAME} --project=${candidate} --quiet"
        echo "  gcloud iam roles delete ${RESOURCE_ROLE_NAME} --project=${candidate} --quiet"
        if [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
            echo "  gcloud iam roles delete ${BIGQUERY_METADATA_ROLE_NAME} --project=${candidate} --quiet"
        fi
    done
    return 0
}

# Function to report whether any project in scope hosts GKE clusters.
# Deliberately cheap: --limit=1 per project, and no failure here ever blocks setup.
#
# Three-state on purpose. Collapsing "no clusters" into "could not look" would drop
# the monitoring-access check - one of the three prerequisites this audit exists to
# verify - for precisely the estate most likely to fail it, while printing a skip
# message a customer reads as "nothing here needed checking".
#   0  at least one cluster found
#   1  every project answered cleanly and none has clusters
#   2  at least one project could not be probed (API off, no permission, no project)
has_gke_clusters() {
    local projects_to_probe=("${PROJECT_ID}")
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        projects_to_probe+=("${ADDITIONAL_PROJECTS[@]}")
    fi

    local probe_project found probe_rc indeterminate=false
    for probe_project in "${projects_to_probe[@]}"; do
        [ -z "${probe_project}" ] && continue
        probe_rc=0
        found=$(gcloud container clusters list \
            --project="${probe_project}" \
            --limit=1 \
            --format="value(name)" 2>/dev/null) || probe_rc=$?
        # The probe discards stderr, so it cannot say WHY. The child script can - it
        # classifies the same failure - so hand off rather than guess here.
        if [ "${probe_rc}" -ne 0 ]; then
            indeterminate=true
            continue
        fi
        if [ -n "${found}" ]; then
            return 0
        fi
    done

    if [ "${indeterminate}" = true ]; then
        return 2
    fi
    return 1
}

# Function to hand off to the GKE cost-analysis prerequisite audit.
#
# The child runs in its default mode (audit, then a TTY-gated offer), not
# --audit-only: a customer sitting at the terminal should be able to finish the job
# in one sitting, and the TTY gate plus the child's own per-cluster confirmation is
# what keeps that safe. A piped or CI-driven run therefore still mutates nothing.
#
# This script runs under `set -euo pipefail`, so any non-zero exit from the child
# would abort it after the service account was already created. The child's audit
# path is contracted to exit 0 on findings; `|| true` here is the second belt.
run_gke_audit() {
    if [ "${SKIP_GKE}" = true ]; then
        return 0
    fi

    local script_dir gke_script
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    gke_script="${script_dir}/frugal-gke-setup.sh"

    # Built before the skip paths below so every manual-fallback hint carries the same
    # arguments the chained run would have used. A hint that drops --additional-projects
    # sends the operator to audit the primary project only, which is exactly the
    # silently-invisible-clusters trap this audit exists to catch.
    local gke_args=("${SERVICE_ACCOUNT_NAME}" "${PROJECT_ID}" "--service-account-email" "${SERVICE_ACCOUNT_EMAIL}")
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        local joined_projects
        joined_projects=$(IFS=','; echo "${ADDITIONAL_PROJECTS[*]}")
        gke_args+=("--additional-projects" "${joined_projects}")
    fi

    if [ ! -f "${gke_script}" ]; then
        echo
        print_warning "frugal-gke-setup.sh was not found next to this script. Skipping the GKE audit."
        print_info "Run it yourself with: bash ${gke_script} ${gke_args[*]}"
        return 0
    fi
    if [ ! -x "${gke_script}" ]; then
        print_warning "Found ${gke_script} but it is not executable. Skipping the GKE audit."
        print_info "Run it yourself with: bash ${gke_script} ${gke_args[*]}"
        return 0
    fi

    # Only a clean "every project answered, none has clusters" skips the audit. If any
    # project could not be probed, the audit runs anyway: the roles this script
    # documents as its minimum do not include container.clusters.list, so that case is
    # common, and it is the one where monitoring access most needs checking.
    local probe_rc=0
    has_gke_clusters || probe_rc=$?

    if [ "${probe_rc}" -eq 1 ]; then
        echo
        print_info "No GKE clusters in the projects configured here - skipping the GKE audit."
        print_info "If you do run GKE elsewhere, audit it with: bash ${gke_script} ${gke_args[*]}"
        return 0
    fi

    echo
    if [ "${probe_rc}" -eq 2 ]; then
        print_warning "Could not confirm whether these projects host GKE clusters."
        print_info "Running the audit anyway - it reports why, and still checks monitoring access."
    else
        print_info "GKE clusters detected - auditing Kubernetes cost-analysis prerequisites..."
    fi
    print_info "(skip this with --skip-gke)"

    "${gke_script}" "${gke_args[@]}" || true
}

# Function to print a formatted table row
print_table_row() {
    local status="$1"
    local role="$2"
    local desc="$3"
    printf "│ %-4s │ %-60s │ %-60s │\n" "$status" "$role" "$desc"
}

# Function to print table header
print_table_header() {
    echo "┌────┬──────────────────────────────────────────────────────────────┬──────────────────────────────────────────────────────────────┐"
    echo "│    │ Role                                                         │ Description                                                  │"
    echo "├────┼──────────────────────────────────────────────────────────────┼──────────────────────────────────────────────────────────────┤"
}

# Function to print table footer
print_table_footer() {
    echo "└────┴──────────────────────────────────────────────────────────────┴──────────────────────────────────────────────────────────────┘"
}

# Function to display plan and get confirmation
display_plan() {
    echo
    print_info "=== Google Cloud Service Account Setup Plan ==="
    echo
    echo "Primary Project: ${PROJECT_ID}"
    echo "Service Account Name: ${SERVICE_ACCOUNT_NAME}"
    echo "Service Account Email: ${SERVICE_ACCOUNT_EMAIL}"

    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        echo "Additional Projects (${#ADDITIONAL_PROJECTS[@]}):"
        for proj in "${ADDITIONAL_PROJECTS[@]}"; do
            echo "  - ${proj}"
        done
    fi

    if [ "${IMPERSONATE_MODE}" = true ]; then
        echo "Authentication Method: Service Account Impersonation"
        echo "Frugal Service Account: ${GCP_SOURCE_SA}"
    else
        echo "Authentication Method: Service Account Key"
        echo "Key File Path: ${KEY_FILE_PATH}"
    fi
    echo
    
    # Roles shown for the primary project: the shared list plus the BigQuery grants.
    local plan_roles=("${READONLY_ROLES_WITH_DESC[@]}")
    plan_roles+=("${BIGQUERY_JOB_USER_ROLE}|Run BigQuery queries as jobs (this project only)")
    if [ "${SKIP_BIGQUERY_METADATA}" != true ]; then
        plan_roles+=("projects/${PROJECT_ID}/roles/${BIGQUERY_METADATA_ROLE_NAME}|BigQuery job history and metadata (no table data)")
    fi

    local current_roles=""
    local sa_exists=false
    if gcloud iam service-accounts describe "${SERVICE_ACCOUNT_EMAIL}" &>/dev/null; then
        sa_exists=true
        print_warning "Service account already exists"
        current_roles=$(get_current_roles)
        echo
        echo "Roles to be checked/added (each additional project gets the same, except jobUser):"
    else
        print_info "Service account will be created"
        echo
        echo "Roles to be assigned (each additional project gets the same, except jobUser):"
    fi
    print_table_header
    local role_desc role desc
    for role_desc in "${plan_roles[@]}"; do
        role="${role_desc%%|*}"
        desc="${role_desc#*|}"
        if [ "${sa_exists}" = true ] && echo "${current_roles}" | grep -qxF "${role}"; then
            print_table_row "✓" "$role" "$desc"
        else
            print_table_row "+" "$role" "$desc"
        fi
    done
    if [ "${sa_exists}" = true ]; then
        local legacy
        if echo "${current_roles}" | grep -qxF "${LEGACY_VIEWER_ROLE}"; then
            print_table_row "-" "${LEGACY_VIEWER_ROLE}" "Basic role, reads data; removed once replaced"
        fi
        for legacy in "${BIGQUERY_DATA_VIEWER_ROLE}" "${LEGACY_BIGQUERY_METADATA_ROLES[@]}"; do
            if echo "${current_roles}" | grep -qxF "${legacy}"; then
                print_table_row "-" "${legacy}" "Project-wide; removed once replaced"
            fi
        done
    fi
    print_table_footer

    echo
    echo "BigQuery billing access: BigQuery Data Viewer on the billing-export dataset only."
    if [[ ${#BILLING_DATASETS[@]} -gt 0 ]]; then
        echo "  Dataset(s): ${BILLING_DATASETS[*]}"
    else
        echo "  The dataset is found from the billing export tables after the roles are granted."
    fi

    echo
    echo "APIs enabled if off (best-effort; a blocked one is reported and skipped):"
    echo "  ${PROJECT_ID}: $(best_effort_apis_for true | paste -sd ' ' -)"
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        echo "  Each additional project: $(best_effort_apis_for false | paste -sd ' ' -)"
    fi

    echo
    echo "Legend: ✓ = already assigned, + = will be added, - = will be removed"
    echo
    read -p "Do you want to proceed with this setup? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Setup cancelled by user"
        exit 0
    fi
}

# Projects where remove_role_bindings could not remove every binding; undo_main reports them.
UNDO_FAILED_PROJECTS=()

# Removes every binding the service account holds in one project. Returns non-zero if
# any removal failed. Reads from a here-string, not a pipe, so the loop's state survives.
remove_bindings_in_project() {
    local target_project="$1"
    local roles role failed=0
    roles=$(gcloud projects get-iam-policy "${target_project}" \
        --flatten="bindings[].members" \
        --filter="bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        --format="value(bindings.role)" 2>/dev/null || echo "")

    if [ -z "${roles}" ]; then
        print_info "  No roles found in this project"
        return 0
    fi
    while read -r role; do
        [ -z "${role}" ] && continue
        print_info "  Removing role: ${role}"
        if ! gcloud projects remove-iam-policy-binding "${target_project}" \
            --member="serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
            --role="${role}" \
            --quiet &>/dev/null; then
            print_warning "  Failed to remove role ${role}"
            failed=$((failed + 1))
        fi
    done <<< "${roles}"
    [ "${failed}" -eq 0 ]
}

# Function to remove all role bindings for the service account
remove_role_bindings() {
    print_info "Removing role bindings for service account..."
    UNDO_FAILED_PROJECTS=()

    print_info "Removing bindings from PRIMARY project: ${PROJECT_ID}"
    if ! remove_bindings_in_project "${PROJECT_ID}"; then
        UNDO_FAILED_PROJECTS+=("${PROJECT_ID}")
    fi

    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        echo
        for additional_project in "${ADDITIONAL_PROJECTS[@]}"; do
            print_info "Removing bindings from additional project: ${additional_project}"
            if ! remove_bindings_in_project "${additional_project}"; then
                UNDO_FAILED_PROJECTS+=("${additional_project}")
            fi
        done
    fi
}

# Function to remove impersonation binding
remove_impersonation_binding() {
    print_info "Checking for impersonation bindings..."

    # The binding lives on the service account's own policy, so deleting the account
    # removes it anyway; --impersonate only makes the removal explicit.
    if [ -z "${GCP_SOURCE_SA}" ]; then
        print_info "No --impersonate account given; the binding goes with the service account."
        return 0
    fi

    # Check if the Frugal SA has impersonation permission
    if gcloud iam service-accounts get-iam-policy "${SERVICE_ACCOUNT_EMAIL}" \
        --format="json" | jq -r '.bindings[]? | select(.role == "roles/iam.serviceAccountTokenCreator") | .members[]?' | \
        grep -q "serviceAccount:${GCP_SOURCE_SA}"; then
        
        print_info "Removing impersonation permission for ${GCP_SOURCE_SA}..."
        if gcloud iam service-accounts remove-iam-policy-binding "${SERVICE_ACCOUNT_EMAIL}" \
            --member="serviceAccount:${GCP_SOURCE_SA}" \
            --role="roles/iam.serviceAccountTokenCreator" \
            --quiet; then
            print_info "Impersonation permission removed"
        else
            print_warning "Failed to remove impersonation permission"
        fi
    else
        print_info "No impersonation binding found"
    fi
}

# Function to delete service account
delete_service_account() {
    print_info "Deleting service account '${SERVICE_ACCOUNT_NAME}'..."
    
    if gcloud iam service-accounts delete "${SERVICE_ACCOUNT_EMAIL}" \
        --quiet; then
        print_info "Service account deleted successfully"
    else
        print_error "Failed to delete service account"
        return 1
    fi
}

# Function to cleanup key files
cleanup_key_files() {
    if [ -f "${KEY_FILE_PATH}" ]; then
        print_info "Removing key file: ${KEY_FILE_PATH}"
        rm -f "${KEY_FILE_PATH}"
    fi
    
    # Also look for other potential key files
    local key_pattern="${SERVICE_ACCOUNT_NAME}-key*.json"
    local other_keys=$(ls ${key_pattern} 2>/dev/null | grep -v "^${KEY_FILE_PATH}$" || true)
    
    if [ -n "${other_keys}" ]; then
        print_warning "Found other key files for this service account:"
        echo "${other_keys}"
        read -p "Do you want to remove these as well? (y/N): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            rm -f ${key_pattern}
            print_info "Key files removed"
        fi
    fi
}

# Function to display undo plan
display_undo_plan() {
    echo
    print_warning "=== Service Account Removal Plan ==="
    echo
    echo "Project ID: ${PROJECT_ID}"
    echo "Service Account Email: ${SERVICE_ACCOUNT_EMAIL}"
    echo
    
    # Check if service account exists
    if ! gcloud iam service-accounts describe "${SERVICE_ACCOUNT_EMAIL}" &>/dev/null; then
        print_error "Service account does not exist"
        exit 1
    fi
    
    echo "Current roles that will be removed:"
    local current_roles=$(get_current_roles)
    if [ -n "${current_roles}" ]; then
        echo "${current_roles}" | while read -r role; do
            echo "  - ${role}"
        done
    else
        echo "  (none)"
    fi
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        echo "Bindings will also be removed in: ${ADDITIONAL_PROJECTS[*]}"
    fi
    print_warning "Bindings in any other project (for example ones added by GKE discovery) are not removed; pass those projects with --additional-projects."
    echo "Dataset-level billing access will be revoked on the billing-export datasets found in these"
    echo "projects${BILLING_DATASETS[*]:+ and on: ${BILLING_DATASETS[*]}}."
    
    echo
    echo "Key files that will be removed:"
    if [ -f "${KEY_FILE_PATH}" ]; then
        echo "  - ${KEY_FILE_PATH}"
    fi
    local key_pattern="${SERVICE_ACCOUNT_NAME}-key*.json"
    local other_keys=$(ls ${key_pattern} 2>/dev/null || true)
    if [ -n "${other_keys}" ]; then
        echo "  - Other matching files: ${other_keys}"
    fi
    
    echo
    echo "Impersonation bindings that will be checked:"
    echo "  - ${GCP_SOURCE_SA:-(any; removed with the service account)} → ${SERVICE_ACCOUNT_EMAIL}"
    
    echo
    print_warning "This action cannot be undone!"
    read -p "Are you sure you want to remove this service account and all its permissions? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Removal cancelled by user"
        exit 0
    fi
}

# Function to optionally delete the custom roles in the primary project
delete_custom_role() {
    local role_name role_json
    for role_name in "${STORAGE_ROLE_NAME}" "${RESOURCE_ROLE_NAME}" "${BIGQUERY_METADATA_ROLE_NAME}"; do
        # Skip roles that do not exist or are already deleted.
        role_json=$(gcloud iam roles describe "${role_name}" --project="${PROJECT_ID}" --format=json 2>/dev/null) || continue
        [ "$(jq -r '.deleted // false' <<< "${role_json}")" = "true" ] && continue

        echo
        REPLY=""
        read -p "Do you also want to delete the custom '${role_name}' role? (y/N): " -n 1 -r || REPLY=""
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            print_info "Deleting custom role ${role_name}..."
            if gcloud iam roles delete "${role_name}" --project="${PROJECT_ID}" --quiet &>/dev/null; then
                print_info "Custom role ${role_name} deleted"
            else
                print_warning "Failed to delete custom role ${role_name}"
            fi
        else
            print_info "Custom role ${role_name} kept (may be used by other service accounts)"
        fi
    done
}

# Revokes the service account's dataset-level billing access. Looks at the datasets named
# with --billing-dataset plus those holding billing export tables in the configured
# projects, and revokes only where the dataset's access list names the service account.
# Must run before the service account is deleted: afterwards the entry shows as a deleted
# principal and REVOKE cannot name it.
revoke_billing_dataset_access() {
    print_info "Checking billing-export datasets for this service account's read access..."
    if ! command -v bq &>/dev/null; then
        print_warning "The bq CLI is not installed; cannot check dataset-level billing access."
        echo "  Install bq and re-run --undo, or remove the service account from each billing-export"
        echo "  dataset's sharing settings by hand."
        local named
        if [[ ${#BILLING_DATASETS[@]} -gt 0 ]]; then
            echo "  For the datasets named with --billing-dataset, run (where bq is installed):"
            for named in "${BILLING_DATASETS[@]}"; do
                echo "  bq --project_id=${named%.*} query --nouse_legacy_sql \\"
                echo "    'REVOKE \`${BIGQUERY_DATA_VIEWER_ROLE}\` ON SCHEMA \`${named}\` FROM \"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\"'"
                # Counted as unrevoked: deleting the account now would leave these
                # commands unable to name it.
                BILLING_REVOKE_INCOMPLETE+=("${named}")
            done
        fi
        # Unchecked, not known to be unrevoked: setup without bq grants no dataset access
        # itself, so undo asks at a terminal and only warns without one.
        BILLING_REVOKE_UNCHECKED=true
        return 0
    fi

    local candidates=() ref table seen known p
    if [[ ${#BILLING_DATASETS[@]} -gt 0 ]]; then
        candidates+=("${BILLING_DATASETS[@]}")
    fi
    FOUND_BILLING_TABLES=()
    FOUND_DETAILED_BILLING_TABLES=()
    FOUND_STANDARD_BILLING_TABLES=()
    search_billing_tables_in_project "${PROJECT_ID}" >/dev/null 2>&1 || true
    if [[ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]]; then
        for p in "${ADDITIONAL_PROJECTS[@]}"; do
            search_billing_tables_in_project "${p}" >/dev/null 2>&1 || true
        done
    fi
    if [[ ${#FOUND_BILLING_TABLES[@]} -gt 0 ]]; then
        for table in "${FOUND_BILLING_TABLES[@]}"; do
            ref="${table%.*}"
            known=false
            if [[ ${#candidates[@]} -gt 0 ]]; then
                for seen in "${candidates[@]}"; do
                    [ "${seen}" = "${ref}" ] && known=true
                done
            fi
            [ "${known}" = false ] && candidates+=("${ref}")
        done
    fi

    if [[ ${#candidates[@]} -eq 0 ]]; then
        print_info "  No billing-export datasets found in the configured projects"
        print_info "  If one lives elsewhere, re-run --undo with --billing-dataset <project>.<dataset>"
        return 0
    fi

    local project dataset dataset_json location sql revoked_any=false
    for ref in "${candidates[@]}"; do
        if [[ ! "${ref}" =~ ${BQ_DATASET_RE} ]]; then
            continue
        fi
        project="${ref%.*}"
        dataset="${ref##*.}"
        if ! dataset_json=$(bq --project_id="${project}" show --format=json "${dataset}" 2>/dev/null); then
            print_warning "  Cannot read dataset ${ref}; check its sharing settings for this service account by hand."
            BILLING_REVOKE_INCOMPLETE+=("${ref}")
            continue
        fi
        if ! billing_dataset_has_access "${project}" "${dataset}" "${dataset_json}"; then
            continue
        fi
        location=$(jq -r '.location // empty' <<< "${dataset_json}")
        sql="REVOKE \`${BIGQUERY_DATA_VIEWER_ROLE}\` ON SCHEMA \`${ref}\` FROM \"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\""
        print_info "  Revoking read access on ${ref}..."
        if bq --quiet --synchronous_mode=true --project_id="${project}" ${location:+--location="${location}"} query \
            --nouse_legacy_sql "${sql}" >/dev/null 2>&1; then
            revoked_any=true
        else
            print_warning "  Failed to revoke access on ${ref}; remove the service account from its sharing settings by hand."
            BILLING_REVOKE_INCOMPLETE+=("${ref}")
        fi
    done
    if [[ ${#BILLING_REVOKE_INCOMPLETE[@]} -gt 0 ]]; then
        print_warning "  Dataset-level access could not be checked or revoked on: ${BILLING_REVOKE_INCOMPLETE[*]}"
        echo "  Revoke it before the service account is deleted: afterwards the entry shows as a"
        echo "  deleted principal and cannot be revoked by name. Re-run --undo once you can, or run:"
        for ref in "${BILLING_REVOKE_INCOMPLETE[@]}"; do
            echo "  bq --project_id=${ref%.*} query --nouse_legacy_sql \\"
            echo "    'REVOKE \`${BIGQUERY_DATA_VIEWER_ROLE}\` ON SCHEMA \`${ref}\` FROM \"serviceAccount:${SERVICE_ACCOUNT_EMAIL}\"'"
        done
    elif [ "${revoked_any}" = false ]; then
        print_info "  The service account has no dataset-level access on the billing-export datasets found"
    fi
}

# Stops undo before the service account is deleted while some dataset-level billing
# access is still unrevoked, unless the person confirms; without a terminal it stops.
# When bq is missing the access could not be checked at all: undo asks at a terminal
# and, without one, warns and continues.
confirm_undo_with_unrevoked_access() {
    local unrevoked=false
    [[ ${#BILLING_REVOKE_INCOMPLETE[@]} -gt 0 ]] && unrevoked=true
    if [ "${unrevoked}" = false ] && [ "${BILLING_REVOKE_UNCHECKED}" != true ]; then
        return 0
    fi
    echo
    local answer=""
    if [ -t 0 ]; then
        if read -r -p "Continue deleting the service account anyway? (y/N): " answer \
            && [[ "${answer}" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]; then
            return 0
        fi
    elif [ "${unrevoked}" = false ]; then
        print_warning "Deleting ${SERVICE_ACCOUNT_EMAIL} without checking billing-dataset access (bq is not installed)."
        echo "  If a billing-export dataset still lists it, remove it there by hand."
        return 0
    fi
    if [ "${unrevoked}" = true ]; then
        print_error "Stopped before deleting ${SERVICE_ACCOUNT_EMAIL}; revoke the dataset access above, then re-run --undo."
    else
        print_error "Stopped before deleting ${SERVICE_ACCOUNT_EMAIL}; install bq and re-run --undo, or remove its dataset access by hand and answer y."
    fi
    exit 1
}

# Undo/cleanup main function
undo_main() {
    print_info "Starting service account removal process..."
    
    validate_billing_datasets
    check_gcloud
    check_auth
    set_project
    display_undo_plan
    remove_role_bindings
    revoke_billing_dataset_access
    confirm_undo_with_unrevoked_access
    remove_impersonation_binding
    delete_service_account
    cleanup_key_files
    delete_custom_role
    
    echo
    print_info "=== Cleanup Complete ==="
    echo "Service account ${SERVICE_ACCOUNT_EMAIL} has been removed"
    echo "Role bindings processed in: ${PROJECT_ID}${ADDITIONAL_PROJECTS[*]:+ ${ADDITIONAL_PROJECTS[*]}}"
    echo "Key files have been cleaned up"
    echo "Impersonation bindings have been removed"
    if [[ ${#UNDO_FAILED_PROJECTS[@]} -gt 0 ]]; then
        print_warning "Some bindings could not be removed in: ${UNDO_FAILED_PROJECTS[*]}. They now name a deleted account; remove them in the console (IAM shows them as deleted:serviceAccount:...)."
    fi
    print_warning "Bindings in projects not listed above were not touched."
}

# Main execution
main() {
    if [ "${UNDO_MODE}" = true ]; then
        undo_main
    else
        print_info "Starting Google Cloud service account setup..."
        
        check_gcloud
        check_auth
        set_project
        validate_billing_datasets
        check_and_enable_apis
        display_plan
        create_service_account
        grant_roles

        # Billing access is granted on the export dataset, so it needs the dataset
        # found first; the project-wide BigQuery bindings of older setups are removed
        # only after their replacements are in place.
        echo
        check_billing_export
        grant_billing_dataset_access
        migrate_legacy_bindings

        if [ "${IMPERSONATE_MODE}" = true ]; then
            setup_service_account_impersonation
        else
            create_key
        fi

        display_summary
        discover_gke_projects
        run_gke_audit
    fi
}

# Run the main function
main