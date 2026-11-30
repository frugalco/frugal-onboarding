#!/bin/bash

# Script to configure Azure with read-only access to various services for monitoring and cost analysis
# Supports both a service principal with a client secret and Workload Identity Federation (WIF)
# Usage: ./frugal-azure-setup.sh <app-name> <subscription-id> [options]
#
# Concept mapping from the AWS script (frugal-aws-setup.sh):
#   AWS account            -> Azure subscription (cost/resource boundary)
#   AWS Organizations      -> Entra ID tenant + management groups
#   IAM role (WIF)         -> App registration + service principal + federated identity credential
#   IAM user + access keys -> App registration + service principal + client secret
#   Managed policies       -> Built-in Azure RBAC roles (Reader, Cost Management Reader, ...)
#   Custom policy          -> Custom RBAC role definition (FrugalExtendedReadOnly)
#   AssumeRole chaining    -> Not needed: one service principal is tenant-wide, roles are
#                             assigned per subscription

set -euo pipefail

# Frugal GCP Workload Identity Federation configuration
# GCP service account will be passed as parameter
# Get this from the Frugal UI: Setup → Azure Integration → Copy the trusted service account
FRUGAL_OIDC_ISSUER="https://accounts.google.com"
# Default audience Entra ID expects on tokens exchanged through a federated identity credential
FRUGAL_FIC_AUDIENCE="api://AzureADTokenExchange"
FRUGAL_FIC_NAME="frugal-gcp-wif"
EXTENDED_ROLE_NAME="FrugalExtendedReadOnly"
CLIENT_SECRET_DISPLAY_NAME="frugal-azure-setup"
CLIENT_SECRET_YEARS=2
# Durable ownership marker stamped on the app registration's Graph tags. The script
# refuses to modify or delete a same-named app that does not carry it.
FRUGAL_OWNERSHIP_TAG="CreatedBy:frugal-azure-setup"

# Regex helpers (kept in variables for bash 3.2 compatibility on macOS)
GUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
WIF_WITH_SUBJECT_RE='^(.+@.+\.iam\.gserviceaccount\.com):([0-9]+)$'
# App name is used as an Entra ID display name, in file paths and inside JSON payloads
APP_NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Private temp dir for transient JSON payloads; removed on any exit
FRUGAL_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/frugal-azure-setup.XXXXXX")
trap 'rm -rf "$FRUGAL_TMPDIR"' EXIT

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
    echo "Usage: $0 <app-name> <subscription-id> [options]"
    echo ""
    echo "Options:"
    echo "  --wif <sa-email:subject-id>          Set up Workload Identity Federation (recommended)"
    echo "  --additional-subscriptions <ids>     Comma-separated subscription IDs"
    echo "  --tenant-subscriptions <filter>      Auto-discover subscriptions in the tenant"
    echo "  --tenant <tenant-id>                 Verify the CLI is signed in to this tenant"
    echo "  --undo                               Remove app registration, role assignments and"
    echo "                                       associated resources"
    echo "  [credentials-file]                   Path for credentials file (client secret mode)"
    echo ""
    echo "WIF format:"
    echo "  service-account@project.iam.gserviceaccount.com:SUBJECT_ID"
    echo "  Example: frugal-sa@sample-123456.iam.gserviceaccount.com:107454444650754356467"
    echo ""
    echo "Additional subscriptions format (simplified):"
    echo "  - Just subscription IDs:  'aaaaaaaa-....,bbbbbbbb-....'"
    echo "  - Must belong to the same Entra ID tenant as the primary subscription"
    echo "  - No AssumeRole equivalent is needed: one service principal is tenant-wide"
    echo ""
    echo "Tenant discovery filters:"
    echo "  - all                     All enabled subscriptions you can see in the tenant"
    echo "  - mg:<management-group>   Subscriptions under a management group (recursive)"
    echo "  - Name=*pattern*          Filter by subscription name (supports wildcards)"
    echo "  - State=Enabled           Filter by subscription state"
    echo ""
    echo "Examples:"
    echo "  Single subscription with WIF:"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 \\"
    echo "       --wif frugal-sa@project.iam.gserviceaccount.com:107454444650754356467"
    echo ""
    echo "  Multiple subscriptions with WIF (manual list):"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 \\"
    echo "       --wif frugal-sa@project.iam.gserviceaccount.com:107454444650754356467 \\"
    echo "       --additional-subscriptions '11111111-...,22222222-...'"
    echo ""
    echo "  All subscriptions in the tenant:"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 \\"
    echo "       --wif frugal-sa@project.iam.gserviceaccount.com:107454444650754356467 \\"
    echo "       --tenant-subscriptions all"
    echo ""
    echo "  Production subscriptions only:"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 \\"
    echo "       --wif frugal-sa@project.iam.gserviceaccount.com:107454444650754356467 \\"
    echo "       --tenant-subscriptions 'Name=*-prod*'"
    echo ""
    echo "  Service principal with client secret (also supports multi-subscription):"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 \\"
    echo "       --additional-subscriptions '11111111-...,22222222-...'"
    echo ""
    echo "  Undo (remove resources):"
    echo "    $0 frugal-readonly 00000000-0000-0000-0000-000000000000 --undo"
    echo ""
    echo "Get service account email and subject ID from: Frugal UI → Setup → Azure Integration"
    echo "Prerequisites: Owner, User Access Administrator or Role Based Access Control Administrator"
    echo "               on every subscription (custom-role creation additionally needs"
    echo "               Microsoft.Authorization/roleDefinitions/write — Owner/UAA recommended),"
    echo "               and permission to create app registrations in the Entra ID tenant"
}

# Check if required arguments are provided
if [ $# -lt 2 ]; then
    print_error "Insufficient arguments"
    show_usage
    exit 1
fi

APP_NAME="$1"
SUBSCRIPTION_ID=$(echo "$2" | tr '[:upper:]' '[:lower:]')

# Validate app name (used as display name, file-path prefix and in JSON payloads)
if ! [[ "$APP_NAME" =~ $APP_NAME_RE ]]; then
    print_error "Invalid app name '$APP_NAME'."
    print_error "Use 1-64 characters: letters, digits, '.', '_' or '-', starting with a letter or digit."
    exit 1
fi

# Validate subscription ID (should be a GUID)
if ! [[ "$SUBSCRIPTION_ID" =~ $GUID_RE ]]; then
    print_error "Invalid Azure subscription ID. Must be a GUID (e.g. 00000000-0000-0000-0000-000000000000)."
    exit 1
fi

# Initialize variables
FRUGAL_GCP_SERVICE_ACCOUNT=""
FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID=""
ADDITIONAL_SUBSCRIPTIONS=()
TENANT_FILTER=""
EXPECTED_TENANT_ID=""
UNDO_MODE=false
WIF_MODE=false
CREDENTIALS_FILE=""
FAILED_SUBSCRIPTIONS=()       # subscriptions whose setup finished with errors
UNDO_ASSIGNMENTS_JSON="[]"    # every role assignment held by the SP, found during --undo
UNDO_OWNED_JSON="[]"          # the subset created by this script (Frugal roles at subscription scope)
UNDO_UNOWNED_JSON="[]"        # everything else — never deleted by this script
UNDO_ASSIGNMENTS_COMPLETE=true
UNDO_REMOVAL_FAILED=0         # owned assignments whose deletion failed during --undo

# Identity state (populated during execution)
TENANT_ID=""
SUBSCRIPTION_NAME=""
CURRENT_USER_NAME=""
CURRENT_USER_TYPE=""
ACCOUNT_LIST_JSON="[]"
APP_JUST_CREATED=false
APP_OWNED=false      # true when the app carries the FRUGAL_OWNERSHIP_TAG Graph tag
APP_ID=""            # Application (client) ID
APP_OBJECT_ID=""     # Application object ID
SP_OBJECT_ID=""      # Service principal object ID (used for role assignments)

# Parse arguments
shift 2  # Remove first two args (app-name and subscription-id)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --undo)
            UNDO_MODE=true
            shift
            ;;
        --wif)
            WIF_MODE=true
            if [ $# -lt 2 ]; then
                print_error "GCP service account required after --wif"
                print_error "Get this from the Frugal UI: Setup → Azure Integration"
                show_usage
                exit 1
            fi
            wif_param="$2"

            # Required format: email:subject-id. The subject ID is the service account's numeric
            # unique ID — a value derived from the email can never match the Google token's
            # 'sub' claim, so no legacy fallback is offered.
            if [[ "$wif_param" =~ $WIF_WITH_SUBJECT_RE ]]; then
                FRUGAL_GCP_SERVICE_ACCOUNT="${BASH_REMATCH[1]}"
                FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID="${BASH_REMATCH[2]}"
            else
                print_error "Invalid service account format: $wif_param"
                print_error "Expected format: service-account@project.iam.gserviceaccount.com:subject-id"
                print_error "The subject ID is the numeric unique ID of the GCP service account."
                print_error "Example: frugal-sa@project.iam.gserviceaccount.com:107454444650754356467"
                print_error ""
                print_error "Get both values from the Frugal UI: Setup → Azure Integration"
                exit 1
            fi
            shift 2
            ;;
        --tenant)
            if [ $# -lt 2 ]; then
                print_error "Missing tenant ID after --tenant"
                exit 1
            fi
            EXPECTED_TENANT_ID=$(echo "$2" | tr '[:upper:]' '[:lower:]')
            if ! [[ "$EXPECTED_TENANT_ID" =~ $GUID_RE ]]; then
                print_error "Invalid tenant ID after --tenant. Must be a GUID."
                exit 1
            fi
            shift 2
            ;;
        --tenant-subscriptions)
            if [ $# -lt 2 ] || [[ -z "$2" ]]; then
                print_error "Filter required after --tenant-subscriptions (all, mg:<id>, Name=pattern, State=Enabled)"
                exit 1
            fi
            TENANT_FILTER="$2"
            shift 2
            ;;
        --additional-subscriptions)
            if [ $# -lt 2 ]; then
                print_error "Missing subscription list after --additional-subscriptions"
                exit 1
            fi
            IFS=',' read -ra sub_specs <<< "$2"
            # Parse each subscription specification (format: subscription-id only)
            for spec in "${sub_specs[@]}"; do
                # Trim whitespace and normalise case
                spec=$(echo "$spec" | xargs | tr '[:upper:]' '[:lower:]')
                [ -z "$spec" ] && continue

                if [[ "$spec" =~ $GUID_RE ]]; then
                    # Skip the primary subscription if it was listed by mistake
                    if [ "$spec" = "$SUBSCRIPTION_ID" ]; then
                        print_warning "Ignoring primary subscription listed in --additional-subscriptions: $spec"
                        continue
                    fi
                    ADDITIONAL_SUBSCRIPTIONS+=("$spec")
                else
                    print_error "Invalid additional subscription specification: $spec"
                    print_error "Expected format: 00000000-0000-0000-0000-000000000000 (subscription GUID)"
                    print_error "Multiple subscriptions: 'aaaaaaaa-...,bbbbbbbb-...,cccccccc-...'"
                    exit 1
                fi
            done
            shift 2
            ;;
        -*)
            print_error "Unknown option: $1"
            show_usage
            exit 1
            ;;
        *)
            # Credentials file path (client secret mode)
            if [ -n "$CREDENTIALS_FILE" ]; then
                print_error "Unexpected extra argument: $1 (credentials file already set to '$CREDENTIALS_FILE')"
                exit 1
            fi
            CREDENTIALS_FILE="$1"
            shift
            ;;
    esac
