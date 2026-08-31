#!/bin/bash

# Script to audit (and optionally fix) the GKE prerequisites Frugal needs for
# per-workload Kubernetes cost analysis:
#
#   1. GKE Cost Allocation enabled on each cluster (off by default, no backfill)
#   2. A *detailed* BigQuery billing export (the standard export lacks the labels)
#   3. Monitoring read access in every project that hosts clusters
#
# Usage: ./frugal-gke-setup.sh <service-account-name> <project-id> [options]
#
# CONTRACT: the audit path never mutates anything and always exits 0, even when it
# finds problems. frugal-gcp-setup.sh chains into this script under `set -euo pipefail`
# after it has already created the customer's service account; a non-zero exit here
# would abort that script before it prints the credentials the customer needs.
# Non-zero is reserved for "could not run at all" (bad arguments, no gcloud, no auth)
# and for explicit --enable-cost-allocation / --no-enable-cost-allocation runs that
# failed to apply a change the caller asked for.

set -euo pipefail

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

# ─── Constants ────────────────────────────────────────────────────────────────

# Billing export table prefixes. Neither prefix contains the other: they diverge
# immediately after "gcp_billing_export_" ("resource_v1_" vs "v1_"), so match order
# does not affect correctness. They are still tested detailed-first for readability,
# and because the bare "gcp_billing_export_" stem does match both families.
DETAILED_EXPORT_PREFIX="gcp_billing_export_resource_v1_"
STANDARD_EXPORT_PREFIX="gcp_billing_export_v1_"

# The permission Frugal actually needs to read cluster utilization. Checking for the
# role name roles/monitoring.viewer by string match is wrong: roles/viewer (which
# frugal-gcp-setup.sh already grants) contains this permission too.
MONITORING_PERMISSION="monitoring.timeSeries.list"

# BigQuery on-demand list prices, US multi-region. Deliberately named so the summary
# can label every number it prints. See https://cloud.google.com/bigquery/pricing
BQ_QUERY_USD_PER_TIB="6.25"
BQ_LOGICAL_STORAGE_USD_PER_GIB_MONTH="0.023"
BQ_PHYSICAL_STORAGE_USD_PER_GIB_MONTH="0.04"
BYTES_PER_TIB="1099511627776"
BYTES_PER_GIB="1073741824"

# `gcloud container clusters update` blocks for up to an hour by default, so we run
# it with --async and poll the returned operation instead.
OPERATION_POLL_TIMEOUT_SECONDS=900
OPERATION_POLL_INTERVAL_SECONDS=15

DEFAULT_LOOKBACK_DAYS=30

# ─── Globals ──────────────────────────────────────────────────────────────────

SERVICE_ACCOUNT_NAME=""
PROJECT_ID=""
SERVICE_ACCOUNT_EMAIL=""
SERVICE_ACCOUNT_EMAIL_OVERRIDE=""
ADDITIONAL_PROJECTS=()
BILLING_TABLE_REF=""
BILLING_TABLE_PROJECT=""
BILLING_TABLE_DATASET=""
BILLING_TABLE_NAME=""
LOOKBACK_DAYS="${DEFAULT_LOOKBACK_DAYS}"

AUDIT_ONLY=false
UNDO_MODE=false
ASSUME_YES=false
# "" = audit then offer, "enable" = turn Cost Allocation on, "disable" = turn it off
COST_ALLOCATION_ACTION=""

HAS_JQ=false
HAS_BQ=false
SCRATCH_DIR=""

# "project|cluster|location|mode|status|cost_allocation"
CLUSTER_RECORDS=()
# "project|reason"
SKIPPED_PROJECTS=()
TARGET_PROJECTS=()
# Clusters selected for the mutating phase, same shape as CLUSTER_RECORDS
PENDING_CLUSTERS=()
# "project|location|operation|cluster"
OPERATION_RECORDS=()
OPERATION_STATUS=()
# "project|cluster|class|detail", where class is applied / skipped / failed
CLUSTER_OUTCOMES=()

DETAILED_EXPORT_TABLES=()
STANDARD_EXPORT_TABLES=()

# ─── Usage ────────────────────────────────────────────────────────────────────

show_usage() {
    echo "Usage: $0 <service-account-name> <project-id> [options]"
    echo ""
    echo "Audits the three prerequisites Frugal needs for per-workload GKE cost analysis,"
    echo "then offers to enable GKE Cost Allocation on the clusters that are missing it."
    echo ""
    echo "Options:"
    echo "  --additional-projects <ids>          Comma-separated list of additional project IDs"
    echo "                                       (include every project that hosts GKE clusters)"
    echo "  --service-account-email <email>      Audit this identity instead of the derived"
    echo "                                       <name>@<project-id>.iam.gserviceaccount.com"
    echo "  --billing-table <proj:dataset.table> Skip billing export discovery and use this table"
    echo "  --lookback-days <n>                  Days of history for the cost estimate (default ${DEFAULT_LOOKBACK_DAYS})"
    echo "  --audit-only                         Audit and stop; never prompts, never changes anything"
    echo "  --enable-cost-allocation             Skip the offer and go straight to per-cluster confirm"
    echo "  --no-enable-cost-allocation          Disable Cost Allocation (per-cluster confirm)"
    echo "  --undo                               Explain why this is not reversible, then exit"
    echo "  --yes                                Non-interactive; requires an explicit"
    echo "                                       --enable-cost-allocation or --no-enable-cost-allocation"
    echo "  -h, --help                           Show this help"
    echo ""
    echo "  --audit-only, --enable-cost-allocation and --no-enable-cost-allocation are"
    echo "  mutually exclusive."
    echo ""
    echo "Examples:"
    echo "  Audit, then offer to fix what it found (default):"
    echo "    $0 readonly-monitor my-project"
    echo ""
    echo "  Audit clusters that live in other projects too:"
    echo "    $0 readonly-monitor my-project --additional-projects 'prod-euw1,prod-usc1'"
    echo ""
    echo "  Read-only audit for CI (never prompts, never mutates):"
    echo "    $0 readonly-monitor my-project --audit-only"
    echo ""
    echo "  Enable Cost Allocation everywhere without prompting:"
    echo "    $0 readonly-monitor my-project --enable-cost-allocation --yes"
    echo ""
    echo "Enabling GKE Cost Allocation is free, has NO backfill, and takes up to 3 days"
    echo "to appear in BigQuery. Enable it as early in the engagement as possible."
}

# ─── Argument parsing ─────────────────────────────────────────────────────────

# Split "proj:dataset.table" or "proj.dataset.table" into its three parts.
parse_billing_table_ref() {
    local ref="$1"
    local rest=""

    case "${ref}" in
        *:*)
            BILLING_TABLE_PROJECT="${ref%%:*}"
            rest="${ref#*:}"
            ;;
        *.*.*)
            BILLING_TABLE_PROJECT="${ref%%.*}"
            rest="${ref#*.}"
            ;;
        *)
            return 1
            ;;
    esac

    case "${rest}" in
        *.*) ;;
        *) return 1 ;;
    esac

    BILLING_TABLE_DATASET="${rest%%.*}"
    BILLING_TABLE_NAME="${rest#*.}"

    if [ -z "${BILLING_TABLE_PROJECT}" ] || [ -z "${BILLING_TABLE_DATASET}" ] || [ -z "${BILLING_TABLE_NAME}" ]; then
        return 1
    fi
    # A table id cannot contain a dot; more than three parts means a typo.
    case "${BILLING_TABLE_NAME}" in
        *.*) return 1 ;;
    esac

    return 0
}