done

# Set default credentials path if not specified (client secret mode and --undo use it)
if [[ -z "$CREDENTIALS_FILE" ]] && { [ "$UNDO_MODE" = true ] || [ "$WIF_MODE" = false ]; }; then
    CREDENTIALS_FILE="${APP_NAME}-credentials.json"
fi

# Define read-only built-in Azure RBAC roles with descriptions
# Format: "role_name|description"
# Both WIF and client secret modes get the same base permissions
READONLY_ROLES_WITH_DESC=(
    # Comprehensive read-only access (*/read on every resource provider)
    "Reader|Read-only access to all resources (VMs, Storage, SQL, AKS, Functions, OpenAI...)"
    # Cost Management: usage, budgets, reservation recommendations, Advisor recommendations
    "Cost Management Reader|Read-only access to cost/usage data, budgets and reservation recommendations"
    # Billing: invoices, billing periods, price sheets
    "Billing Reader|Read-only access to billing information, invoices and price sheets"
    # Azure Monitor: metrics, alerts, diagnostic settings, Application Insights.
    # NOTE: the built-in role also carries Microsoft.Support/* (create/update support
    # tickets) — disclosed here and in the README's Security Features section.
    "Monitoring Reader|Azure Monitor metrics, alerts, diag settings, App Insights (+ support tickets)"
    # Log Analytics: KQL queries against workspaces (log samples, Functions memory analysis,
    # Azure Monitor Logs cost attribution via Usage / _BilledSize).
    # NOTE: the built-in role also carries workspaces/jobs/export/action (workspace data
    # export) and Microsoft.Support/* (create/update support tickets) — disclosed here
    # and in the README's Security Features section.
    "Log Analytics Reader|KQL, Usage / _BilledSize log costs (also grants export jobs and support tickets)"
    # Azure Monitor workspaces (managed Prometheus): PromQL reads for the per-metric cost
    # breakdown. Data-plane role (Microsoft.Monitor/accounts/data/metrics/read).
    "Monitoring Data Reader|PromQL reads on Azure Monitor workspaces (managed Prometheus per-metric costs)"
)

# Extract just the role names for easy access
READONLY_ROLES=()
for role_desc in "${READONLY_ROLES_WITH_DESC[@]}"; do
    READONLY_ROLES+=("${role_desc%%|*}")
done

# Function to check if Azure CLI is installed
check_az_cli() {
    if ! command -v az &> /dev/null; then
        print_error "Azure CLI is not installed. Please install it first:"
        echo "  https://learn.microsoft.com/cli/azure/install-azure-cli"
        exit 1
    fi

    # Keep CLI output machine-readable: no colours, no progress bars, warnings suppressed
    export AZURE_CORE_ONLY_SHOW_ERRORS=true
    export AZURE_CORE_NO_COLOR=true
    export AZURE_CORE_DISABLE_PROGRESS_BAR=true
    # Some az installs print Python DeprecationWarning/ResourceWarning lines to stderr on every
    # call; silence them so they can never leak into output we parse as JSON.
    export PYTHONWARNINGS=ignore
}

# Run an az command keeping stdout (JSON) separate from stderr (warnings/errors), so that
# CLI diagnostics can never corrupt JSON we hand to jq. Sets AZ_STDOUT / AZ_STDERR and
# returns the command's exit code.
AZ_STDOUT=""
AZ_STDERR=""
az_capture() {
    local stderr_file rc=0
    stderr_file=$(mktemp)
    AZ_STDOUT=$(az "$@" 2>"$stderr_file") || rc=$?
    AZ_STDERR=$(cat "$stderr_file")
    rm -f "$stderr_file"
    return $rc
}

# Function to check if jq is installed
check_jq() {
    if ! command -v jq &> /dev/null; then
        print_error "jq is not installed. This script requires jq for JSON parsing."
        echo ""
        echo "Install jq:"
        echo "  macOS:   brew install jq"
        echo "  Ubuntu:  sudo apt-get install jq"
        echo "  CentOS:  sudo yum install jq"
        echo "  Windows: Download from https://jqlang.github.io/jq/download/"
        echo ""
        echo "Or visit: https://jqlang.github.io/jq/download/"
        exit 1
    fi
}

# Function to check if user is authenticated
check_auth() {
    local account_json
    if ! account_json=$(az account show -o json 2>/dev/null); then
        print_error "Azure CLI is not authenticated. Please run:"
        echo "  az login"
        echo "or, for a specific tenant:"
        echo "  az login --tenant <tenant-id>"
        exit 1
    fi

    TENANT_ID=$(echo "$account_json" | jq -r '.tenantId' | tr '[:upper:]' '[:lower:]')
    CURRENT_USER_NAME=$(echo "$account_json" | jq -r '.user.name // "unknown"')
    CURRENT_USER_TYPE=$(echo "$account_json" | jq -r '.user.type // "unknown"')
    local current_subscription
    current_subscription=$(echo "$account_json" | jq -r '.id' | tr '[:upper:]' '[:lower:]')

    # Verify we're operating in the expected tenant
    if [ -n "$EXPECTED_TENANT_ID" ] && [ "$TENANT_ID" != "$EXPECTED_TENANT_ID" ]; then
        print_error "Current tenant ($TENANT_ID) doesn't match specified tenant ($EXPECTED_TENANT_ID)"
        print_info "Please sign in to the correct tenant: az login --tenant $EXPECTED_TENANT_ID"
        exit 1
    fi

    # Cache the subscription list (only subscriptions visible to the signed-in identity)
    ACCOUNT_LIST_JSON=$(az account list -o json 2>/dev/null || echo "[]")

    # Verify we can access the specified subscription and that it lives in this tenant.
    # Unlike the AWS CLI, every az command in this script passes --subscription explicitly,
    # so the CLI's default subscription is never changed.
    local target_json
    target_json=$(echo "$ACCOUNT_LIST_JSON" | jq --arg id "$SUBSCRIPTION_ID" '[.[] | select((.id | ascii_downcase) == $id)] | .[0] // empty')
    if [ -z "$target_json" ]; then
        print_error "Subscription $SUBSCRIPTION_ID is not visible to the signed-in identity ($CURRENT_USER_NAME)"
        print_info "Subscriptions you can access:"
        az account list --query '[].{Name:name, SubscriptionId:id, Tenant:tenantId, State:state}' -o table 2>/dev/null || true
        print_info "If the subscription was created recently, refresh the list: az account list --refresh"
        exit 1
    fi

    local target_tenant
    target_tenant=$(echo "$target_json" | jq -r '.tenantId' | tr '[:upper:]' '[:lower:]')
    if [ "$target_tenant" != "$TENANT_ID" ]; then
        print_error "Subscription $SUBSCRIPTION_ID belongs to tenant $target_tenant, but you are signed in to $TENANT_ID"
        print_info "Sign in to the subscription's tenant: az login --tenant $target_tenant"
        exit 1
    fi

    SUBSCRIPTION_NAME=$(echo "$target_json" | jq -r '.name')
    if [ "$current_subscription" != "$SUBSCRIPTION_ID" ]; then
        print_info "CLI default subscription is $current_subscription; this script targets $SUBSCRIPTION_ID explicitly"
    fi
    print_info "Signed in as $CURRENT_USER_NAME ($CURRENT_USER_TYPE) in tenant $TENANT_ID"
}

# Function to look up a subscription's display name from the cached list
get_subscription_name() {
    local sub_id="$1"
    echo "$ACCOUNT_LIST_JSON" | jq -r --arg id "$sub_id" '.[] | select((.id | ascii_downcase) == $id) | .name' 2>/dev/null | head -1
}

# Function to get the object ID of the signed-in identity (user or service principal)
# Used only for best-effort permission pre-checks; returns empty if it cannot be determined.
get_current_principal_object_id() {
    case "$CURRENT_USER_TYPE" in
        user)
            az ad signed-in-user show --query id -o tsv 2>/dev/null || true
            ;;
        servicePrincipal)
            az ad sp show --id "$CURRENT_USER_NAME" --query id -o tsv 2>/dev/null || true
            ;;
        *)
            echo ""
            ;;
    esac
}

# Function to check whether the signed-in identity can assign roles in a subscription
# Returns 0 if Owner / User Access Administrator / RBAC Administrator is found,
# 1 if not found, 2 if the check could not be performed.
has_role_assignment_rights() {
    local sub_id="$1"
    local principal_id
    principal_id=$(get_current_principal_object_id)
    if [ -z "$principal_id" ]; then
        return 2
    fi

    local matches
    matches=$(az role assignment list \
        --assignee "$principal_id" \
        --scope "/subscriptions/${sub_id}" \
        --include-inherited \
        --include-groups \
        --subscription "$sub_id" \
        --query "[?roleDefinitionName=='Owner' || roleDefinitionName=='User Access Administrator' || roleDefinitionName=='Role Based Access Control Administrator'] | length(@)" \
        -o tsv 2>/dev/null) || return 2

    if [ "${matches:-0}" -gt 0 ]; then
        return 0
    fi
    return 1
}

# Function to explain billing-scope visibility for multi-subscription setups
# Azure RBAC on subscriptions exposes each subscription's costs. Invoice-level data for an
# Enterprise Agreement / Microsoft Customer Agreement lives at the billing account scope,
# which uses separate billing roles that cannot be granted with subscription RBAC.
check_billing_scope() {
    # Only relevant when we're doing multi-subscription setup
    if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -eq 0 ]] && [[ -z "$TENANT_FILTER" ]]; then
        return 0  # Single subscription setup, no need to check
    fi

    local billing_accounts
    billing_accounts=$(az billing account list --query '[].{name:name, displayName:displayName, type:agreementType}' -o json 2>/dev/null || echo "[]")
    local count
    count=$(echo "$billing_accounts" | jq 'length' 2>/dev/null || echo 0)

    print_warning "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    print_warning "ℹ️  Multi-subscription cost visibility"
    print_warning ""
    print_warning "Roles are assigned per subscription. Frugal will see the costs of every"
    print_warning "subscription configured by this script."
    print_warning ""
    print_warning "Invoice-level (billing account) data for EA/MCA agreements is NOT covered by"
    print_warning "subscription RBAC. To expose it, grant the service principal a billing role"
    print_warning "(e.g. 'Billing account reader') in the Azure portal → Cost Management + Billing."
    if [ "$count" -gt 0 ]; then
        print_warning ""
        print_warning "Billing accounts visible to you:"
        echo "$billing_accounts" | jq -r '.[] | "  • \(.displayName // .name) (\(.type // "unknown")) — \(.name)"' | while read -r line; do
            print_warning "$line"
        done
    fi
    print_warning "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
}

# Pre-check: verify the signed-in identity can assign roles in an additional subscription
verify_subscription_access() {
    local test_sub_id="$1"

    # Show current identity so the customer can verify they're using the right credentials
    print_info "Current identity: $CURRENT_USER_NAME ($CURRENT_USER_TYPE, tenant: $TENANT_ID)"
    print_info "Verifying access to subscription: $test_sub_id"

    local problem=""
    local sub_json
    sub_json=$(echo "$ACCOUNT_LIST_JSON" | jq --arg id "$test_sub_id" '[.[] | select((.id | ascii_downcase) == $id)] | .[0] // empty')
    if [ -z "$sub_json" ]; then
        problem="Subscription is not visible to the signed-in identity"
    else
        local sub_tenant
        sub_tenant=$(echo "$sub_json" | jq -r '.tenantId' | tr '[:upper:]' '[:lower:]')
        if [ "$sub_tenant" != "$TENANT_ID" ]; then
            problem="Subscription belongs to tenant $sub_tenant, not the signed-in tenant $TENANT_ID"
        else
            local rc=0
            has_role_assignment_rights "$test_sub_id" || rc=$?
            if [ $rc -eq 0 ]; then
                print_info "✓ Subscription access verified (role-assignment rights found)"
                echo
                return 0
            elif [ $rc -eq 2 ]; then
                print_warning "Could not verify role-assignment rights (Microsoft Graph lookup unavailable); continuing"
                echo
                return 0
            else
                problem="No Owner / User Access Administrator / RBAC Administrator assignment found for $CURRENT_USER_NAME"
            fi
        fi
    fi

    echo
    print_error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    print_error "Subscription access check failed"
    print_error ""
    print_error "  Identity:      $CURRENT_USER_NAME"
    print_error "  Subscription:  $test_sub_id"
    print_error "  Problem:       $problem"
    print_error ""
    print_error "Common causes:"
    print_error "  1. Wrong Azure credentials — verify with: az account show"
    print_error "  2. The subscription is in a different Entra ID tenant (cross-tenant setups need"
    print_error "     a separate run of this script after 'az login --tenant <other-tenant>')"
    print_error "  3. You need Owner, User Access Administrator or Role Based Access Control"
    print_error "     Administrator on the subscription to assign roles"
    print_error "     (PIM-eligible roles must be activated first)"
    print_error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    read -p "Do you want to continue anyway? Some subscriptions may still succeed. (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        print_info "Setup cancelled. Please fix the credentials/permissions and re-run."
        exit 0
    fi
    echo
}

# Function to refresh the cached subscription list from ARM so recently created
# subscriptions show up. Must be called directly (not in a command substitution)
# so the ACCOUNT_LIST_JSON global survives.
refresh_account_list() {
    local subs_json
    if ! subs_json=$(az account list --refresh -o json 2>/dev/null); then
        print_error "Cannot refresh the subscription list"
        print_error "Ensure you are signed in: az login --tenant $TENANT_ID"
        return 1
    fi
    ACCOUNT_LIST_JSON="$subs_json"
}