parse_arguments() {
    # --help must work before the positional-argument check, so scan for it first.
    local arg
    for arg in "$@"; do
        if [ "${arg}" = "-h" ] || [ "${arg}" = "--help" ]; then
            show_usage
            exit 0
        fi
    done

    if [ $# -lt 2 ]; then
        print_error "Insufficient arguments: a service account name and a project ID are required"
        echo
        show_usage
        exit 1
    fi

    SERVICE_ACCOUNT_NAME="$1"
    PROJECT_ID="$2"
    shift 2

    local mode_flags=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --additional-projects)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--additional-projects requires a comma-separated list of project IDs"
                    exit 1
                fi
                IFS=',' read -ra ADDITIONAL_PROJECTS <<< "$2"
                shift 2
                ;;
            --service-account-email)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--service-account-email requires an email address"
                    exit 1
                fi
                SERVICE_ACCOUNT_EMAIL_OVERRIDE="$2"
                if [[ ! "${SERVICE_ACCOUNT_EMAIL_OVERRIDE}" =~ ^.+@.+\.iam\.gserviceaccount\.com$ ]]; then
                    print_error "Invalid service account format: ${SERVICE_ACCOUNT_EMAIL_OVERRIDE}"
                    print_error "Expected format: name@project.iam.gserviceaccount.com"
                    exit 1
                fi
                shift 2
                ;;
            --billing-table)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--billing-table requires a table reference"
                    exit 1
                fi
                BILLING_TABLE_REF="$2"
                if ! parse_billing_table_ref "${BILLING_TABLE_REF}"; then
                    print_error "Invalid billing table reference: ${BILLING_TABLE_REF}"
                    print_error "Expected format: project:dataset.table (or project.dataset.table)"
                    exit 1
                fi
                shift 2
                ;;
            --lookback-days)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--lookback-days requires a number"
                    exit 1
                fi
                if [[ ! "$2" =~ ^[0-9]+$ ]] || [ "$2" -lt 1 ]; then
                    print_error "--lookback-days must be a positive integer, got: $2"
                    exit 1
                fi
                LOOKBACK_DAYS="$2"
                shift 2
                ;;
            --audit-only)
                AUDIT_ONLY=true
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --enable-cost-allocation)
                COST_ALLOCATION_ACTION="enable"
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --no-enable-cost-allocation)
                COST_ALLOCATION_ACTION="disable"
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --undo)
                UNDO_MODE=true
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --yes)
                ASSUME_YES=true
                shift
                ;;
            *)
                print_error "Unknown option: $1"
                echo
                show_usage
                exit 1
                ;;
        esac
    done

    # Reject conflicting modes rather than applying a silent precedence rule.
    if [ "${mode_flags}" -gt 1 ]; then
        print_error "--audit-only, --enable-cost-allocation, --no-enable-cost-allocation and --undo are mutually exclusive"
        exit 1
    fi

    # "Non-interactive" must never be able to silently mean "mutate". --audit-only and
    # --undo are exempt: neither mutates, so --yes alongside them is a harmless no-op
    # and rejecting it would break the obvious CI invocation.
    if [ "${ASSUME_YES}" = true ] && [ -z "${COST_ALLOCATION_ACTION}" ] && [ "${UNDO_MODE}" = false ] && [ "${AUDIT_ONLY}" = false ]; then
        print_error "--yes requires an explicit --enable-cost-allocation or --no-enable-cost-allocation"
        print_error "Use --audit-only for a non-interactive, read-only run."
        exit 1
    fi

    if [ -n "${SERVICE_ACCOUNT_EMAIL_OVERRIDE}" ]; then
        SERVICE_ACCOUNT_EMAIL="${SERVICE_ACCOUNT_EMAIL_OVERRIDE}"
    else
        SERVICE_ACCOUNT_EMAIL="${SERVICE_ACCOUNT_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
    fi

    # De-duplicated: customers routinely repeat the primary project in
    # --additional-projects, and every consumer of this array would otherwise process
    # the project twice - double table rows, an inflated cluster count in the prompt,
    # and two concurrent clusters update operations on the same cluster.
    TARGET_PROJECTS=("${PROJECT_ID}")
    if [ ${#ADDITIONAL_PROJECTS[@]} -gt 0 ]; then
        local extra
        for extra in "${ADDITIONAL_PROJECTS[@]}"; do
            [ -z "${extra}" ] && continue
            case " ${TARGET_PROJECTS[*]} " in
                *" ${extra} "*) continue ;;
            esac
            TARGET_PROJECTS+=("${extra}")
        done
    fi
}

# ─── Phase 0: preflight ───────────────────────────────────────────────────────

cleanup_scratch() {
    if [ -n "${SCRATCH_DIR:-}" ] && [ -d "${SCRATCH_DIR}" ]; then
        rm -rf "${SCRATCH_DIR}"
    fi
}

check_gcloud() {
    if ! command -v gcloud &> /dev/null; then
        print_error "gcloud CLI is not installed. Please install it first:"
        echo "  https://cloud.google.com/sdk/docs/install"
        exit 1
    fi
}

# `gcloud auth list` only reads the local credential store, so it passes even when
# token refresh is failing. Probe with a call that actually needs a live token.
check_auth() {
    if ! gcloud projects describe "${PROJECT_ID}" --format="value(projectId)" &>/dev/null; then
        print_error "Cannot reach project ${PROJECT_ID} with the current credentials."
        print_error "This usually means you are not authenticated, your session expired,"
        print_error "or the project ID is wrong. Try:"
        echo "  gcloud auth login"
        echo "  gcloud projects describe ${PROJECT_ID}"
        exit 1
    fi
}

preflight() {
    check_gcloud
    check_auth

    SCRATCH_DIR=$(mktemp -d)
    trap cleanup_scratch EXIT

    if command -v jq &>/dev/null; then
        HAS_JQ=true
    fi
    if command -v bq &>/dev/null; then
        HAS_BQ=true
    fi

    if [ "${HAS_JQ}" = false ] || [ "${HAS_BQ}" = false ]; then
        print_warning "jq and/or bq are not installed. Billing export discovery will use"
        print_warning "'gcloud alpha bq' where possible, and the BigQuery cost estimate will"
        print_warning "print the commands to run manually instead of running them."
    fi
}

# ─── Table rendering ──────────────────────────────────────────────────────────

print_audit_table_header() {
    local col2_title="$1"
    local col3_title="$2"
    echo "┌────┬──────────────────────────────────────────────────────────────┬──────────────────────────────────────────────────────────────┐"
    printf "│    │ %-60s │ %-60s │\n" "${col2_title}" "${col3_title}"
    echo "├────┼──────────────────────────────────────────────────────────────┼──────────────────────────────────────────────────────────────┤"
}

print_audit_table_row() {
    local status="$1"
    local col2="$2"
    local col3="$3"
    # printf pads by bytes, not display columns, so a multi-byte marker such as ✓
    # would be padded differently from an ASCII one and break the border alignment.
    # Pad the marker to two display columns here and print it verbatim.
    printf "│ %s │ %-60s │ %-60s │\n" "${status} " "${col2}" "${col3}"
}

print_audit_table_footer() {
    echo "└────┴──────────────────────────────────────────────────────────────┴──────────────────────────────────────────────────────────────┘"
}

# ─── Phase 1: discovery ───────────────────────────────────────────────────────

# Turn gcloud's stderr into a coarse reason code. Doing this from the error text
# avoids a `gcloud services list` precheck, which itself needs a permission that
# project viewers frequently lack.
classify_gcloud_error() {
    local stderr_text="$1"

    case "${stderr_text}" in
        *"has not been used in project"*|*SERVICE_DISABLED*|*"is disabled"*|*"API has not been used"*)
            echo "api-disabled"
            ;;
        *PERMISSION_DENIED*|*"Required \"container.clusters.list\""*|*"does not have permission"*|*"Permission denied"*|*"caller does not have permission"*)
            echo "permission-denied"
            ;;
        *"not found or deleted"*|*"Failed to find project"*|*"NOT_FOUND"*)
            echo "project-not-found"
            ;;
        *)
            echo "other"
            ;;
    esac
}

# Emits "project|cluster|location|mode|status|cost_allocation" records on stdout.
# Everything a human reads goes to stderr (the discover_org_accounts convention in
# aws/frugal-aws-setup.sh).
discover_clusters_in_project() {
    local target_project="$1"
    local stderr_file="${SCRATCH_DIR}/clusters.err"
    local raw="" exit_code=0

    print_info "  Listing GKE clusters in project ${target_project}..." >&2

    # ListClusters returns every field we need, so no per-cluster describe calls.
    # An explicit separator keeps empty fields (costManagementConfig.enabled is
    # absent, not false, when Cost Allocation was never configured) from shifting
    # the remaining fields left when the record is read back.
    raw=$(gcloud container clusters list \
        --project="${target_project}" \
        --format="value[separator='|'](name,location,autopilot.enabled,status,costManagementConfig.enabled)" \
        2>"${stderr_file}") || exit_code=$?

    local stderr_text=""
    if [ -s "${stderr_file}" ]; then
        stderr_text=$(cat "${stderr_file}")
    fi

    if [ "${exit_code}" -ne 0 ]; then
        local reason
        reason=$(classify_gcloud_error "${stderr_text}")
        case "${reason}" in
            api-disabled)
                # A read-only audit must not enable APIs. "Container API off" is a
                # legitimate verdict of "no GKE here", not an error.
                print_info "    Kubernetes Engine API is not enabled in ${target_project} - no GKE clusters here" >&2
                ;;
            permission-denied)
                print_warning "    No permission to list clusters in ${target_project}" >&2
                print_warning "    Needs container.clusters.list (for example roles/container.viewer)" >&2
                ;;
            project-not-found)
                print_warning "    Project ${target_project} not found or not accessible" >&2
                ;;
            *)
                print_warning "    Could not list clusters in ${target_project}: ${stderr_text}" >&2
                ;;
        esac
        echo "${target_project}|${reason}" >> "${SCRATCH_DIR}/skipped-projects"
        return 0
    fi

    # missingZones never reaches --format; gcloud only logs it. Without this the
    # audit would report "all clusters fine" having never seen some of them.
    case "${stderr_text}" in
        *"did not respond"*)
            print_warning "    Some zones did not respond in ${target_project}; this cluster list may be incomplete:" >&2
            print_warning "    ${stderr_text}" >&2
            ;;
    esac

    if [ -z "${raw}" ]; then
        print_info "    No GKE clusters found in ${target_project}" >&2
        return 0
    fi

    local name location autopilot status cost_allocation mode
    while IFS='|' read -r name location autopilot status cost_allocation; do
        [ -z "${name}" ] && continue
        # Nothing in gcloud special-cases Autopilot for --enable-cost-allocation, so
        # this is reported, never used to pre-filter.
        if [ "${autopilot}" = "True" ]; then
            mode="Autopilot"
        else
            mode="Standard"
        fi
        echo "${target_project}|${name}|${location}|${mode}|${status}|${cost_allocation}"
    done <<< "${raw}"
}

discover_clusters() {
    echo >&2
    print_info "Discovering GKE clusters in ${#TARGET_PROJECTS[@]} project(s)..." >&2

    rm -f "${SCRATCH_DIR}/skipped-projects"
    local records="" target_project=""
    local all_records_file="${SCRATCH_DIR}/cluster-records"
    : > "${all_records_file}"

    for target_project in "${TARGET_PROJECTS[@]}"; do
        discover_clusters_in_project "${target_project}" >> "${all_records_file}"
    done

    CLUSTER_RECORDS=()
    if [ -s "${all_records_file}" ]; then
        local record
        while IFS= read -r record; do
            [ -z "${record}" ] && continue
            CLUSTER_RECORDS+=("${record}")
        done < "${all_records_file}"
    fi

    SKIPPED_PROJECTS=()
    if [ -f "${SCRATCH_DIR}/skipped-projects" ]; then
        local skipped
        while IFS= read -r skipped; do
            [ -z "${skipped}" ] && continue
            SKIPPED_PROJECTS+=("${skipped}")
        done < "${SCRATCH_DIR}/skipped-projects"
    fi
}

# Distinct project IDs that actually host clusters, one per line on stdout.
hosting_projects() {
    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        return 0
    fi
    local record
    for record in "${CLUSTER_RECORDS[@]}"; do
        echo "${record%%|*}"
    done | sort -u
}

# Projects the monitoring check must cover, one per line on stdout: every project
# that hosts clusters, PLUS every project whose cluster listing failed for a reason
# that does not rule GKE out.
#
# Scoping this to hosting_projects alone would mean a project that denies
# container.clusters.list gets no monitoring verdict at all - the audit would print
# "no cluster-hosting projects to check" for an estate that may be full of clusters
# Frugal cannot read metrics from. UNKNOWN is a verdict; silence is not.
#
# api-disabled and project-not-found are excluded deliberately: neither can be
# hosting clusters Frugal will read metrics from, so a MISSING row for them would be
# noise on a customer who simply does not run GKE there.
monitoring_scope_projects() {
    {
        hosting_projects
        if [ ${#SKIPPED_PROJECTS[@]} -gt 0 ]; then
            local entry project reason
            for entry in "${SKIPPED_PROJECTS[@]}"; do
                IFS='|' read -r project reason <<< "${entry}"
                case "${reason}" in
                    api-disabled|project-not-found) ;;
                    *) echo "${project}" ;;
                esac
            done
        fi
    } | sort -u
}

# ─── Phase 2: audit ───────────────────────────────────────────────────────────

# Cost Allocation is three-state: "True", "False", or absent (never configured).
is_cost_allocation_enabled() {
    [ "$1" = "True" ]
}

render_cluster_table() {
    echo
    print_info "=== GKE Cost Allocation ==="
    echo

    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        print_info "No GKE clusters were found in any of the projects audited."
        echo "  If you do run GKE, the clusters are probably in another project."
        echo "  Re-run with: --additional-projects 'project-a,project-b'"
        return 0
    fi

    print_audit_table_header "Cluster (project / name)" "Location, mode, status"

    local record project cluster location mode status cost_allocation marker
    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r project cluster location mode status cost_allocation <<< "${record}"
        if is_cost_allocation_enabled "${cost_allocation}"; then
            marker="✓"
        else
            marker="+"
        fi
        print_audit_table_row "${marker}" "${project} / ${cluster}" "${location}, ${mode}, ${status}"
    done

    print_audit_table_footer
    echo
    echo "Legend: ✓ = Cost Allocation already enabled, + = not enabled"
}

print_cluster_remediation() {
    local record project cluster location mode status cost_allocation
    local printed=false

    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r project cluster location mode status cost_allocation <<< "${record}"
        if is_cost_allocation_enabled "${cost_allocation}"; then
            continue
        fi
        # CLUSTER_RECORDS holds the pre-run state, so a cluster this run already
        # fixed would otherwise be listed as still needing the command.
        if [ "$(cluster_outcome_class "${project}" "${cluster}")" = "applied" ]; then
            continue
        fi
        if [ "${printed}" = false ]; then
            echo
            echo "To enable GKE Cost Allocation manually:"
            printed=true
        fi
        # --location holds a zone or a region; --region fails outright on zonal clusters.
        echo "  gcloud container clusters update ${cluster} --location ${location} --project ${project} --enable-cost-allocation"
    done
}

count_clusters_missing_cost_allocation() {
    local record cost_allocation missing=0
    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        echo 0
        return 0
    fi
    for record in "${CLUSTER_RECORDS[@]}"; do
        cost_allocation="${record##*|}"
        if ! is_cost_allocation_enabled "${cost_allocation}"; then
            missing=$((missing + 1))
        fi
    done
    echo "${missing}"
}