# Function to discover subscriptions in the tenant
discover_tenant_subscriptions() {
    local filter="$1"
    local discovered=()

    # Send info messages to stderr so they don't interfere with the subscription list output
    print_info "Discovering subscriptions in tenant ${TENANT_ID}..." >&2

    # NOTE: the caller must run refresh_account_list first (in the parent shell) — this
    # function runs inside a command substitution, so it cannot update globals itself.
    # Only subscriptions in the signed-in tenant can be configured with this service principal
    local tenant_subs
    tenant_subs=$(echo "$ACCOUNT_LIST_JSON" | jq --arg t "$TENANT_ID" '[.[] | select((.tenantId | ascii_downcase) == $t)]')

    local ids=""
    case "$filter" in
        all)
            # All enabled subscriptions
            print_info "Discovering all enabled subscriptions in tenant..." >&2
            ids=$(echo "$tenant_subs" | jq -r '.[] | select(.state == "Enabled") | .id')
            ;;
        mg:*)
            # Specific management group (recursive)
            local mg_id="${filter#mg:}"
            print_info "Discovering subscriptions in management group: $mg_id..." >&2
            local mg_json
            if ! mg_json=$(az account management-group show --name "$mg_id" --expand --recurse -o json 2>/dev/null); then
                print_error "Cannot read management group '$mg_id'" >&2
                print_error "Ensure it exists and you have Microsoft.Management/managementGroups/read" >&2
                return 1
            fi
            local mg_sub_ids
            mg_sub_ids=$(echo "$mg_json" | jq -r '[.. | objects | select(.type? == "/subscriptions") | .name] | unique | .[]')
            # Keep only subscriptions the signed-in identity can actually see
            local mg_id_line
            for mg_id_line in $mg_sub_ids; do
                local visible
                visible=$(echo "$tenant_subs" | jq -r --arg id "$mg_id_line" '.[] | select((.id | ascii_downcase) == ($id | ascii_downcase) and .state == "Enabled") | .id')
                if [ -n "$visible" ]; then
                    ids="${ids}${visible}"$'\n'
                else
                    print_warning "  Skipping $mg_id_line (not visible to the signed-in identity or not enabled)" >&2
                fi
            done
            ;;
        Name=*)
            # Filter by subscription name pattern
            local pattern="${filter#Name=}"
            print_info "Discovering subscriptions matching name pattern: $pattern..." >&2
            # Convert wildcard to regex
            pattern="${pattern//\*/.*}"
            ids=$(echo "$tenant_subs" | jq -r --arg p "^${pattern}$" '.[] | select(.state == "Enabled") | select(.name | test($p; "i")) | .id')
            ;;
        State=*)
            # Filter by state
            local state="${filter#State=}"
            print_info "Discovering subscriptions with state: $state..." >&2
            ids=$(echo "$tenant_subs" | jq -r --arg s "$state" '.[] | select((.state | ascii_downcase) == ($s | ascii_downcase)) | .id')
            ;;
        *)
            print_error "Invalid tenant filter: $filter" >&2
            print_error "Valid formats: all, mg:<management-group-id>, Name=pattern, State=Enabled" >&2
            return 1
            ;;
    esac

    # Normalise, de-duplicate and filter out the primary subscription
    local id
    for id in $(echo "$ids" | tr '[:upper:]' '[:lower:]' | sort -u); do
        [ -z "$id" ] && continue
        [ "$id" = "$SUBSCRIPTION_ID" ] && continue
        discovered+=("$id")
    done

    if [ ${#discovered[@]} -eq 0 ]; then
        print_warning "No additional subscriptions discovered" >&2
        return 0
    fi

    print_info "Discovered ${#discovered[@]} additional subscription(s)" >&2
    for id in "${discovered[@]}"; do
        print_info "  - $id ($(get_subscription_name "$id"))" >&2
    done

    # Return via echo to stdout (only subscription IDs, everything else went to stderr)
    echo "${discovered[@]}"
}

# Function to locate the app registration by display name and populate APP_ID / APP_OBJECT_ID / SP_OBJECT_ID
# Returns 0 if found, 1 if not found. Exits on ambiguous matches.
find_app() {
    local apps_json
    if ! apps_json=$(az ad app list --display-name "$APP_NAME" -o json 2>/dev/null); then
        print_error "Cannot query Entra ID applications (Microsoft Graph)"
        print_error "Check your session: az account show / az login --tenant $TENANT_ID"
        exit 1
    fi
    # --display-name is a prefix match; keep exact matches only
    local matches
    matches=$(echo "$apps_json" | jq --arg n "$APP_NAME" '[.[] | select(.displayName == $n)]')
    local count
    count=$(echo "$matches" | jq 'length')

    if [ "$count" -eq 0 ]; then
        APP_ID=""; APP_OBJECT_ID=""; SP_OBJECT_ID=""
        return 1
    fi
    if [ "$count" -gt 1 ]; then
        print_error "Found $count app registrations named '${APP_NAME}' — display names are not unique in Entra ID"
        print_error "Please delete the duplicates or choose a different app name:"
        echo "$matches" | jq -r '.[] | "  appId: \(.appId)  objectId: \(.id)  created: \(.createdDateTime // "unknown")"'
        exit 1
    fi

    APP_ID=$(echo "$matches" | jq -r '.[0].appId')
    APP_OBJECT_ID=$(echo "$matches" | jq -r '.[0].id')
    APP_OWNED=$(echo "$matches" | jq -r --arg t "$FRUGAL_OWNERSHIP_TAG" '(.[0].tags // []) | index($t) != null')
    SP_OBJECT_ID=$(az ad sp show --id "$APP_ID" --query id -o tsv 2>/dev/null || true)
    return 0
}

# The app matching APP_NAME exists but lacks the ownership tag: explain and refuse.
# Mutating (or deleting) an app the script did not create could hijack or destroy a
# customer's unrelated application.
refuse_unowned_app() {
    print_error "An app registration named '${APP_NAME}' already exists (client ID: ${APP_ID})"
    print_error "but does not carry the '${FRUGAL_OWNERSHIP_TAG}' ownership tag, so it was"
    print_error "probably not created by this script. Refusing to modify or delete it."
    print_error ""
    print_error "Options:"
    print_error "  - Choose a different app name, or"
    print_error "  - If this app really is Frugal's, mark it as script-owned:"
    print_error "      az rest --method PATCH --url https://graph.microsoft.com/v1.0/applications/${APP_OBJECT_ID} \\"
    print_error "        --headers Content-Type=application/json \\"
    print_error "        --body '{\"tags\":[\"FrugalIntegration\",\"${FRUGAL_OWNERSHIP_TAG}\"]}'"
}

# Function to check whether the Frugal federated identity credential exists.
# Returns 0 if present, 1 if absent, 2 if the query failed (unknown — callers must
# not treat this the same as "absent").
federated_credential_exists() {
    [ -n "$APP_OBJECT_ID" ] || return 1
    local count
    if ! count=$(az ad app federated-credential list --id "$APP_OBJECT_ID" \
        --query "[?name=='${FRUGAL_FIC_NAME}'] | length(@)" -o tsv 2>/dev/null); then
        return 2
    fi
    [ "${count:-0}" -gt 0 ]
}

# Function to create the federated identity credential parameters for WIF
# Entra ID validates the Google-issued ID token against these values:
#   issuer   -> token's iss claim (https://accounts.google.com)
#   subject  -> token's sub claim (numeric unique ID of the GCP service account)
#   audience -> token's aud claim (api://AzureADTokenExchange, the Entra ID default)
create_wif_credential_parameters() {
    jq -n \
        --arg name "$FRUGAL_FIC_NAME" \
        --arg issuer "$FRUGAL_OIDC_ISSUER" \
        --arg subject "$FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID" \
        --arg audience "$FRUGAL_FIC_AUDIENCE" \
        --arg desc "Frugal GCP service account ${FRUGAL_GCP_SERVICE_ACCOUNT} (Workload Identity Federation)" \
        '{name: $name, issuer: $issuer, subject: $subject, description: $desc, audiences: [$audience]}'
}

# Function to tag the app registration so it is identifiable in Entra ID (best-effort)
tag_app_registration() {
    local body="{\"tags\":[\"FrugalIntegration\",\"${FRUGAL_OWNERSHIP_TAG}\"],\"notes\":\"Read-only access for Frugal monitoring and cost analysis. Created by frugal-azure-setup.sh\"}"
    local attempt=1
    while true; do
        local output rc=0
        output=$(az rest --method PATCH \
            --url "https://graph.microsoft.com/v1.0/applications/${APP_OBJECT_ID}" \
            --headers "Content-Type=application/json" \
            --body "$body" 2>&1) || rc=$?
        if [ $rc -eq 0 ]; then
            return 0
        fi
        # A just-created app may not be readable by object ID yet; wait a little and retry
        if echo "$output" | grep -qiE "Request_ResourceNotFound|does not exist" && [ $attempt -lt 6 ]; then
            sleep 10
            attempt=$((attempt + 1))
        else
            print_warning "Could not tag the app registration with the '${FRUGAL_OWNERSHIP_TAG}' ownership marker."
            print_warning "Re-runs and --undo REFUSE to touch untagged apps — tag it manually:"
            print_warning "  az rest --method PATCH --url https://graph.microsoft.com/v1.0/applications/${APP_OBJECT_ID} --headers Content-Type=application/json --body '{\"tags\":[\"FrugalIntegration\",\"${FRUGAL_OWNERSHIP_TAG}\"]}'"
            return 0
        fi
    done
}

# Function to create the app registration (shared by WIF and client secret modes)
create_app_registration() {
    print_info "Creating app registration '${APP_NAME}'..."

    if find_app; then
        if [ "$APP_OWNED" != true ]; then
            refuse_unowned_app
            return 1
        fi
        print_info "App registration '${APP_NAME}' already exists (client ID: ${APP_ID}) - will check and add missing roles"
        return 0
    fi

    local rc=0
    az_capture ad app create \
        --display-name "$APP_NAME" \
        --sign-in-audience AzureADMyOrg \
        -o json || rc=$?
    local create_output="$AZ_STDOUT"

    if [ $rc -ne 0 ]; then
        print_error "Failed to create app registration"
        print_error "$AZ_STDERR"
        print_error ""
        print_error "You need permission to register applications in the tenant"
        print_error "(Application Developer role, or 'Users can register applications' enabled)"
        return 1
    fi

    APP_ID=$(echo "$create_output" | jq -r '.appId')
    APP_OBJECT_ID=$(echo "$create_output" | jq -r '.id')
    if [ -z "$APP_ID" ] || [ "$APP_ID" = "null" ]; then
        print_error "Failed to parse app registration response"
        print_error "$create_output"
        return 1
    fi

    APP_JUST_CREATED=true
    print_info "App registration created successfully (client ID: ${APP_ID})"
}

# Function to create the service principal for the app registration
create_service_principal() {
    print_info "Creating service principal for '${APP_NAME}'..."

    if [ -n "$SP_OBJECT_ID" ]; then
        print_info "Service principal already exists (object ID: ${SP_OBJECT_ID})"
        return 0
    fi

    # Retry loop to handle Entra ID eventual consistency — a newly created application can
    # take a minute or more to replicate. Until then Graph answers either with a 404
    # (Request_ResourceNotFound) or with a 400 "does not reference a valid application object".
    local max_retries=12
    local retry_delay=10
    local attempt=1
    while true; do
        local rc=0
        az_capture ad sp create --id "$APP_ID" -o json || rc=$?
        local create_output="$AZ_STDERR"

        if [ $rc -eq 0 ]; then
            SP_OBJECT_ID=$(echo "$AZ_STDOUT" | jq -r '.id')
            print_info "Service principal created successfully (object ID: ${SP_OBJECT_ID})"
            return 0
        fi

        if echo "$create_output" | grep -qi "already exists"; then
            SP_OBJECT_ID=$(az ad sp show --id "$APP_ID" --query id -o tsv 2>/dev/null || true)
            if [ -n "$SP_OBJECT_ID" ]; then
                print_info "Service principal already exists (object ID: ${SP_OBJECT_ID})"
                return 0
            fi
        fi

        if echo "$create_output" | grep -qiE "not found|does not exist|doesn't exist|Request_ResourceNotFound|does not reference a valid application" && [ $attempt -lt $max_retries ]; then
            print_info "Application not yet replicated (Entra ID eventual consistency) — retrying in ${retry_delay}s (attempt $attempt/$max_retries)..."
            sleep "$retry_delay"
            attempt=$((attempt + 1))
        else
            print_error "Failed to create service principal"
            print_error "$create_output"
            return 1
        fi
    done
}

# Function to create (or update) the federated identity credential for WIF
create_federated_credential() {
    print_info "Configuring federated identity credential '${FRUGAL_FIC_NAME}' for Workload Identity Federation..."

    local existing
    if ! existing=$(az ad app federated-credential list --id "$APP_OBJECT_ID" -o json 2>/dev/null); then
        print_error "Could not list the app's federated identity credentials"
        print_error "Cannot safely decide between create and update — fix Microsoft Graph access and re-run"
        return 1
    fi
    local current
    current=$(echo "$existing" | jq --arg n "$FRUGAL_FIC_NAME" '[.[] | select(.name == $n)] | .[0] // empty')

    local params_file="${FRUGAL_TMPDIR}/fic-params.json"
    create_wif_credential_parameters > "$params_file"

    if [ -n "$current" ]; then
        local cur_issuer cur_subject cur_aud
        cur_issuer=$(echo "$current" | jq -r '.issuer')
        cur_subject=$(echo "$current" | jq -r '.subject')
        cur_aud=$(echo "$current" | jq -r '.audiences | join(",")')
        if [ "$cur_issuer" = "$FRUGAL_OIDC_ISSUER" ] && [ "$cur_subject" = "$FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID" ] && [ "$cur_aud" = "$FRUGAL_FIC_AUDIENCE" ]; then
            print_info "Federated identity credential already up to date (skipping)"
            rm -f "$params_file"
            return 0
        fi

        print_info "Federated identity credential has changed (subject ${cur_subject} → ${FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID}), updating..."
        local update_output rc=0
        update_output=$(az ad app federated-credential update \
            --id "$APP_OBJECT_ID" \
            --federated-credential-id "$FRUGAL_FIC_NAME" \
            --parameters "@${params_file}" -o none 2>&1) || rc=$?
        rm -f "$params_file"
        if [ $rc -eq 0 ]; then
            print_info "Federated identity credential updated successfully"
            return 0
        fi
        print_error "Failed to update federated identity credential"
        print_error "$update_output"
        return 1
    fi

    local max_retries=6
    local retry_delay=10
    local attempt=1
    while true; do
        local create_output rc=0
        create_output=$(az ad app federated-credential create \
            --id "$APP_OBJECT_ID" \
            --parameters "@${params_file}" -o none 2>&1) || rc=$?

        if [ $rc -eq 0 ]; then
            rm -f "$params_file"
            print_info "Federated identity credential created successfully"
            return 0
        fi

        if echo "$create_output" | grep -qiE "not found|does not exist|Request_ResourceNotFound" && [ $attempt -lt $max_retries ]; then
            print_info "Application not yet replicated (Entra ID eventual consistency) — retrying in ${retry_delay}s (attempt $attempt/$max_retries)..."
            sleep "$retry_delay"
            attempt=$((attempt + 1))
        else
            rm -f "$params_file"
            print_error "Failed to create federated identity credential"
            print_error "$create_output"
            return 1
        fi
    done
}

# Function to get current role names assigned to the service principal at a subscription scope
get_current_roles() {
    local sub_id="$1"
    local include_inherited="${2:-true}"

    if [ -z "$SP_OBJECT_ID" ]; then
        return 0
    fi

    local inherited_arg=""
    if [ "$include_inherited" = true ]; then
        inherited_arg="--include-inherited"
    fi

    # Distinguish "no roles" (rc 0, empty output) from "could not list" (rc 1)
    local raw
    if ! raw=$(az role assignment list \
        --assignee-object-id "$SP_OBJECT_ID" \
        --scope "/subscriptions/${sub_id}" \
        --subscription "$sub_id" \
        $inherited_arg \
        --query '[].roleDefinitionName' \
        -o tsv 2>/dev/null); then
        return 1
    fi
    echo "$raw" | tr '\t' '\n' | grep -v '^$' | sort -u || true
}

# Function to assign a single role to the service principal at a subscription scope
# Handles Entra ID / ARM eventual consistency with a retry loop.
assign_role() {
    local role_name="$1"
    local sub_id="$2"
    local scope="/subscriptions/${sub_id}"

    local max_retries=6
    local retry_delay=10
    local attempt=1
    while true; do
        local output rc=0
        output=$(az role assignment create \
            --assignee-object-id "$SP_OBJECT_ID" \
            --assignee-principal-type ServicePrincipal \
            --role "$role_name" \
            --scope "$scope" \
            --subscription "$sub_id" \
            -o none 2>&1) || rc=$?

        if [ $rc -eq 0 ]; then
            return 0
        fi

        if echo "$output" | grep -q "RoleAssignmentExists"; then
            return 0
        fi

        # PrincipalNotFound: the service principal has not replicated to ARM yet
        # RoleDefinitionDoesNotExist: a just-created custom role has not propagated yet
        if echo "$output" | grep -qE "PrincipalNotFound|RoleDefinitionDoesNotExist|does not exist in the directory|doesn't exist" && [ $attempt -lt $max_retries ]; then
            print_info "Resource not yet available (eventual consistency) — retrying in ${retry_delay}s (attempt $attempt/$max_retries)..."
            sleep "$retry_delay"
            attempt=$((attempt + 1))
        else
            print_error "$output"
            return 1
        fi
    done
}

# Function to assign built-in roles
attach_roles() {
    local sub_id="$1"

    print_info "Checking and assigning read-only roles..."

    # Direct assignments at this scope, plus the full set including inherited (management-group) grants
    local direct_roles="" all_roles="" listing_ok=true
    direct_roles=$(get_current_roles "$sub_id" false) || listing_ok=false
    all_roles=$(get_current_roles "$sub_id" true) || listing_ok=false
    if [ "$listing_ok" = false ]; then
        print_warning "Could not list existing role assignments — attempting every assignment (duplicates are detected server-side)"
        direct_roles=""
        all_roles=""
    fi

    local roles_added=0
    local roles_skipped=0
    local roles_failed=0

    local role
    for role in "${READONLY_ROLES[@]}"; do
        if echo "$direct_roles" | grep -qx "$role"; then
            print_info "Role already assigned: ${role} (skipping)"
            roles_skipped=$((roles_skipped + 1))
        elif echo "$all_roles" | grep -qx "$role"; then
            print_info "Role already granted via an inherited scope: ${role} (skipping)"
            roles_skipped=$((roles_skipped + 1))
        else
            print_info "Assigning new role: ${role}"
            if assign_role "$role" "$sub_id"; then
                roles_added=$((roles_added + 1))
            else
                print_error "Failed to assign role ${role}"
                roles_failed=$((roles_failed + 1))
            fi
        fi
    done

    print_info "Summary: ${roles_added} new roles assigned, ${roles_skipped} existing roles skipped, ${roles_failed} failed"
    [ "$roles_failed" -eq 0 ]
}

# Function to create a client secret for the service principal
create_client_secret() {
    print_info "Checking client secrets for app registration..."

    # Check if the app already has client secrets
    local existing_secrets rc=0
    az_capture ad app credential list --id "$APP_OBJECT_ID" -o json || rc=$?
    existing_secrets="$AZ_STDOUT"
    if [ $rc -eq 0 ]; then
        local now
        now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
        local active_count
        active_count=$(echo "$existing_secrets" | jq --arg now "$now" '[.[] | select((.endDateTime // "9999") > $now)] | length')
        if [ "$active_count" -gt 0 ]; then
            print_info "App registration already has $active_count active client secret(s):"
            echo "$existing_secrets" | jq -r --arg now "$now" '.[] | select((.endDateTime // "9999") > $now) | "  - \(.displayName // "(no name)")  expires: \(.endDateTime // "never")  keyId: \(.keyId)"'
            if [ -f "$CREDENTIALS_FILE" ]; then
                local file_client_id
                file_client_id=$(jq -r '.ClientId // empty' "$CREDENTIALS_FILE" 2>/dev/null || true)
                if [ "$file_client_id" = "$APP_ID" ]; then
                    print_info "Existing credentials file matches this app registration: ${CREDENTIALS_FILE}"
                    print_info "(Secret values cannot be read back from Entra ID, so its validity cannot be verified)"
                else
                    print_warning "Existing credentials file is for a different client ID and may be stale: ${CREDENTIALS_FILE}"
                fi
            else
                print_warning "No local credentials file found. If you need the credentials, retrieve them from where they were originally stored."
            fi
            echo
            read -p "Do you want to create a new client secret anyway? (y/N): " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                print_info "Keeping existing client secrets (skipping)"
                return 0
            fi
        fi
    fi

    print_info "Creating client secret for app registration..."

    # --append keeps existing secrets; without it az would revoke them
    local rc2=0
    az_capture ad app credential reset \
        --id "$APP_OBJECT_ID" \
        --append \
        --display-name "$CLIENT_SECRET_DISPLAY_NAME" \
        --years "$CLIENT_SECRET_YEARS" \
        -o json || rc2=$?
    local secret_output="$AZ_STDOUT"

    if [ $rc2 -ne 0 ]; then
        print_error "Failed to create client secret: $AZ_STDERR"
        return 1
    fi

    # Extract credentials
    local client_secret
    client_secret=$(echo "$secret_output" | jq -r '.password' 2>/dev/null)

    # Validate we got a valid secret
    if [ -z "$client_secret" ] || [ "$client_secret" = "null" ]; then
        print_error "Failed to extract client secret from Azure response"
        print_error "Response: $(echo "$secret_output" | jq 'del(.password)' 2>/dev/null || echo '<unparseable>')"
        return 1
    fi

    # Look up the expiry of the secret we just created (newest end date)
    local expires_at
    expires_at=$(az ad app credential list --id "$APP_OBJECT_ID" --query "max_by(@, &endDateTime).endDateTime" -o tsv 2>/dev/null || echo "")

    # Save to file — write under a private umask so the file is never world-readable,
    # not even between creation and the chmod below
    ( umask 077; cat > "$CREDENTIALS_FILE" << EOF
{
  "TenantId": "${TENANT_ID}",
  "ClientId": "${APP_ID}",
  "ClientSecret": "${client_secret}",
  "SubscriptionId": "${SUBSCRIPTION_ID}",
  "AppName": "${APP_NAME}",
  "AppObjectId": "${APP_OBJECT_ID}",
  "ServicePrincipalObjectId": "${SP_OBJECT_ID}",
  "SecretExpiresAt": "${expires_at}",
  "CreatedAt": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF
    )

    # Set secure permissions
    chmod 600 "$CREDENTIALS_FILE"
    print_info "Client secret saved to: ${CREDENTIALS_FILE}"
    echo
    print_info "Client ID: ${APP_ID}"
    if [ -n "$expires_at" ]; then
        print_info "Secret expires: ${expires_at} — rotate it before then by re-running this script"
    fi
}

# Actions granted by the custom extended role. Built-in Reader covers */read; this role adds the
# "action"-type operations and explicit reads that the built-in roles do not include.
extended_role_actions_json() {
    cat << 'EOF'
[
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
]
EOF
}

EXTENDED_ROLE_DESCRIPTION="Extended read-only permissions for Frugal: Cost Management query/forecast, billing and price data, Advisor recommendations, Log Analytics queries, Azure Monitor Logs cost attribution (workspace, table and cluster inventory, diagnostic settings, alert rules, Application Insights sampling), Azure Monitor metrics, SQL query performance and storage encryption configuration"

# Function to find the custom role definition (tenant-wide, but only visible from a subscription
# in its assignable scopes). Searches the last known location and the primary subscription first,
# then every other visible subscription.
# Call it DIRECTLY (never in a command substitution) — it communicates through globals, which a
# subshell would silently discard. Returns 0 if found, 1 if not.
EXTENDED_ROLE_HOME_SUB=""   # subscription where the definition was last found (avoids re-scanning the tenant)
EXTENDED_ROLE_DEF_ID=""     # definition GUID (its 'name' property); assignments use it so no name lookup is needed
EXTENDED_ROLE_JSON=""       # full definition JSON of the last find

find_extended_role_definition() {
    local sub_ids
    sub_ids="$EXTENDED_ROLE_HOME_SUB $SUBSCRIPTION_ID $(echo "$ACCOUNT_LIST_JSON" | jq -r --arg t "$TENANT_ID" --arg p "$SUBSCRIPTION_ID" '.[] | select((.tenantId | ascii_downcase) == $t and (.id | ascii_downcase) != $p and .state == "Enabled") | .id' 2>/dev/null | tr '\n' ' ')"

    local total
    total=$(echo "$sub_ids" | wc -w | tr -d ' ')
    if [ "$total" -gt 3 ]; then
        print_info "Looking for the '${EXTENDED_ROLE_NAME}' role definition (checking up to ${total} subscriptions)..." >&2
    fi

    local sub_id checked=0
    for sub_id in $sub_ids; do
        checked=$((checked + 1))
        if [ "$total" -gt 3 ] && [ $((checked % 10)) -eq 0 ]; then
            print_info "  ...checked ${checked}/${total} subscriptions" >&2
        fi
        local found
        found=$(az role definition list \
            --name "$EXTENDED_ROLE_NAME" \
            --custom-role-only true \
            --scope "/subscriptions/${sub_id}" \
            --subscription "$sub_id" \
            -o json 2>/dev/null | jq '.[0] // empty' 2>/dev/null || true)
        if [ -n "$found" ]; then
            EXTENDED_ROLE_HOME_SUB="$sub_id"
            EXTENDED_ROLE_DEF_ID=$(echo "$found" | jq -r '.name // empty')
            EXTENDED_ROLE_JSON="$found"
            return 0
        fi
    done
    EXTENDED_ROLE_JSON=""
    return 1
}

# Function to update the custom role if the actions changed or the subscription is not yet assignable
update_extended_role_if_changed() {
    local existing_json="$1"
    local sub_id="$2"
    local scope="/subscriptions/${sub_id}"

    # Normalize the FULL permission set for comparison — every permission block and every
    # list (actions, notActions, dataActions, notDataActions), not just the first actions list
    local current_perms desired_perms
    current_perms=$(echo "$existing_json" | jq -S '[.permissions[] | {actions: ((.actions // []) | unique), notActions: ((.notActions // []) | unique), dataActions: ((.dataActions // []) | unique), notDataActions: ((.notDataActions // []) | unique)}]')
    desired_perms=$(extended_role_actions_json | jq -S '[{actions: unique, notActions: [], dataActions: [], notDataActions: []}]')

    local scope_present
    scope_present=$(echo "$existing_json" | jq --arg s "$scope" '[.assignableScopes[] | ascii_downcase] | index($s | ascii_downcase) != null')

    if [ "$current_perms" = "$desired_perms" ] && [ "$scope_present" = "true" ]; then
        print_info "Custom extended permissions role already up to date (skipping)"
        return 0
    fi

    if [ "$current_perms" != "$desired_perms" ]; then
        print_info "Role definition has changed, updating..."
    else
        print_info "Adding subscription ${sub_id} to the custom role's assignable scopes..."
    fi

    # Azure CLI update needs the resource id + roleName; actions are passed at the top level
    local updated_json
    updated_json=$(echo "$existing_json" | jq \
        --arg desc "$EXTENDED_ROLE_DESCRIPTION" \
        --arg s "$scope" \
        --argjson actions "$(extended_role_actions_json)" \
        '{
            id: .id,
            roleName: .roleName,
            description: $desc,
            actions: $actions,
            notActions: [],
            dataActions: [],
            notDataActions: [],
            assignableScopes: ((.assignableScopes + [$s]) | unique)
        }')

    local role_file="${FRUGAL_TMPDIR}/role-definition.json"
    echo "$updated_json" > "$role_file"

    local update_output rc=0
    update_output=$(az role definition update --role-definition "@${role_file}" --subscription "$sub_id" -o none 2>&1) || rc=$?
    rm -f "$role_file"

    if [ $rc -eq 0 ]; then
        print_info "Custom extended permissions role updated successfully"
    else
        print_error "Failed to update custom role: $update_output"
        return 1
    fi
}

# Function to create the custom extended permissions role
# Azure custom roles are tenant-wide definitions; each subscription must be listed in
# AssignableScopes before the role can be assigned there (the AWS script creates one
# policy per account instead).
create_extended_role() {
    local sub_id="$1"
    local scope="/subscriptions/${sub_id}"

    print_info "Checking for custom extended permissions role..."

    # Check if role already exists (anywhere the signed-in identity can see it).
    # Called directly so EXTENDED_ROLE_DEF_ID / EXTENDED_ROLE_JSON survive.
    if find_extended_role_definition; then
        update_extended_role_if_changed "$EXTENDED_ROLE_JSON" "$sub_id"
        return $?
    fi

    print_info "Creating custom extended permissions role..."

    local role_file="${FRUGAL_TMPDIR}/role-definition.json"
    jq -n \
        --arg name "$EXTENDED_ROLE_NAME" \
        --arg desc "$EXTENDED_ROLE_DESCRIPTION" \
        --arg s "$scope" \
        --argjson actions "$(extended_role_actions_json)" \
        '{
            Name: $name,
            Description: $desc,
            Actions: $actions,
            NotActions: [],
            DataActions: [],
            NotDataActions: [],
            AssignableScopes: [$s]
        }' > "$role_file"

    local rc=0
    az_capture role definition create --role-definition "@${role_file}" --subscription "$sub_id" -o json || rc=$?
    local create_output="$AZ_STDERR"
    rm -f "$role_file"

    if [ $rc -eq 0 ]; then
        EXTENDED_ROLE_HOME_SUB="$sub_id"
        EXTENDED_ROLE_DEF_ID=$(echo "$AZ_STDOUT" | jq -r '.name // empty' 2>/dev/null || true)
        EXTENDED_ROLE_JSON="$AZ_STDOUT"
        print_info "Custom extended permissions role created successfully"
        # Give ARM a moment to propagate the new definition before assignment
        sleep 5
    elif echo "$create_output" | grep -q "RoleDefinitionWithSameNameExists"; then
        # The role exists in a scope we cannot see (or race condition) — try to fetch it again
        if find_extended_role_definition; then
            update_extended_role_if_changed "$EXTENDED_ROLE_JSON" "$sub_id"
            return $?
        fi
        print_error "A custom role named '${EXTENDED_ROLE_NAME}' already exists in this tenant, but its"
        print_error "assignable scopes do not include any subscription visible to you."
        print_error "Ask an administrator to add ${scope} to its assignable scopes, or delete it:"
        print_error "  az role definition delete --name ${EXTENDED_ROLE_NAME} --custom-role-only true --scope <one-of-its-assignable-scopes>"
        return 1
    else
        print_error "Failed to create custom extended permissions role"
        print_error "$create_output"
        print_error ""
        print_error "Creating custom roles requires Microsoft.Authorization/roleDefinitions/write"
        print_error "(Owner or User Access Administrator on the subscription)"
        return 1
    fi
}

# Function to assign the custom extended role for the current subscription
attach_custom_role() {
    local sub_id="$1"

    # Check if already assigned (a listing failure just means we attempt the assignment,
    # which is idempotent server-side)
    local current_roles
    current_roles=$(get_current_roles "$sub_id") || current_roles=""
    if echo "$current_roles" | grep -qx "$EXTENDED_ROLE_NAME"; then
        print_info "Custom role already assigned: ${EXTENDED_ROLE_NAME} (skipping)"
        return 0
    fi

    # Assign by definition GUID: a role created seconds ago may not yet be resolvable by name,
    # the GUID is valid at any subscription scope, and the ARM-side
    # "RoleDefinitionDoesNotExist" is retried by assign_role.
    local role_ref="${EXTENDED_ROLE_DEF_ID:-$EXTENDED_ROLE_NAME}"
    print_info "Assigning custom role: ${EXTENDED_ROLE_NAME}"
    if assign_role "$role_ref" "$sub_id"; then
        return 0
    else
        print_error "Failed to assign custom role ${EXTENDED_ROLE_NAME}"
        return 1
    fi
}

# Table layout
TABLE_STATUS_W=2
TABLE_ROLE_W=32
TABLE_DESC_W=80

# Function to repeat a character n times
repeat_char() {
    local n="$1"
    local c="$2"
    local s=""
    local i
    for ((i = 0; i < n; i++)); do
        s="${s}${c}"
    done
    printf '%s' "$s"
}

# Function to print a formatted table row
print_table_row() {
    local status="$1"
    local role="$2"
    local desc="$3"
    printf "│ %-${TABLE_STATUS_W}s │ %-${TABLE_ROLE_W}s │ %-${TABLE_DESC_W}s │\n" "$status" "$role" "$desc"
}

# Function to print table header
print_table_header() {
    local s r d
    s=$(repeat_char $((TABLE_STATUS_W + 2)) "─")
    r=$(repeat_char $((TABLE_ROLE_W + 2)) "─")
    d=$(repeat_char $((TABLE_DESC_W + 2)) "─")
    echo "┌${s}┬${r}┬${d}┐"
    print_table_row "" "Role" "Description"
    echo "├${s}┼${r}┼${d}┤"
}

# Function to print table footer
print_table_footer() {
    local s r d
    s=$(repeat_char $((TABLE_STATUS_W + 2)) "─")
    r=$(repeat_char $((TABLE_ROLE_W + 2)) "─")
    d=$(repeat_char $((TABLE_DESC_W + 2)) "─")
    echo "└${s}┴${r}┴${d}┘"
}

# Function to display plan and get confirmation
display_plan() {
    echo
    print_info "=== Azure RBAC Setup Plan ==="
    echo
    echo "Tenant ID: ${TENANT_ID}"
    echo "Primary Subscription: ${SUBSCRIPTION_ID} (${SUBSCRIPTION_NAME})"
    echo "App Registration Name: ${APP_NAME}"

    if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -gt 0 ]]; then
        echo "Additional Subscriptions (${#ADDITIONAL_SUBSCRIPTIONS[@]}):"
        local sub_id
        for sub_id in "${ADDITIONAL_SUBSCRIPTIONS[@]}"; do
            local sub_name
            sub_name=$(get_subscription_name "$sub_id")
            if [ -n "$sub_name" ]; then
                echo "  - ${sub_id} (${sub_name})"
            else
                echo "  - ${sub_id}"
            fi
        done
    fi

    if [ "$WIF_MODE" = true ]; then
        echo "Authentication Method: Workload Identity Federation (WIF)"
        echo "OIDC Issuer: ${FRUGAL_OIDC_ISSUER}"
        echo "GCP Service Account: ${FRUGAL_GCP_SERVICE_ACCOUNT}"
        echo "GCP Service Account Subject ID (the token 'sub' claim that will be trusted): ${FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID}"
        echo "Resource Type: App Registration + Service Principal + Federated Identity Credential"
    else
        echo "Authentication Method: Service Principal with Client Secret"
        echo "Credentials File: ${CREDENTIALS_FILE}"
        echo "Resource Type: App Registration + Service Principal + Client Secret"
    fi
    echo

    # Check what needs to be created
    local current_roles=""
    if find_app; then
        if [ "$APP_OWNED" != true ]; then
            refuse_unowned_app
            exit 1
        fi
        print_info "App registration already exists (client ID: ${APP_ID}) - will check for missing roles"
        if [ -n "$SP_OBJECT_ID" ]; then
            print_info "Service principal already exists"
        else
            print_info "Service principal will be created"
        fi
        if [ "$WIF_MODE" = true ]; then
            if federated_credential_exists; then
                print_info "Federated identity credential already exists - will verify subject"
            else
                print_info "Federated identity credential will be created for Google accounts"
            fi
        fi
        current_roles=$(get_current_roles "$SUBSCRIPTION_ID") || current_roles=""
    else
        print_info "App registration will be created"
        print_info "Service principal will be created"
        if [ "$WIF_MODE" = true ]; then
            print_info "Federated identity credential will be created for Google accounts"
        fi
    fi

    echo
    echo "Roles to be checked/assigned (per subscription):"
    print_table_header

    # Show built-in roles
    local role_desc
    for role_desc in "${READONLY_ROLES_WITH_DESC[@]}"; do
        local role="${role_desc%%|*}"
        local desc="${role_desc#*|}"
        if echo "$current_roles" | grep -qx "$role"; then
            print_table_row "✓" "$role" "$desc"
        else
            print_table_row "+" "$role" "$desc"
        fi
    done

    # Show custom role for both WIF and client secret modes
    local custom_desc="Cost Management query/forecast, Advisor, Log Analytics, metrics, SQL, storage"
    if echo "$current_roles" | grep -qx "$EXTENDED_ROLE_NAME"; then
        print_table_row "✓" "${EXTENDED_ROLE_NAME} (custom)" "$custom_desc"
    else
        print_table_row "+" "${EXTENDED_ROLE_NAME} (custom)" "$custom_desc"
    fi

    print_table_footer

    echo
    echo "Legend: ✓ = already assigned in primary subscription, + = will be assigned"
    echo
    read -p "Do you want to proceed with this setup? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Setup cancelled by user"
        exit 0
    fi
}