# Returns GRANTED / MISSING / UNKNOWN on stdout. Two states would be a lie the moment
# the caller cannot read the IAM policy, which is common.
check_monitoring_access() {
    local target_project="$1"
    local access="" rc=0

    access=$(gcloud policy-troubleshoot iam \
        "//cloudresourcemanager.googleapis.com/projects/${target_project}" \
        --principal-email="${SERVICE_ACCOUNT_EMAIL}" \
        --permission="${MONITORING_PERMISSION}" \
        --format="value(access)" 2>/dev/null) || rc=$?

    if [ "${rc}" -eq 0 ] && [ -n "${access}" ]; then
        # NOT_GRANTED contains GRANTED as a substring, so it must be tested first.
        case "${access}" in
            *NOT_GRANTED*)
                echo "MISSING"
                return 0
                ;;
            *GRANTED*)
                echo "GRANTED"
                return 0
                ;;
        esac
        # UNKNOWN_CONDITIONAL / UNKNOWN_INFO_DENIED / ACCESS_STATE_UNSPECIFIED
        echo "UNKNOWN"
        return 0
    fi

    # Fallback: scan project-level bindings. A literal match on
    # roles/monitoring.viewer would report MISSING on every project that only has
    # roles/viewer, which already contains monitoring.timeSeries.list.
    local roles=""
    rc=0
    roles=$(gcloud projects get-iam-policy "${target_project}" \
        --flatten="bindings[].members" \
        --filter="bindings.members:serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
        --format="value(bindings.role)" 2>/dev/null) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        echo "UNKNOWN"
        return 0
    fi

    local role
    while IFS= read -r role; do
        [ -z "${role}" ] && continue
        # Only roles that actually carry monitoring.timeSeries.list. A wildcard on
        # roles/monitoring.* would report GRANTED for write-only or unrelated roles
        # such as roles/monitoring.metricWriter, roles/monitoring.dashboardViewer or
        # roles/monitoring.uptimeCheckConfigViewer, none of which can read metrics.
        case "${role}" in
            roles/viewer|roles/editor|roles/owner|roles/monitoring.viewer|roles/monitoring.editor|roles/monitoring.admin)
                echo "GRANTED"
                return 0
                ;;
        esac
    done <<< "${roles}"

    echo "MISSING"
}

audit_monitoring_access() {
    echo
    print_info "=== Monitoring access on cluster-hosting projects ==="
    echo
    echo "Frugal reads workload utilization from Cloud Monitoring in each project that"
    echo "hosts clusters, using: ${SERVICE_ACCOUNT_EMAIL}"
    echo "Projects whose clusters could not be listed are checked too - they may host"
    echo "clusters this audit cannot see."
    echo

    local projects=""
    projects=$(monitoring_scope_projects)

    if [ -z "${projects}" ]; then
        print_info "No projects to check: none hosts clusters, and none failed in a way"
        print_info "that could be hiding them."
        return 0
    fi

    print_audit_table_header "Project" "Monitoring read access"

    local project verdict marker
    local missing_file="${SCRATCH_DIR}/monitoring-missing"
    : > "${missing_file}"

    while IFS= read -r project; do
        [ -z "${project}" ] && continue
        verdict=$(check_monitoring_access "${project}")
        case "${verdict}" in
            GRANTED)
                marker="✓"
                print_audit_table_row "${marker}" "${project}" "Can read ${MONITORING_PERMISSION}"
                ;;
            MISSING)
                marker="+"
                print_audit_table_row "${marker}" "${project}" "Cannot read ${MONITORING_PERMISSION}"
                echo "${project}" >> "${missing_file}"
                ;;
            *)
                marker="?"
                print_audit_table_row "${marker}" "${project}" "Could not determine (insufficient permission to check)"
                ;;
        esac
    done <<< "${projects}"

    print_audit_table_footer
    echo
    echo "Legend: ✓ = access confirmed, + = access missing, ? = could not be determined"
    echo "Note: the fallback check only sees project-level bindings; roles inherited from"
    echo "      a folder or organization may not be visible to it."

    if [ -s "${missing_file}" ]; then
        echo
        echo "To grant monitoring access where it is missing:"
        while IFS= read -r project; do
            [ -z "${project}" ] && continue
            echo "  gcloud services enable monitoring.googleapis.com --project ${project}"
            echo "  gcloud projects add-iam-policy-binding ${project} \\"
            echo "      --member='serviceAccount:${SERVICE_ACCOUNT_EMAIL}' \\"
            echo "      --role='roles/monitoring.viewer'"
        done < "${missing_file}"
        echo
        echo "Or re-run frugal-gcp-setup.sh with --additional-projects covering these projects."
    fi
}

# ─── Phase 2: billing export type ─────────────────────────────────────────────

classify_billing_table() {
    local table_id="$1"
    local lowered
    lowered=$(echo "${table_id}" | tr '[:upper:]' '[:lower:]')

    # The detailed prefix must be tested first: the standard prefix is a substring
    # of nothing here, but "gcp_billing_export_" alone matches both families.
    case "${lowered}" in
        "${DETAILED_EXPORT_PREFIX}"*)
            echo "detailed"
            ;;
        "${STANDARD_EXPORT_PREFIX}"*)
            echo "standard"
            ;;
        *billing_export*|*billing*export*|*export*billing*)
            echo "other"
            ;;
        *)
            echo "none"
            ;;
    esac
}

list_datasets_in_project() {
    local target_project="$1"
    if [ "${HAS_BQ}" = true ] && [ "${HAS_JQ}" = true ]; then
        bq ls --project_id="${target_project}" --format=json 2>/dev/null \
            | jq -r '.[].datasetReference.datasetId' 2>/dev/null || echo ""
    else
        gcloud alpha bq datasets list --project="${target_project}" \
            --quiet --format="value(datasetReference.datasetId)" 2>/dev/null || echo ""
    fi
}

list_tables_in_dataset() {
    local target_project="$1"
    local dataset="$2"
    if [ "${HAS_BQ}" = true ] && [ "${HAS_JQ}" = true ]; then
        bq ls --project_id="${target_project}" --dataset_id="${dataset}" --format=json 2>/dev/null \
            | jq -r '.[].tableReference.tableId' 2>/dev/null || echo ""
    else
        gcloud alpha bq tables list --project="${target_project}" --dataset="${dataset}" \
            --quiet --format="value(tableReference.tableId)" 2>/dev/null || echo ""
    fi
}

discover_billing_export_tables() {
    DETAILED_EXPORT_TABLES=()
    STANDARD_EXPORT_TABLES=()

    if [ -n "${BILLING_TABLE_REF}" ]; then
        local kind
        kind=$(classify_billing_table "${BILLING_TABLE_NAME}")
        case "${kind}" in
            detailed) DETAILED_EXPORT_TABLES+=("${BILLING_TABLE_PROJECT}.${BILLING_TABLE_DATASET}.${BILLING_TABLE_NAME}") ;;
            standard) STANDARD_EXPORT_TABLES+=("${BILLING_TABLE_PROJECT}.${BILLING_TABLE_DATASET}.${BILLING_TABLE_NAME}") ;;
            *)
                print_warning "  ${BILLING_TABLE_REF} does not match either billing export naming pattern."
                print_warning "  Expected a table starting with ${DETAILED_EXPORT_PREFIX} or ${STANDARD_EXPORT_PREFIX}"
                ;;
        esac
        return 0
    fi

    local target_project datasets dataset tables table kind fqn
    for target_project in "${TARGET_PROJECTS[@]}"; do
        print_info "  Searching for billing export tables in project ${target_project}..."
        datasets=$(list_datasets_in_project "${target_project}")
        if [ -z "${datasets}" ]; then
            print_info "    No datasets visible in ${target_project}"
            continue
        fi

        while IFS= read -r dataset; do
            [ -z "${dataset}" ] && continue
            tables=$(list_tables_in_dataset "${target_project}" "${dataset}")
            [ -z "${tables}" ] && continue

            while IFS= read -r table; do
                [ -z "${table}" ] && continue
                kind=$(classify_billing_table "${table}")
                fqn="${target_project}.${dataset}.${table}"
                case "${kind}" in
                    detailed) DETAILED_EXPORT_TABLES+=("${fqn}") ;;
                    standard) STANDARD_EXPORT_TABLES+=("${fqn}") ;;
                    other) print_info "    Found a billing-like table that matches neither export pattern: ${fqn}" ;;
                esac
            done <<< "${tables}"
        done <<< "${datasets}"
    done
}