# Function to display summary
display_summary() {
    echo
    if [ ${#FAILED_SUBSCRIPTIONS[@]} -gt 0 ]; then
        print_warning "=== Setup Finished — WITH ERRORS (details below) ==="
    else
        print_info "=== Setup Complete ==="
    fi

    if [ "$WIF_MODE" = true ]; then
        echo "Authentication Method: Workload Identity Federation"
        echo "Tenant ID: ${TENANT_ID}"
        echo "Client (Application) ID: ${APP_ID}"
        echo "Service Principal Object ID: ${SP_OBJECT_ID}"
        echo "OIDC Issuer: ${FRUGAL_OIDC_ISSUER}"
        echo "GCP Service Account: ${FRUGAL_GCP_SERVICE_ACCOUNT}"
        echo "GCP Service Account Subject ID: ${FRUGAL_GCP_SERVICE_ACCOUNT_SUBJECT_ID}"
    else
        echo "Authentication Method: Service Principal with Client Secret"
        echo "Tenant ID: ${TENANT_ID}"
        echo "Client (Application) ID: ${APP_ID}"
        echo "Credentials File: ${CREDENTIALS_FILE}"
    fi

    echo
    echo "Subscriptions configured:"
    echo "  PRIMARY: ${SUBSCRIPTION_ID} (${SUBSCRIPTION_NAME})"
    if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -gt 0 ]]; then
        local sub_id
        for sub_id in "${ADDITIONAL_SUBSCRIPTIONS[@]}"; do
            echo "  ADDITIONAL: ${sub_id} ($(get_subscription_name "$sub_id"))"
        done
    fi

    echo
    echo "Roles assigned in PRIMARY subscription:"
    local current_roles direct_roles
    if current_roles=$(get_current_roles "$SUBSCRIPTION_ID" true); then
        direct_roles=$(get_current_roles "$SUBSCRIPTION_ID" false) || direct_roles=""
        if [ -n "$current_roles" ]; then
            echo "$current_roles" | while read -r role; do
                if echo "$direct_roles" | grep -qx "$role"; then
                    echo "  - ${role}"
                else
                    echo "  - ${role} (inherited from a parent scope)"
                fi
            done
        else
            echo "  (none)"
        fi
    else
        print_warning "  Could not list role assignments — verify with: az role assignment list --assignee ${APP_ID} --all"
    fi

    # Note about extended permissions
    echo
    print_info "Extended Permissions:"
    echo "  Custom role '${EXTENDED_ROLE_NAME}' provides access to:"
    echo "  - Cost Management Query and Forecast APIs for cost analysis"
    echo "  - Billing, consumption and price sheet data"
    echo "  - Advisor cost/rightsizing recommendations (including on-demand generation)"
    echo "  - Log Analytics KQL queries for downloading log samples and Functions memory analysis"
    echo "  - Azure Monitor Logs cost attribution: workspace, table and cluster inventory, Usage / _BilledSize"
    echo "    queries, diagnostic settings, scheduled query (alert) rules and Application Insights sampling"
    echo "  - Azure Monitor metrics and Application Insights data"
    echo "  - Azure SQL Query Store / top queries for database performance insights"
    echo "  - Storage account encryption configuration for encryption cost analysis"

    # Show next steps
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    print_info "Next steps: Copy and paste the following into the Frugal Azure Setup:"
    echo

    if [ "$WIF_MODE" = true ]; then
        echo "Tenant ID:"
        echo "  ${TENANT_ID}"
        echo
        echo "Client (Application) ID:"
        echo "  ${APP_ID}"
    else
        echo "Azure Credentials (paste these into your product):"
        echo
        if [ -f "$CREDENTIALS_FILE" ]; then
            # Extract and display individual fields
            local tenant_id client_id client_secret
            tenant_id=$(jq -r '.TenantId' "$CREDENTIALS_FILE" 2>/dev/null)
            client_id=$(jq -r '.ClientId' "$CREDENTIALS_FILE" 2>/dev/null)
            client_secret=$(jq -r '.ClientSecret' "$CREDENTIALS_FILE" 2>/dev/null)

            if [ -n "$client_id" ] && [ "$client_id" != "null" ] && [ "$client_id" = "$APP_ID" ]; then
                echo "  Tenant ID:"
                echo "    ${tenant_id}"
                echo
                echo "  Client ID:"
                echo "    ${client_id}"
                echo
                echo "  Client Secret:"
                echo "    ${client_secret}"
            elif [ -n "$client_id" ] && [ "$client_id" != "null" ]; then
                print_warning "  Credentials file ${CREDENTIALS_FILE} belongs to a DIFFERENT app (client ID ${client_id}, expected ${APP_ID}) — not displaying it"
                echo "  Re-run this script to generate credentials for '${APP_NAME}'"
            else
                echo "  (Credentials not available - see credentials file: ${CREDENTIALS_FILE})"
            fi
        else
            echo "  (Credentials file not found: ${CREDENTIALS_FILE})"
        fi
    fi

    echo
    echo "Primary Subscription ID:"
    echo "  ${SUBSCRIPTION_ID}"

    # Display additional subscription info if any were configured
    if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -gt 0 ]]; then
        echo
        echo "Additional Subscriptions Configured:"
        local sub_id
        for sub_id in "${ADDITIONAL_SUBSCRIPTIONS[@]}"; do
            echo "  - ${sub_id}"
        done
    fi

    echo
    print_info "How Multi-Subscription Access Works:"
    echo "  1. Your product authenticates once against tenant ${TENANT_ID} using the identity above"
    echo "  2. Use the ARM Subscriptions API (GET /subscriptions) to discover accessible subscriptions"
    echo "  3. Every subscription where '${APP_NAME}' has the Reader role is returned automatically"
    echo "  4. No role chaining is needed — one service principal is valid tenant-wide"

    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# Function to list all role assignments for the service principal across visible subscriptions
# (every state, not just Enabled — a disabled subscription still holds assignments).
# Output: JSON array of {id, roleDefinitionName, scope}. Returns non-zero if any
# subscription could not be listed, so callers know the result may be incomplete.
list_all_sp_role_assignments() {
    if [ -z "$SP_OBJECT_ID" ]; then
        echo "[]"
        return 0
    fi

    local sub_ids
    sub_ids=$(echo "$ACCOUNT_LIST_JSON" | jq -r --arg t "$TENANT_ID" '.[] | select((.tenantId | ascii_downcase) == $t) | .id')

    local all="[]" failed=0
    local sub_id
    for sub_id in $sub_ids; do
        local part
        if ! part=$(az role assignment list \
            --assignee-object-id "$SP_OBJECT_ID" \
            --all \
            --subscription "$sub_id" \
            --query '[].{id:id, roleDefinitionName:roleDefinitionName, scope:scope}' \
            -o json 2>/dev/null); then
            print_warning "Could not list role assignments in subscription ${sub_id}" >&2
            failed=$((failed + 1))
            continue
        fi
        # Ignore anything that is not a JSON array (e.g. CLI noise on a subscription we cannot read)
        if ! echo "$part" | jq -e 'type == "array"' &>/dev/null; then
            part="[]"
        fi
        all=$(jq -n --argjson a "$all" --argjson b "$part" '$a + $b | unique_by(.id)')
    done
    echo "$all"
    [ "$failed" -eq 0 ]
}