# The body of the "you need the detailed export" explanation, without a headline, so
# the standard-only case and the nothing-found case can each introduce it correctly.
# Keep this wording in sync with the skip reason Frugal reports for the same
# condition, and with the copy in frugal-gcp-setup.sh.
print_detailed_export_explanation() {
    echo
    echo "  GCP detailed billing export is not enabled. GKE per-workload cost attribution"
    echo "  requires the detailed usage cost export (${DETAILED_EXPORT_PREFIX}*), which"
    echo "  carries the GKE Cost Allocation namespace/workload labels. The standard export"
    echo "  (${STANDARD_EXPORT_PREFIX}*) does not. Enable it at:"
    echo "  GCP Console -> Billing -> Billing export -> Detailed usage cost."
    echo
    echo "  Until it is enabled, Frugal sees no per-workload GKE rows at all - which looks"
    echo "  exactly like running no clusters. There is no gcloud command for this; the"
    echo "  billing export is configured in the Console only."
}

audit_billing_export() {
    echo
    print_info "=== BigQuery billing export ==="
    echo

    discover_billing_export_tables

    print_audit_table_header "Billing export table" "Export type"

    local table
    if [ ${#DETAILED_EXPORT_TABLES[@]} -gt 0 ]; then
        for table in "${DETAILED_EXPORT_TABLES[@]}"; do
            print_audit_table_row "✓" "${table}" "Detailed usage cost (has GKE Cost Allocation labels)"
        done
    fi
    # Report both when both exist: customers often add the detailed export later
    # without removing the standard one, and standard's presence must not mask the
    # verdict either way.
    if [ ${#STANDARD_EXPORT_TABLES[@]} -gt 0 ]; then
        for table in "${STANDARD_EXPORT_TABLES[@]}"; do
            print_audit_table_row "+" "${table}" "Standard usage cost (no GKE workload labels)"
        done
    fi
    if [ ${#DETAILED_EXPORT_TABLES[@]} -eq 0 ] && [ ${#STANDARD_EXPORT_TABLES[@]} -eq 0 ]; then
        print_audit_table_row "+" "(none found)" "No billing export table discovered"
    fi
    print_audit_table_footer

    echo
    if [ ${#DETAILED_EXPORT_TABLES[@]} -gt 0 ]; then
        print_info "Detailed billing export found - GKE per-workload cost attribution is supported."
    elif [ ${#STANDARD_EXPORT_TABLES[@]} -gt 0 ]; then
        print_warning "Only a standard billing export was found."
        print_detailed_export_explanation
    else
        print_warning "No billing export table was found in the projects audited."
        echo
        echo "  The billing export usually lives in its own project. Re-run with"
        echo "  --billing-table <project:dataset.table>, or add that project to"
        echo "  --additional-projects. If you have not configured a BigQuery billing"
        echo "  export at all, this is what you need:"
        print_detailed_export_explanation
    fi
}

# ─── Phase 3: BigQuery cost estimate ──────────────────────────────────────────

# BSD date first, then GNU. Returns non-zero on a date(1) that understands neither
# (busybox, for example); callers must tolerate an empty result rather than let the
# failure propagate - the audit path is contracted to exit 0.
lookback_start_date() {
    local days="$1"
    date -u -v-"${days}"d +%F 2>/dev/null || date -u -d "${days} days ago" +%F 2>/dev/null
}

# Prints the manual commands instead of a fabricated number.
print_cost_estimate_fallback() {
    local table_fqn="$1"
    local project="${table_fqn%%.*}"
    local rest="${table_fqn#*.}"
    local dataset="${rest%%.*}"

    echo
    print_info "Skipping the automatic BigQuery cost estimate."
    echo "  To measure it yourself (a dry run costs nothing and scans nothing):"
    echo
    echo "  bq --project_id=${project} --format=json show --dataset ${project}:${dataset}"
    echo "  bq --project_id=${project} --format=json show ${table_fqn}"
    echo "  bq --project_id=${project} --format=json query --dry_run --use_legacy_sql=false \\"
    echo "     'SELECT service, sku, labels, system_labels, usage, cost, credits FROM \`${table_fqn}\`'"
    echo
    echo "  The dry run reports statistics.query.totalBytesProcessed; at ${BQ_QUERY_USD_PER_TIB} USD per TiB"
    echo "  (on-demand list price, US multi-region) that is the query cost."
}

bq_json_field() {
    local json="$1"
    local filter="$2"
    echo "${json}" | jq -r "${filter} // empty" 2>/dev/null || echo ""
}

usd_from_bytes_scanned() {
    awk -v bytes="$1" -v tib="${BYTES_PER_TIB}" -v rate="${BQ_QUERY_USD_PER_TIB}" \
        'BEGIN { printf "%.2f", (bytes / tib) * rate }'
}

gib_from_bytes() {
    awk -v bytes="$1" -v gib="${BYTES_PER_GIB}" 'BEGIN { printf "%.2f", bytes / gib }'
}

usd_from_bytes_stored() {
    awk -v bytes="$1" -v gib="${BYTES_PER_GIB}" -v rate="$2" \
        'BEGIN { printf "%.2f", (bytes / gib) * rate }'
}

# Builds the probe SQL. The format string is single-quoted so the backticks around
# the fully qualified table name are not treated as command substitution.
build_probe_sql() {
    local table_fqn="$1"
    local predicate="$2"
    printf 'SELECT service, sku, labels, system_labels, usage, cost, credits FROM `%s` WHERE %s' \
        "${table_fqn}" "${predicate}"
}

# A literal date computed in bash, so the dry run can actually prune partitions.
# An unpruned dry run quotes a full-table scan for a query that would never do one.
build_partition_predicate() {
    local partition_field="$1"
    local partition_type="$2"
    local start_date="$3"

    if [ -z "${partition_field}" ]; then
        echo "_PARTITIONTIME >= TIMESTAMP(\"${start_date}\")"
        return 0
    fi

    case "${partition_type}" in
        DATE)
            echo "${partition_field} >= DATE(\"${start_date}\")"
            ;;
        DATETIME)
            echo "${partition_field} >= DATETIME(\"${start_date}\")"
            ;;
        *)
            echo "${partition_field} >= TIMESTAMP(\"${start_date}\")"
            ;;
    esac
}

estimate_bigquery_cost() {
    if [ ${#DETAILED_EXPORT_TABLES[@]} -eq 0 ]; then
        return 0
    fi

    local table_fqn="${DETAILED_EXPORT_TABLES[0]}"
    local project="${table_fqn%%.*}"
    local rest="${table_fqn#*.}"
    local dataset="${rest%%.*}"

    echo
    print_info "=== What enabling Cost Allocation costs in BigQuery ==="
    echo
    echo "Enabling GKE Cost Allocation is free. What it costs is BigQuery: the detailed"
    echo "export gains extra rows, which means more storage and more bytes scanned."
    echo

    if [ "${HAS_BQ}" = false ] || [ "${HAS_JQ}" = false ]; then
        print_warning "bq and jq are both required to measure this automatically."
        print_cost_estimate_fallback "${table_fqn}"
        print_cost_rate_caveats "LOGICAL" ""
        return 0
    fi

    local rc=0 dataset_json="" table_json=""

    dataset_json=$(bq --project_id="${project}" --format=json show --dataset "${project}:${dataset}" 2>/dev/null) || rc=$?
    if [ "${rc}" -ne 0 ] || [ -z "${dataset_json}" ]; then
        print_warning "Could not read dataset metadata for ${project}:${dataset}."
        print_cost_estimate_fallback "${table_fqn}"
        print_cost_rate_caveats "LOGICAL" ""
        return 0
    fi

    local storage_billing_model dataset_location
    storage_billing_model=$(bq_json_field "${dataset_json}" '.storageBillingModel')
    dataset_location=$(bq_json_field "${dataset_json}" '.location')
    if [ -z "${storage_billing_model}" ]; then
        storage_billing_model="LOGICAL"
    fi

    rc=0
    table_json=$(bq --project_id="${project}" --format=json show "${table_fqn}" 2>/dev/null) || rc=$?
    if [ "${rc}" -ne 0 ] || [ -z "${table_json}" ]; then
        print_warning "Could not read table metadata for ${table_fqn}."
        print_cost_estimate_fallback "${table_fqn}"
        print_cost_rate_caveats "${storage_billing_model}" "${dataset_location}"
        return 0
    fi

    local num_rows num_bytes num_physical_bytes partition_field require_partition_filter
    num_rows=$(bq_json_field "${table_json}" '.numRows')
    num_bytes=$(bq_json_field "${table_json}" '.numBytes')
    num_physical_bytes=$(bq_json_field "${table_json}" '.numTotalPhysicalBytes // .numActivePhysicalBytes')
    partition_field=$(bq_json_field "${table_json}" '.timePartitioning.field')
    require_partition_filter=$(bq_json_field "${table_json}" '.timePartitioning.requirePartitionFilter // .requirePartitionFilter')

    echo "Your detailed export table today:"
    echo "  Table:                ${table_fqn}"
    echo "  Rows:                 ${num_rows:-unknown}"
    if [ -n "${num_bytes}" ]; then
        echo "  Logical size:         $(gib_from_bytes "${num_bytes}") GiB"
    else
        echo "  Logical size:         unknown"
    fi
    if [ -n "${num_physical_bytes}" ]; then
        echo "  Physical size:        $(gib_from_bytes "${num_physical_bytes}") GiB (compressed)"
    fi
    echo "  Dataset location:     ${dataset_location:-unknown}"
    echo "  Storage billing:      ${storage_billing_model}"
    if [ -n "${require_partition_filter}" ]; then
        echo "  Partition filter:     required (${require_partition_filter})"
    fi

    # A brand new export reports numRows 0, and every dollar figure derived from it
    # is a meaningless 0.00.
    if [ "${num_rows:-0}" = "0" ]; then
        echo
        print_warning "This table exists but is empty. There is nothing to measure yet -"
        print_warning "billing export data takes 24-48h to first appear. Re-run then."
        print_cost_rate_caveats "${storage_billing_model}" "${dataset_location}"
        return 0
    fi

    # A PHYSICAL-billing dataset is charged on compressed bytes. Applying the physical
    # rate to the logical size would overstate the bill by the compression ratio, so
    # when the physical size is not reported we say so instead of guessing.
    if [ "${storage_billing_model}" = "PHYSICAL" ]; then
        if [ -n "${num_physical_bytes}" ]; then
            echo "  Approx storage cost:  \$$(usd_from_bytes_stored "${num_physical_bytes}" "${BQ_PHYSICAL_STORAGE_USD_PER_GIB_MONTH}") / month at \$${BQ_PHYSICAL_STORAGE_USD_PER_GIB_MONTH}/GiB on physical (compressed) bytes"
        else
            echo "  Approx storage cost:  unknown - this dataset bills on compressed bytes and"
            echo "                        bq did not report the table's physical size."
        fi
    elif [ -n "${num_bytes}" ]; then
        echo "  Approx storage cost:  \$$(usd_from_bytes_stored "${num_bytes}" "${BQ_LOGICAL_STORAGE_USD_PER_GIB_MONTH}") / month at \$${BQ_LOGICAL_STORAGE_USD_PER_GIB_MONTH}/GiB on logical bytes"
    fi

    local partition_type=""
    if [ -n "${partition_field}" ]; then
        partition_type=$(echo "${table_json}" | jq -r --arg f "${partition_field}" \
            '.schema.fields[]? | select(.name == $f) | .type' 2>/dev/null || echo "")
    fi

    local start_date predicate sql
    # Unguarded, a date(1) that understands neither -v nor -d would abort the whole
    # audit under set -e. Degrade to the same "unknown" path the dry run uses.
    start_date=$(lookback_start_date "${LOOKBACK_DAYS}") || start_date=""
    if [ -z "${start_date}" ]; then
        echo
        print_warning "  Could not compute a lookback date with this date(1) - query cost is unknown."
        print_cost_estimate_fallback "${table_fqn}"
        print_cost_rate_caveats "${storage_billing_model}" "${dataset_location}"
        return 0
    fi
    predicate=$(build_partition_predicate "${partition_field}" "${partition_type}" "${start_date}")
    sql=$(build_probe_sql "${table_fqn}" "${predicate}")

    rc=0
    local dry_run_json=""
    dry_run_json=$(bq --project_id="${project}" --format=json query --dry_run --use_legacy_sql=false "${sql}" 2>/dev/null) || rc=$?

    echo
    echo "One analysis-shaped query over the last ${LOOKBACK_DAYS} days (since ${start_date}):"

    if [ "${rc}" -ne 0 ] || [ -z "${dry_run_json}" ]; then
        print_warning "  The dry run did not succeed - query cost is unknown."
        print_cost_estimate_fallback "${table_fqn}"
        print_cost_rate_caveats "${storage_billing_model}" "${dataset_location}"
        return 0
    fi

    local bytes_processed accuracy
    # totalBytesProcessed is not guaranteed to be present; bq's own formatter guards
    # for its absence. Print "unknown" rather than a false $0.00.
    bytes_processed=$(bq_json_field "${dry_run_json}" '.statistics.query.totalBytesProcessed')
    accuracy=$(bq_json_field "${dry_run_json}" '.statistics.query.totalBytesProcessedAccuracy')

    if [ -z "${bytes_processed}" ]; then
        echo "  Bytes scanned:        unknown (the dry run did not report totalBytesProcessed)"
        echo "  Query cost:           unknown"
    else
        echo "  Bytes scanned:        $(gib_from_bytes "${bytes_processed}") GiB"
        echo "  Query cost:           \$$(usd_from_bytes_scanned "${bytes_processed}") at \$${BQ_QUERY_USD_PER_TIB}/TiB"
        # An UPPER_BOUND quote is a full-scan price for a query that will prune.
        echo "  Estimate accuracy:    ${accuracy:-UNKNOWN}"
        case "${accuracy}" in
            UPPER_BOUND)
                echo "                        UPPER_BOUND means this is priced as a full scan;"
                echo "                        the real query will prune partitions and cost less."
                ;;
            LOWER_BOUND)
                echo "                        LOWER_BOUND means the real query may scan more."
                ;;
        esac
    fi

    echo
    echo "What Cost Allocation adds on top of the above CANNOT be measured in advance:"
    echo "  the incremental rows do not exist until the feature is enabled. The increase"
    echo "  scales with your namespace count times your workload count. Any specific"
    echo "  number quoted before enabling would be a guess."

    print_cost_rate_caveats "${storage_billing_model}" "${dataset_location}"
}

print_cost_rate_caveats() {
    local storage_billing_model="$1"
    local dataset_location="$2"

    echo
    echo "About these rates:"
    echo "  - \$${BQ_QUERY_USD_PER_TIB}/TiB scanned and \$${BQ_LOGICAL_STORAGE_USD_PER_GIB_MONTH}/GiB/month are on-demand LIST prices for the"
    echo "    US multi-region. Your negotiated rates and region may differ."
    if [ -n "${dataset_location}" ]; then
        echo "    This dataset is in ${dataset_location}."
    fi
    echo "  - On a BigQuery Editions reservation, per-byte query cost is \$0 - you pay for"
    echo "    slots instead, so the query figure above does not apply to you."
    if [ "${storage_billing_model}" = "PHYSICAL" ]; then
        echo "  - This dataset bills storage PHYSICALLY at \$${BQ_PHYSICAL_STORAGE_USD_PER_GIB_MONTH}/GiB on compressed bytes,"
        echo "    which is typically 5-10x less data than the logical size."
    else
        echo "  - This dataset bills storage LOGICALLY. Switching it to physical billing charges"
        echo "    \$${BQ_PHYSICAL_STORAGE_USD_PER_GIB_MONTH}/GiB on compressed bytes, typically 5-10x less data."
    fi
    echo "  - Current pricing: https://cloud.google.com/bigquery/pricing"
}

# ─── Phase 4: the offer ───────────────────────────────────────────────────────

# A bare `read` at EOF exits silently under `set -e` and leaves REPLY unset for a
# `set -u` fatal, so every prompt is TTY-guarded, tolerant of a failed read, and
# tests REPLY with a default.
confirm() {
    local prompt_text="$1"

    if [ ! -t 0 ]; then
        return 1
    fi

    REPLY=""
    if [ -r /dev/tty ]; then
        read -p "${prompt_text}" -n 1 -r < /dev/tty || true
    else
        read -p "${prompt_text}" -n 1 -r || true
    fi
    echo

    case "${REPLY:-}" in
        [Yy]) return 0 ;;
        *) return 1 ;;
    esac
}

# Fills PENDING_CLUSTERS with the clusters the requested action would change.
select_pending_clusters() {
    local action="$1"
    local record cost_allocation

    PENDING_CLUSTERS=()
    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        return 0
    fi

    for record in "${CLUSTER_RECORDS[@]}"; do
        cost_allocation="${record##*|}"
        if [ "${action}" = "enable" ]; then
            if ! is_cost_allocation_enabled "${cost_allocation}"; then
                PENDING_CLUSTERS+=("${record}")
            fi
        else
            if is_cost_allocation_enabled "${cost_allocation}"; then
                PENDING_CLUSTERS+=("${record}")
            fi
        fi
    done
}

# ─── Phase 5: enable / disable ────────────────────────────────────────────────

apply_cost_allocation() {
    local action="$1"
    local flag="--enable-cost-allocation"
    local verb="Enabling"
    if [ "${action}" = "disable" ]; then
        flag="--no-enable-cost-allocation"
        verb="Disabling"
    fi

    OPERATION_RECORDS=()
    OPERATION_STATUS=()
    CLUSTER_OUTCOMES=()

    if [ ${#PENDING_CLUSTERS[@]} -eq 0 ]; then
        return 0
    fi

    echo
    print_info "=== ${verb} GKE Cost Allocation ==="

    local record project cluster location mode status cost_allocation
    local stderr_file="${SCRATCH_DIR}/update.err"

    for record in "${PENDING_CLUSTERS[@]}"; do
        IFS='|' read -r project cluster location mode status cost_allocation <<< "${record}"

        # A non-RUNNING cluster returns FAILED_PRECONDITION; status is already in hand.
        if [ "${status}" != "RUNNING" ]; then
            print_warning "  Skipping ${project}/${cluster}: cluster status is ${status}, not RUNNING"
            CLUSTER_OUTCOMES+=("${project}|${cluster}|skipped|not RUNNING (status ${status})")
            continue
        fi

        if [ "${ASSUME_YES}" != true ]; then
            if ! confirm "  ${verb} Cost Allocation on ${project}/${cluster} (${location})? (y/N): "; then
                print_info "  Skipped ${project}/${cluster}"
                CLUSTER_OUTCOMES+=("${project}|${cluster}|skipped|declined at the prompt")
                continue
            fi
        fi

        local operation="" rc=0
        # --async because clusters update otherwise blocks for up to an hour.
        operation=$(gcloud container clusters update "${cluster}" \
            --location="${location}" \
            --project="${project}" \
            "${flag}" \
            --async \
            --quiet \
            --format="value(name)" 2>"${stderr_file}") || rc=$?

        if [ "${rc}" -ne 0 ] || [ -z "${operation}" ]; then
            local stderr_text=""
            if [ -s "${stderr_file}" ]; then
                stderr_text=$(cat "${stderr_file}")
            fi
            # Listing a cluster does not imply being able to update it
            # (container.clusters.list vs container.clusters.update).
            print_error "  Failed to start the update on ${project}/${cluster}"
            if [ -n "${stderr_text}" ]; then
                print_error "  ${stderr_text}"
            fi
            CLUSTER_OUTCOMES+=("${project}|${cluster}|failed|the update could not be started")
            continue
        fi

        print_info "  ${verb} on ${project}/${cluster} (operation ${operation})"
        OPERATION_RECORDS+=("${project}|${location}|${operation}|${cluster}")
        OPERATION_STATUS+=("PENDING")
    done

    poll_operations
}

poll_operations() {
    local total=${#OPERATION_RECORDS[@]}
    if [ "${total}" -eq 0 ]; then
        return 0
    fi

    echo
    print_info "Waiting for ${total} cluster update operation(s) to finish..."

    local elapsed=0 pending=0 index=0
    local op_project op_location op_name op_cluster raw op_status op_message op_error rc

    while [ "${elapsed}" -lt "${OPERATION_POLL_TIMEOUT_SECONDS}" ]; do
        pending=0
        index=0
        while [ "${index}" -lt "${total}" ]; do
            if [ "${OPERATION_STATUS[$index]}" = "PENDING" ]; then
                IFS='|' read -r op_project op_location op_name op_cluster <<< "${OPERATION_RECORDS[$index]}"
                raw=""
                rc=0
                # statusMessage is deprecated in the GKE v1 API and a failed operation
                # may report only through error. Projecting status alone would record a
                # DONE-but-failed operation as applied, telling the operator a cluster
                # was fixed when it was not.
                raw=$(gcloud container operations describe "${op_name}" \
                    --project="${op_project}" \
                    --location="${op_location}" \
                    --format="value[separator='|'](status,statusMessage,error.message)" 2>/dev/null) || rc=$?

                op_status=""
                op_message=""
                op_error=""
                if [ "${rc}" -eq 0 ] && [ -n "${raw}" ]; then
                    IFS='|' read -r op_status op_message op_error <<< "${raw}"
                fi

                case "${op_status}" in
                    DONE)
                        if [ -n "${op_message}${op_error}" ]; then
                            OPERATION_STATUS[$index]="FAILED"
                            CLUSTER_OUTCOMES+=("${op_project}|${op_cluster}|failed|${op_message:-${op_error}}")
                        else
                            OPERATION_STATUS[$index]="DONE"
                            CLUSTER_OUTCOMES+=("${op_project}|${op_cluster}|applied|done")
                        fi
                        ;;
                    ABORTING)
                        OPERATION_STATUS[$index]="FAILED"
                        CLUSTER_OUTCOMES+=("${op_project}|${op_cluster}|failed|aborting: ${op_message:-no detail}")
                        ;;
                    *)
                        pending=$((pending + 1))
                        ;;
                esac
            fi
            index=$((index + 1))
        done

        if [ "${pending}" -eq 0 ]; then
            break
        fi

        sleep "${OPERATION_POLL_INTERVAL_SECONDS}"
        elapsed=$((elapsed + OPERATION_POLL_INTERVAL_SECONDS))
    done

    # Anything still pending is reported honestly rather than claimed as success.
    index=0
    while [ "${index}" -lt "${total}" ]; do
        if [ "${OPERATION_STATUS[$index]}" = "PENDING" ]; then
            IFS='|' read -r op_project op_location op_name op_cluster <<< "${OPERATION_RECORDS[$index]}"
            print_warning "  ${op_project}/${op_cluster}: still running after ${OPERATION_POLL_TIMEOUT_SECONDS}s"
            print_warning "  Check it with: gcloud container operations describe ${op_name} --location ${op_location} --project ${op_project}"
            CLUSTER_OUTCOMES+=("${op_project}|${op_cluster}|failed|still running (operation ${op_name})")
        fi
        index=$((index + 1))
    done
}

# Prints the outcome class recorded for a cluster, or nothing if it has none.
cluster_outcome_class() {
    local wanted_project="$1"
    local wanted_cluster="$2"
    local outcome project cluster outcome_class detail

    if [ ${#CLUSTER_OUTCOMES[@]} -eq 0 ]; then
        return 0
    fi
    for outcome in "${CLUSTER_OUTCOMES[@]}"; do
        IFS='|' read -r project cluster outcome_class detail <<< "${outcome}"
        if [ "${project}" = "${wanted_project}" ] && [ "${cluster}" = "${wanted_cluster}" ]; then
            echo "${outcome_class}"
            return 0
        fi
    done
}

# Returns non-zero only when a cluster genuinely failed to change. A cluster that was
# skipped - because it is not RUNNING, or because the operator declined it - is an
# expected no-op the customer can retry, not an error.
report_cluster_outcomes() {
    if [ ${#CLUSTER_OUTCOMES[@]} -eq 0 ]; then
        return 0
    fi

    echo
    echo "Per-cluster outcome:"

    local outcome project cluster outcome_class detail failures=0
    for outcome in "${CLUSTER_OUTCOMES[@]}"; do
        IFS='|' read -r project cluster outcome_class detail <<< "${outcome}"
        echo "  ${project}/${cluster}: ${outcome_class} - ${detail}"
        if [ "${outcome_class}" = "failed" ]; then
            failures=$((failures + 1))
        fi
    done

    if [ "${failures}" -gt 0 ]; then
        return 1
    fi
    return 0
}

# ─── Phase 6: summary ─────────────────────────────────────────────────────────

print_skipped_projects() {
    if [ ${#SKIPPED_PROJECTS[@]} -eq 0 ]; then
        return 0
    fi
    echo
    print_warning "These projects could not be fully audited:"
    local entry project reason
    for entry in "${SKIPPED_PROJECTS[@]}"; do
        IFS='|' read -r project reason <<< "${entry}"
        case "${reason}" in
            api-disabled)
                echo "  ${project}: Kubernetes Engine API not enabled (treated as: no GKE here)"
                ;;
            permission-denied)
                echo "  ${project}: no permission to list clusters"
                ;;
            project-not-found)
                echo "  ${project}: project not found or not accessible"
                ;;
            *)
                echo "  ${project}: ${reason}"
                ;;
        esac
    done
}

print_no_backfill_warning() {
    echo
    print_warning "GKE Cost Allocation has no backfill."
    echo "  Data only accrues from the moment it is enabled on a cluster, and it takes up"
    echo "  to 3 days to start appearing in the BigQuery billing export. Enabling it on"
    echo "  the day of an analysis produces nothing. Enable it as early as you can."
}

display_summary() {
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    print_info "=== GKE prerequisites summary ==="

    print_skipped_projects
    print_no_backfill_warning

    local missing
    missing=$(count_clusters_missing_cost_allocation)
    if [ "${missing}" -gt 0 ]; then
        print_cluster_remediation
    fi

    echo
    echo "See gcp/GKE_COST_TRAPS.md for what each prerequisite unlocks."
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ─── --undo ───────────────────────────────────────────────────────────────────

# Deliberate deviation from the repo's "every script has a working --undo" rule.
# Every other --undo here removes a resource the script created. This one would
# destroy data: because Cost Allocation has no backfill, disabling and re-enabling
# leaves a permanent, unrepairable hole in the customer's cost history, and the
# script cannot know whether the customer had it on before Frugal arrived.
undo_main() {
    echo
    print_warning "=== --undo is not available for GKE Cost Allocation ==="
    echo
    echo "Disabling Cost Allocation is not an undo. There is no backfill, so turning it"
    echo "off and back on later leaves a permanent gap in your cost history that cannot"
    echo "be repaired. This script also cannot know whether Cost Allocation was already"
    echo "enabled on a cluster before Frugal was onboarded, so it has nothing safe to"
    echo "restore to."
    echo
    echo "Nothing has been changed."

    discover_clusters

    local record project cluster location mode status cost_allocation found=false
    if [ ${#CLUSTER_RECORDS[@]} -gt 0 ]; then
        for record in "${CLUSTER_RECORDS[@]}"; do
            IFS='|' read -r project cluster location mode status cost_allocation <<< "${record}"
            if is_cost_allocation_enabled "${cost_allocation}"; then
                if [ "${found}" = false ]; then
                    echo
                    echo "Clusters that currently have Cost Allocation enabled:"
                    found=true
                fi
                echo "  ${project}/${cluster} (${location})"
            fi
        done
    fi

    if [ "${found}" = false ]; then
        echo
        echo "No cluster in the audited projects currently has Cost Allocation enabled."
    fi

    echo
    echo "If you are certain you want to disable it, do so explicitly - you will be asked"
    echo "to confirm each cluster individually:"
    echo "  $0 ${SERVICE_ACCOUNT_NAME} ${PROJECT_ID} --no-enable-cost-allocation"
    echo

    exit 0
}

# ─── Main ─────────────────────────────────────────────────────────────────────

run_audit() {
    discover_clusters
    render_cluster_table
    audit_monitoring_access
    audit_billing_export
    estimate_bigquery_cost
}

main() {
    if [ "${UNDO_MODE}" = true ]; then
        preflight
        undo_main
    fi

    print_info "Auditing GKE cost-analysis prerequisites for ${PROJECT_ID}..."
    preflight
    run_audit

    # --audit-only is strictly read-only: no offer, no prompts, no mutation.
    if [ "${AUDIT_ONLY}" = true ]; then
        display_summary
        exit 0
    fi

    local action="${COST_ALLOCATION_ACTION}"

    if [ -z "${action}" ]; then
        local missing
        missing=$(count_clusters_missing_cost_allocation)
        if [ "${missing}" -eq 0 ]; then
            display_summary
            exit 0
        fi
        # The offer must be invisible without a terminal, not merely defaulted:
        # a bare read at EOF is a silent set -e exit.
        if [ ! -t 0 ]; then
            display_summary
            exit 0
        fi
        echo
        if ! confirm "Enable GKE Cost Allocation on these ${missing} cluster(s) now? (y/N): "; then
            print_info "No changes made."
            display_summary
            exit 0
        fi
        action="enable"
    elif [ "${ASSUME_YES}" != true ] && [ ! -t 0 ]; then
        print_error "No terminal is attached, so the per-cluster confirmations cannot be shown."
        print_error "Re-run with --yes to apply without prompting, or --audit-only to just audit."
        exit 1
    fi

    if [ "${action}" = "disable" ]; then
        echo
        print_warning "Disabling GKE Cost Allocation is not reversible in effect: there is no"
        print_warning "backfill, so the period it is off is permanently missing from your cost"
        print_warning "history even if you turn it back on later."
    fi

    select_pending_clusters "${action}"

    if [ ${#PENDING_CLUSTERS[@]} -eq 0 ]; then
        echo
        print_info "No clusters need this change."
        display_summary
        exit 0
    fi

    apply_cost_allocation "${action}"

    local outcome_rc=0
    report_cluster_outcomes || outcome_rc=$?

    display_summary

    # In the default audit-then-offer flow (including the flow frugal-gcp-setup.sh
    # chains into) we always exit 0 so the parent script is never aborted. Only an
    # explicit --enable-cost-allocation / --no-enable-cost-allocation run, which is
    # never the chained path, reports failure through its exit code.
    if [ -n "${COST_ALLOCATION_ACTION}" ] && [ "${outcome_rc}" -ne 0 ]; then
        exit 1
    fi
    exit 0
}

parse_arguments "$@"
main