# Function to remove role assignments
remove_role_assignments() {
    print_info "Removing role assignments created by this script..."

    local skipped
    skipped=$(echo "$UNDO_UNOWNED_JSON" | jq 'length')
    if [ "$skipped" -gt 0 ]; then
        print_info "Leaving ${skipped} assignment(s) not created by this script in place"
    fi

    local assignments="$UNDO_OWNED_JSON"
    local count
    count=$(echo "$assignments" | jq 'length')

    if [ "$count" -eq 0 ]; then
        print_info "No role assignments found to remove"
        return 0
    fi

    # Iterate line-wise so assignment IDs are never subject to word splitting.
    # Failures are recorded in a marker file because the while loop runs in a
    # pipeline subshell, where ordinary variable updates would be lost.
    local fail_marker="${FRUGAL_TMPDIR}/undo-delete-failures"
    rm -f "$fail_marker"
    echo "$assignments" | jq -r '.[] | [.id, .roleDefinitionName, .scope] | @tsv' | \
    while IFS=$'\t' read -r assignment_id role scope; do
        [ -z "$assignment_id" ] && continue
        print_info "Removing role assignment: ${role} at ${scope}"
        if ! az role assignment delete --ids "$assignment_id" -o none 2>/dev/null; then
            print_warning "Failed to remove role assignment ${role} at ${scope}"
            echo "${role} at ${scope}" >> "$fail_marker"
        fi
    done
    if [ -f "$fail_marker" ]; then
        UNDO_REMOVAL_FAILED=$(wc -l < "$fail_marker" | tr -d ' ')
    fi
}

# Function to delete the custom role definition (only if nothing else uses it)
delete_extended_role() {
    if ! find_extended_role_definition; then
        print_info "Custom role '${EXTENDED_ROLE_NAME}' not found (skipping)"
        return 0
    fi
    local existing_json="$EXTENDED_ROLE_JSON"

    local role_def_id first_scope
    role_def_id=$(echo "$existing_json" | jq -r '.id')
    first_scope=$(echo "$existing_json" | jq -r '.assignableScopes[0]')

    # Check for remaining assignments of this role in any assignable scope.
    # Fail CLOSED: if the check cannot be performed, keep the definition.
    local remaining=0
    local scope
    for scope in $(echo "$existing_json" | jq -r '.assignableScopes[]'); do
        local sub_id="${scope#/subscriptions/}"
        sub_id="${sub_id%%/*}"
        local n rc=0
        n=$(az role assignment list --role "$role_def_id" --scope "$scope" --subscription "$sub_id" --query 'length(@)' -o tsv 2>/dev/null) || rc=$?
        if [ $rc -ne 0 ] || [ -z "$n" ]; then
            print_warning "Could not verify whether '${EXTENDED_ROLE_NAME}' is still in use at ${scope} — keeping it"
            return 0
        fi
        remaining=$((remaining + n))
    done

    if [ "$remaining" -gt 0 ]; then
        print_warning "Custom role '${EXTENDED_ROLE_NAME}' is still assigned to ${remaining} principal(s) — keeping it"
        return 0
    fi

    echo
    read -p "Delete the custom role definition '${EXTENDED_ROLE_NAME}'? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Keeping custom role definition"
        return 0
    fi

    print_info "Deleting custom role '${EXTENDED_ROLE_NAME}'..."
    local sub_id="${first_scope#/subscriptions/}"
    sub_id="${sub_id%%/*}"
    if az role definition delete --name "$EXTENDED_ROLE_NAME" --custom-role-only true --scope "$first_scope" --subscription "$sub_id" -o none 2>/dev/null; then
        print_info "Custom role deleted successfully"
    else
        print_warning "Failed to delete custom role '${EXTENDED_ROLE_NAME}'"
    fi
}

# Function to delete the federated identity credential
delete_federated_credential() {
    local rc=0
    federated_credential_exists || rc=$?
    if [ $rc -eq 1 ]; then
        print_info "No federated identity credential found"
        return 0
    fi
    if [ $rc -eq 2 ]; then
        print_warning "Could not query federated identity credentials — attempting deletion anyway"
    fi
    print_info "Deleting federated identity credential '${FRUGAL_FIC_NAME}'..."
    if az ad app federated-credential delete --id "$APP_OBJECT_ID" --federated-credential-id "$FRUGAL_FIC_NAME" -o none 2>/dev/null; then
        print_info "Federated identity credential deleted"
    elif [ $rc -eq 2 ]; then
        print_info "No federated identity credential deleted (it may not exist)"
    else
        print_warning "Failed to delete federated identity credential"
    fi
}

# Function to delete the app registration (also removes its service principal and secrets)
delete_app_registration() {
    print_info "Deleting app registration '${APP_NAME}' (client ID: ${APP_ID})..."

    if az ad app delete --id "$APP_OBJECT_ID" -o none; then
        print_info "App registration deleted successfully"
        print_info "(Entra ID keeps deleted applications recoverable for 30 days under 'Deleted applications')"
    else
        print_error "Failed to delete app registration"
        return 1
    fi
}

# Function to cleanup credential files
cleanup_credential_files() {
    if [ -f "$CREDENTIALS_FILE" ]; then
        print_info "Removing credentials file: ${CREDENTIALS_FILE}"
        rm -f "$CREDENTIALS_FILE"
    fi

    # Also look for other potential credential files. The glob expands only the literal
    # "*" in the pattern — APP_NAME itself is quoted (and validated against APP_NAME_RE),
    # so it can never widen the match or reach unrelated files.
    local other_creds="" f
    for f in "${APP_NAME}"-credentials*.json; do
        [ -f "$f" ] || continue
        [ "$f" = "$CREDENTIALS_FILE" ] && continue
        other_creds="${other_creds}${f}"$'\n'
    done

    if [ -n "$other_creds" ]; then
        print_warning "Found other credential files for this app:"
        printf '%s' "$other_creds"
        read -p "Do you want to remove these as well? (y/N): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            echo "$other_creds" | while read -r f; do
                [ -z "$f" ] && continue
                rm -f "$f"
            done
            print_info "Credential files removed"
        fi
    fi
}

# Function to display undo plan
display_undo_plan() {
    echo
    print_warning "=== Azure RBAC Removal Plan ==="
    echo
    echo "Tenant ID: ${TENANT_ID}"
    echo "Primary Subscription: ${SUBSCRIPTION_ID} (${SUBSCRIPTION_NAME})"

    echo "App Registration found: ${APP_NAME} (client ID: ${APP_ID})"
    if [ -n "$SP_OBJECT_ID" ]; then
        echo "Service Principal found: ${SP_OBJECT_ID}"
    else
        echo "Service Principal: (none)"
    fi

    echo
    echo "Role assignments that will be removed (created by this script — Frugal roles at subscription scope):"
    if [ "$(echo "$UNDO_OWNED_JSON" | jq 'length')" -gt 0 ]; then
        echo "$UNDO_OWNED_JSON" | jq -r '.[] | "  - \(.roleDefinitionName) at \(.scope)"'
    else
        echo "  (none)"
    fi
    if [ "$(echo "$UNDO_UNOWNED_JSON" | jq 'length')" -gt 0 ]; then
        echo
        echo "Role assignments that will be LEFT IN PLACE (not created by this script):"
        echo "$UNDO_UNOWNED_JSON" | jq -r '.[] | "  - \(.roleDefinitionName // "(unknown role)") at \(.scope)"'
        print_warning "Deleting the app registration will orphan these — you will be asked before that happens."
    fi
    if [ "$UNDO_ASSIGNMENTS_COMPLETE" = false ]; then
        print_warning "Some subscriptions could not be checked — the list above may be INCOMPLETE."
        print_warning "Assignments in unlisted subscriptions would be orphaned (left behind as"
        print_warning "'Unknown' identities) if the app registration is deleted."
    fi

    echo
    echo "Federated identity credentials that will be deleted:"
    local fics
    fics=$(az ad app federated-credential list --id "$APP_OBJECT_ID" --query '[].{name:name, subject:subject}' -o json 2>/dev/null || echo "[]")
    if [ "$(echo "$fics" | jq 'length')" -gt 0 ]; then
        echo "$fics" | jq -r '.[] | "  - \(.name) (subject: \(.subject))"'
    else
        echo "  (none)"
    fi

    echo
    echo "Client secrets that will be deleted:"
    local secrets
    secrets=$(az ad app credential list --id "$APP_OBJECT_ID" -o json 2>/dev/null || echo "[]")
    if [ "$(echo "$secrets" | jq 'length')" -gt 0 ]; then
        echo "$secrets" | jq -r '.[] | "  - \(.displayName // "(no name)") (keyId: \(.keyId), expires: \(.endDateTime // "never"))"'
    else
        echo "  (none)"
    fi

    echo
    echo "Credential files that will be removed:"
    if [ -f "$CREDENTIALS_FILE" ]; then
        echo "  - ${CREDENTIALS_FILE}"
    fi
    local f
    for f in "${APP_NAME}"-credentials*.json; do
        [ -f "$f" ] || continue
        [ "$f" = "$CREDENTIALS_FILE" ] && continue
        echo "  - Other matching file: ${f}"
    done

    if find_extended_role_definition; then
        echo
        echo "Custom role definition found (will ask about removal): ${EXTENDED_ROLE_NAME}"
    fi

    echo
    print_warning "This action cannot be undone!"
    read -p "Are you sure you want to remove these resources? (y/N): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        print_info "Removal cancelled by user"
        exit 0
    fi
}

# Undo/cleanup main function
undo_main() {
    print_info "Starting Azure resource removal process..."

    check_az_cli
    check_jq
    check_auth

    if ! find_app; then
        print_error "App registration '${APP_NAME}' does not exist in tenant ${TENANT_ID}"
        exit 1
    fi

    if [ "$APP_OWNED" != true ]; then
        refuse_unowned_app
        exit 1
    fi

    # List role assignments ONCE, up front — the plan and the removal step share it,
    # and a partial listing is flagged instead of masquerading as "no assignments"
    UNDO_ASSIGNMENTS_JSON=$(list_all_sp_role_assignments) || UNDO_ASSIGNMENTS_COMPLETE=false

    # Partition into assignments this script owns (one of the seven Frugal roles assigned at
    # an exact subscription scope) and everything else. Only owned assignments are removed;
    # inherited management-group grants and separately managed roles are never touched.
    local roles_json
    roles_json=$(printf '%s\n' "${READONLY_ROLES[@]}" "$EXTENDED_ROLE_NAME" | jq -R . | jq -s .)
    UNDO_OWNED_JSON=$(echo "$UNDO_ASSIGNMENTS_JSON" | jq --argjson roles "$roles_json" \
        '[ .[] | select((.roleDefinitionName as $r | $roles | index($r) != null) and ((.scope // "") | test("^/subscriptions/[0-9a-f-]{36}$"; "i"))) ]')
    UNDO_UNOWNED_JSON=$(jq -n --argjson all "$UNDO_ASSIGNMENTS_JSON" --argjson owned "$UNDO_OWNED_JSON" \
        '($owned | map(.id)) as $ids | [ $all[] | .id as $i | select(($ids | index($i)) == null) ]')

    display_undo_plan

    # Remove role assignments first so they don't become orphaned "Unknown" identities
    remove_role_assignments
    delete_extended_role
    delete_federated_credential

    local unowned_left
    unowned_left=$(echo "$UNDO_UNOWNED_JSON" | jq 'length')
    if [ "$UNDO_ASSIGNMENTS_COMPLETE" = false ] || [ "$unowned_left" -gt 0 ] || [ "$UNDO_REMOVAL_FAILED" -gt 0 ]; then
        echo
        if [ "$UNDO_ASSIGNMENTS_COMPLETE" = false ]; then
            print_warning "Role-assignment listing was incomplete: deleting the app registration now"
            print_warning "would orphan any assignments in the subscriptions that could not be checked."
        fi
        if [ "$unowned_left" -gt 0 ]; then
            print_warning "The service principal still holds ${unowned_left} role assignment(s) this script"
            print_warning "did not create (listed above). Deleting the app registration orphans them."
        fi
        if [ "$UNDO_REMOVAL_FAILED" -gt 0 ]; then
            print_warning "${UNDO_REMOVAL_FAILED} owned role assignment(s) could not be deleted (see warnings"
            print_warning "above). Deleting the app registration would orphan them as 'Unknown' identities."
        fi
        read -p "Delete the app registration anyway? (y/N): " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            print_info "Keeping the app registration. Resolve the assignments above and re-run --undo."
            exit 1
        fi
    fi

    delete_app_registration

    cleanup_credential_files

    echo
    print_info "=== Cleanup Complete ==="
    echo "All resources for '${APP_NAME}' have been removed"
}

# Function to setup the tenant-wide identity (app registration, service principal, WIF trust)
setup_identity() {
    create_app_registration
    create_service_principal

    # Tag once the service principal exists — by then the new app has replicated in Graph
    if [ "$APP_JUST_CREATED" = true ]; then
        tag_app_registration
    fi

    if [ "$WIF_MODE" = true ]; then
        # App trusts the GCP service account via a federated identity credential
        create_federated_credential
    fi
}

# Function to setup resources in a single subscription
setup_single_subscription() {
    local target_sub_id="$1"
    local is_primary="${2:-false}"

    if [[ "$is_primary" = true ]]; then
        print_info "Setting up resources in PRIMARY subscription: ${target_sub_id}..."
    else
        print_info "Setting up resources in additional subscription: ${target_sub_id} ($(get_subscription_name "$target_sub_id"))..."
        # No credential switching needed: the signed-in identity's rights apply tenant-wide
    fi

    local ok=true
    create_extended_role "$target_sub_id" || ok=false
    attach_roles "$target_sub_id" || ok=false
    attach_custom_role "$target_sub_id" || ok=false

    if [[ "$is_primary" = true ]] && [ "$WIF_MODE" = false ]; then
        create_client_secret || ok=false
    fi

    if [ "$ok" = true ]; then
        print_info "✓ Setup complete for subscription ${target_sub_id}"
    else
        FAILED_SUBSCRIPTIONS+=("$target_sub_id")
        print_warning "Setup finished with errors for subscription ${target_sub_id} — review the messages above"
    fi
    echo
}

# Main execution
main() {
    if [ "$UNDO_MODE" = true ]; then
        undo_main
    else
        print_info "Starting Azure RBAC setup..."

        check_az_cli
        check_jq
        check_auth

        # Explain billing-scope visibility for multi-subscription setup
        check_billing_scope

        # Discover subscriptions in the tenant if specified
        if [[ -n "$TENANT_FILTER" ]]; then
            print_info "Discovering subscriptions in tenant with filter: $TENANT_FILTER"
            # Refresh the cached list in the parent shell so every later consumer
            # (name lookups, access checks, role searches) sees the same fresh data
            refresh_account_list || exit 1
            local discovered
            discovered=$(discover_tenant_subscriptions "$TENANT_FILTER") || exit 1
            local discovered_arr=()
            local id
            for id in $discovered; do
                # Skip duplicates already given via --additional-subscriptions
                local dup=false
                local existing
                for existing in ${ADDITIONAL_SUBSCRIPTIONS[@]+"${ADDITIONAL_SUBSCRIPTIONS[@]}"}; do
                    [ "$existing" = "$id" ] && dup=true
                done
                [ "$dup" = false ] && discovered_arr+=("$id")
            done
            if [ ${#discovered_arr[@]} -gt 0 ]; then
                # Add discovered subscriptions to ADDITIONAL_SUBSCRIPTIONS
                ADDITIONAL_SUBSCRIPTIONS+=("${discovered_arr[@]}")
                print_info "Added ${#discovered_arr[@]} subscription(s) from tenant"
            fi
            echo
        fi

        # Pre-check BEFORE creating anything: verify the signed-in identity can assign
        # roles in the additional subscriptions (the primary was validated by check_auth)
        if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -gt 0 ]]; then
            verify_subscription_access "${ADDITIONAL_SUBSCRIPTIONS[0]}"
        fi

        display_plan

        # Create the tenant-wide identity first
        setup_identity

        # Setup primary subscription
        setup_single_subscription "$SUBSCRIPTION_ID" true

        # Setup additional subscriptions
        if [[ ${#ADDITIONAL_SUBSCRIPTIONS[@]} -gt 0 ]]; then
            echo
            print_info "Processing ${#ADDITIONAL_SUBSCRIPTIONS[@]} additional subscription(s)..."

            local sub_id
            for sub_id in "${ADDITIONAL_SUBSCRIPTIONS[@]}"; do
                setup_single_subscription "$sub_id" false
            done
        fi

        display_summary

        # Propagate failures: never exit 0 after a partial setup
        if [ ${#FAILED_SUBSCRIPTIONS[@]} -gt 0 ]; then
            echo
            print_error "Setup finished WITH ERRORS in ${#FAILED_SUBSCRIPTIONS[@]} subscription(s):"
            local failed_sub
            for failed_sub in "${FAILED_SUBSCRIPTIONS[@]}"; do
                print_error "  - ${failed_sub}"
            done
            print_error "Review the messages above and re-run this script — it is idempotent."
            exit 1
        fi
    fi
}

# Run the main function
main
