#!/bin/bash

# Script to audit (and optionally enable) the EKS prerequisite Frugal needs for
# per-workload Kubernetes *utilization* analysis: the amazon-cloudwatch-observability
# addon, a.k.a. Container Insights.
#
# It is the only source of actual pod and container CPU/memory consumption on AWS.
# The CUR's split cost allocation data records what pods RESERVED, never what they
# used; Cost Explorer resolves only the cluster name; the EKS and EC2 describe APIs
# report shape, not consumption. So without this addon, Frugal can see exactly what an
# EKS cluster costs and nothing about whether that spend is justified.
#
# The cost side of the story is audited by the sibling script frugal-cur-setup.sh,
# which runs against the PAYER account rather than per member account. The two are
# independent: neither substitutes for the other.
#
# Usage: ./frugal-eks-setup.sh [options]
#
# CONTRACT: the audit path never mutates anything and always exits 0, even when it
# finds problems. frugal-aws-setup.sh chains into this script after it has already
# created the customer's role; a non-zero exit here would abort that script before it
# prints the credentials the customer needs. Non-zero is reserved for "could not run at
# all" (bad arguments, no aws CLI, no credentials) and for explicit
# --enable-container-insights / --no-enable-container-insights runs that failed to
# apply a change the caller asked for.
#
# NOTE: no kubectl, no kubeconfig and no Kubernetes RBAC are needed anywhere in this
# script. The CloudWatch agent authenticates through the NODE INSTANCE ROLE
# (serviceAccountRoleArn is null on this addon), so enabling Container Insights is a
# pure AWS API change.

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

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

ADDON_NAME="amazon-cloudwatch-observability"
CW_AGENT_POLICY_ARN="arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"

# The addon creates its log groups under this prefix, with retention set to
# "Never Expire". Storage then accumulates indefinitely and silently, and outlives any
# later decision about the metrics.
LOG_GROUP_PREFIX="/aws/containerinsights"

DEFAULT_RETENTION_DAYS=7

# Retention values the CloudWatch Logs API accepts. Anything else is rejected with a
# ValidationException, so reject it here where the message can be useful.
VALID_RETENTION_DAYS="1 3 5 7 14 30 60 90 120 150 180 365 400 545 731 1096 1827 2192 2557 2922 3288 3653"

# EKS control plane list price, per cluster. Deterministic, unlike everything else on
# the bill, and usually the largest single line on a small cluster - on the fixture
# estate this measurement came from it was 79.4% of total spend. Quoted so the
# enablement offer can be weighed against what the cluster already costs.
EKS_CONTROL_PLANE_USD_PER_HOUR="0.10"
HOURS_PER_MONTH=730

# CloudWatch on-demand list prices, us-east-1. Given only so the operator can do their
# own arithmetic; see print_cost_rate_caveats for why no total is quoted.
CW_METRIC_USD_PER_MONTH="0.30"
CW_LOGS_INGEST_USD_PER_GIB="0.50"
CW_LOGS_STORAGE_USD_PER_GIB_MONTH="0.03"

# `aws eks wait addon-active` polls for up to 10 minutes by default; the addon
# normally reaches ACTIVE in 2-3.
ADDON_WAIT_TIMEOUT_SECONDS=600

# ─── Globals ──────────────────────────────────────────────────────────────────

REGIONS=()
CLUSTER_FILTER=()
AWS_PROFILE_NAME=""
RETENTION_DAYS="${DEFAULT_RETENTION_DAYS}"

AUDIT_ONLY=false
UNDO_MODE=false
ASSUME_YES=false
# "" = audit then offer, "enable" = install the addon, "disable" = remove it
INSIGHTS_ACTION=""

ACCOUNT_ID=""
HAS_JQ=false

# "region|cluster|addon_status|nodegroups|fargate_profiles|node_roles|roles_missing_policy"
# node_roles and roles_missing_policy are space-separated role NAMES (never ARNs, so
# the field never contains the ':' that would fight the '|' split).
CLUSTER_RECORDS=()
# "region|reason" - regions that could not be probed at all
SKIPPED_REGIONS=()
# "region|log_group|retention"  (retention "never" when unset)
LOG_GROUP_RECORDS=()
# Clusters selected for the mutating phase, same shape as CLUSTER_RECORDS
PENDING_CLUSTERS=()
# "region|cluster|class|detail", where class is applied / skipped / failed
CLUSTER_OUTCOMES=()
# Distinct role names this run attached the policy to, so it is attached once
ROLES_TOUCHED=()

# ─── Usage ────────────────────────────────────────────────────────────────────

show_usage() {
    echo "Usage: $0 [options]"
    echo ""
    echo "Audits the EKS clusters this account can see for Container Insights - the only"
    echo "source of Kubernetes utilization data on AWS - then offers to enable it."
    echo ""
    echo "Options:"
    echo "  --regions <a,b,c>                 Audit these regions"
    echo "                                    (default: every region enabled for the account)"
    echo "  --clusters <a,b,c>                Restrict the audit to these cluster names"
    echo "  --profile <name>                  AWS CLI profile to use"
    echo "  --retention-days <n>              Log-group retention to apply (default ${DEFAULT_RETENTION_DAYS})"
    echo "                                    0 leaves existing retention untouched"
    echo "  --audit-only                      Audit and stop; never prompts, never changes anything"
    echo "  --enable-container-insights       Skip the offer, go straight to per-cluster confirm"
    echo "  --no-enable-container-insights    Remove the addon (per-cluster confirm)"
    echo "  --undo                            Remove the addon, and explain what it cannot undo"
    echo "  --yes                             Non-interactive; requires an explicit"
    echo "                                    --enable-container-insights or"
    echo "                                    --no-enable-container-insights"
    echo "  -h, --help                        Show this help"
    echo ""
    echo "  --audit-only, --enable-container-insights, --no-enable-container-insights and"
    echo "  --undo are mutually exclusive."
    echo ""
    echo "Examples:"
    echo "  Audit every enabled region, then offer to fix what it found (default):"
    echo "    $0"
    echo ""
    echo "  Read-only audit for CI (never prompts, never mutates):"
    echo "    $0 --audit-only"
    echo ""
    echo "  Audit two regions only:"
    echo "    $0 --regions 'us-east-1,eu-west-1'"
    echo ""
    echo "  Enable everywhere without prompting, keeping logs for 14 days:"
    echo "    $0 --enable-container-insights --retention-days 14 --yes"
    echo ""
    echo "Container Insights is NOT free: it bills for CloudWatch metrics and, usually more,"
    echo "for fluent-bit log ingestion. It has no backfill, and right-sizing analysis"
    echo "needs a 7-day window. Enable it on day one of onboarding, not on analysis day."
    echo "See aws/EKS_PREREQUISITES.md."
}

# ─── Argument parsing ─────────────────────────────────────────────────────────

parse_arguments() {
    local arg
    for arg in "$@"; do
        if [ "${arg}" = "-h" ] || [ "${arg}" = "--help" ]; then
            show_usage
            exit 0
        fi
    done

    local mode_flags=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --regions)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--regions requires a comma-separated list of region names"
                    exit 1
                fi
                IFS=',' read -ra REGIONS <<< "$2"
                shift 2
                ;;
            --clusters)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--clusters requires a comma-separated list of cluster names"
                    exit 1
                fi
                IFS=',' read -ra CLUSTER_FILTER <<< "$2"
                shift 2
                ;;
            --profile)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--profile requires a profile name"
                    exit 1
                fi
                AWS_PROFILE_NAME="$2"
                shift 2
                ;;
            --retention-days)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--retention-days requires a number"
                    exit 1
                fi
                if [[ ! "$2" =~ ^[0-9]+$ ]]; then
                    print_error "--retention-days must be a non-negative integer, got: $2"
                    exit 1
                fi
                # 0 is this script's own sentinel for "leave retention alone", not an API value.
                if [ "$2" -ne 0 ]; then
                    case " ${VALID_RETENTION_DAYS} " in
                        *" $2 "*) ;;
                        *)
                            print_error "CloudWatch Logs does not accept a retention of $2 days."
                            print_error "Valid values: ${VALID_RETENTION_DAYS}"
                            print_error "Use 0 to leave existing retention untouched."
                            exit 1
                            ;;
                    esac
                fi
                RETENTION_DAYS="$2"
                shift 2
                ;;
            --audit-only)
                AUDIT_ONLY=true
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --enable-container-insights)
                INSIGHTS_ACTION="enable"
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --no-enable-container-insights)
                INSIGHTS_ACTION="disable"
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --undo)
                UNDO_MODE=true
                INSIGHTS_ACTION="disable"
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
        print_error "--audit-only, --enable-container-insights, --no-enable-container-insights and --undo are mutually exclusive"
        exit 1
    fi

    # "Non-interactive" must never be able to silently mean "mutate". --audit-only is
    # exempt: it cannot mutate, so --yes alongside it is a harmless no-op and rejecting
    # it would break the obvious CI invocation.
    if [ "${ASSUME_YES}" = true ] && [ -z "${INSIGHTS_ACTION}" ] && [ "${AUDIT_ONLY}" = false ]; then
        print_error "--yes requires an explicit --enable-container-insights or --no-enable-container-insights"
        print_error "Use --audit-only for a non-interactive, read-only run."
        exit 1
    fi

    if [ -n "${AWS_PROFILE_NAME}" ]; then
        export AWS_PROFILE="${AWS_PROFILE_NAME}"
    fi
}

# ─── Phase 0: preflight ───────────────────────────────────────────────────────

preflight() {
    if ! command -v aws &> /dev/null; then
        print_error "AWS CLI is not installed. Please install it first:"
        echo "  https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html"
        exit 1
    fi
    # Pagination opens a pager on a TTY and blocks the script forever.
    export AWS_PAGER=""

    if ! ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null); then
        print_error "AWS CLI is not configured or authenticated. Please run:"
        echo "  aws configure"
        echo "or set AWS credentials via environment variables"
        exit 1
    fi

    if command -v jq &>/dev/null; then
        HAS_JQ=true
    else
        print_warning "jq is not installed. Log-group retention reporting will be skipped."
        print_warning "Install it for the full audit: brew install jq (or apt-get install jq)"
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

# Cell text longer than the column silently pushes the right-hand border out, because
# printf pads but never truncates. A log group name plus its region is routinely longer
# than 60 characters, so truncate here rather than letting the table lose its shape.
fit() {
    local text="$1"
    if [ "${#text}" -le 60 ]; then
        echo "${text}"
    else
        echo "${text:0:57}..."
    fi
}

print_audit_table_row() {
    local status="$1"
    local col2
    local col3
    col2=$(fit "$2")
    col3=$(fit "$3")
    # printf pads by bytes, not display columns, so a multi-byte marker such as the tick
    # would be padded differently from an ASCII one and break the border alignment. Pad
    # the marker to two display columns here and print it verbatim. For the same reason
    # cell text must stay ASCII: fit() measures characters, printf pads bytes.
    printf "│ %s │ %-60s │ %-60s │\n" "${status} " "${col2}" "${col3}"
}

print_audit_table_footer() {
    echo "└────┴──────────────────────────────────────────────────────────────┴──────────────────────────────────────────────────────────────┘"
}

# ─── Phase 1: discovery ───────────────────────────────────────────────────────

# Turn an AWS CLI stderr blob into a coarse reason code. Doing this from the error text
# avoids an IAM simulate-principal-policy precheck, which itself needs a permission
# read-only principals frequently lack.
classify_aws_error() {
    local stderr_text="$1"

    case "${stderr_text}" in
        *AccessDenied*|*UnauthorizedOperation*|*"not authorized to perform"*|*AccessDeniedException*)
            echo "permission-denied"
            ;;
        *OptInRequired*|*"is not authorized"*|*InvalidClientTokenId*|*AuthFailure*)
            echo "region-not-enabled"
            ;;
        *EndpointConnectionError*|*"Could not connect"*|*"Connect timeout"*)
            echo "unreachable"
            ;;
        *)
            echo "error"
            ;;
    esac
}

reason_text() {
    case "$1" in
        permission-denied)  echo "the credentials lack eks:ListClusters here" ;;
        region-not-enabled) echo "the region is not enabled for this account" ;;
        unreachable)        echo "the EKS endpoint was unreachable" ;;
        *)                  echo "the region could not be probed" ;;
    esac
}

discover_regions() {
    if [ ${#REGIONS[@]} -gt 0 ]; then
        print_info "Auditing ${#REGIONS[@]} region(s) named on the command line."
        return 0
    fi

    # describe-regions returns only the regions ENABLED for the account, which is
    # exactly the set worth probing. It is part of ViewOnlyAccess, so a read-only
    # Frugal principal can call it.
    local output rc=0
    output=$(aws ec2 describe-regions --query 'Regions[].RegionName' --output text 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        print_warning "Could not list enabled regions ($(reason_text "$(classify_aws_error "${output}")"))."
        print_warning "Falling back to the region configured for this session."
        local configured
        configured=$(aws configure get region 2>/dev/null || true)
        if [ -z "${configured}" ]; then
            configured="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
        fi
        REGIONS=("${configured}")
        print_warning "Auditing ${configured} only. Pass --regions to widen the audit."
        return 0
    fi

    read -ra REGIONS <<< "${output}"
    print_info "Auditing ${#REGIONS[@]} enabled region(s)."
}

cluster_is_wanted() {
    local name="$1"
    if [ ${#CLUSTER_FILTER[@]} -eq 0 ]; then
        return 0
    fi
    local wanted
    for wanted in "${CLUSTER_FILTER[@]}"; do
        [ "${name}" = "${wanted}" ] && return 0
    done
    return 1
}

# Reads the addon state for one cluster. Returns one of: installed / absent / <status>.
# `list-addons` is cheaper than describe-addon and is all the audit needs; describe is
# only used to distinguish a DEGRADED install, which reads as installed-but-broken.
addon_status_for() {
    local region="$1" cluster="$2"
    local listed rc=0

    listed=$(aws eks list-addons --region "${region}" --cluster-name "${cluster}" \
        --query "addons[?@=='${ADDON_NAME}']" --output text 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        echo "unknown"
        return 0
    fi
    if [ -z "${listed}" ] || [ "${listed}" = "None" ]; then
        echo "absent"
        return 0
    fi

    local status
    status=$(aws eks describe-addon --region "${region}" --cluster-name "${cluster}" \
        --addon-name "${ADDON_NAME}" --query 'addon.status' --output text 2>/dev/null || echo "ACTIVE")
    case "${status}" in
        ACTIVE) echo "installed" ;;
        # macOS still ships bash 3.2, which has no ${var,,}. tr is the portable form.
        *)      echo "${status}" | tr '[:upper:]' '[:lower:]' ;;
    esac
}

# Collects the distinct node instance ROLE NAMES backing a cluster's managed node
# groups. Node groups very commonly share one role, so de-duplicating here is what
# stops the enable phase attaching the same policy several times.
#
# Karpenter-provisioned nodes are invisible to this: they are not in any EKS node group,
# and their instance role lives on the EC2NodeClass. print_fargate_and_karpenter_notes() reports that
# gap rather than letting the cluster look role-less.
# Takes the node-group list the caller already fetched; discover_clusters_in_region needs
# it for ng_count anyway, and listing it twice per cluster was an exact duplicate call.
node_roles_for() {
    local region="$1" cluster="$2" groups="$3"
    local roles="" arn role_name

    [ -z "${groups}" ] || [ "${groups}" = "None" ] && { echo ""; return 0; }

    local group
    for group in ${groups}; do
        arn=$(aws eks describe-nodegroup --region "${region}" --cluster-name "${cluster}" \
            --nodegroup-name "${group}" --query 'nodegroup.nodeRole' --output text 2>/dev/null || true)
        [ -z "${arn}" ] || [ "${arn}" = "None" ] && continue
        role_name="${arn##*/}"
        case " ${roles} " in
            *" ${role_name} "*) continue ;;
        esac
        roles="${roles}${role_name} "
    done

    echo "${roles% }"
}

role_has_cw_policy() {
    local role_name="$1"
    local attached rc=0

    attached=$(aws iam list-attached-role-policies --role-name "${role_name}" \
        --query "AttachedPolicies[?PolicyArn=='${CW_AGENT_POLICY_ARN}'].PolicyArn" \
        --output text 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        echo "unknown"
        return 0
    fi
    if [ -z "${attached}" ] || [ "${attached}" = "None" ]; then
        echo "missing"
    else
        echo "present"
    fi
}

count_of() {
    local output="$1"
    if [ -z "${output}" ] || [ "${output}" = "None" ]; then
        echo 0
        return 0
    fi
    # Deliberate word splitting on the tab/space separated list.
    # shellcheck disable=SC2086
    set -- ${output}
    echo $#
}

discover_clusters_in_region() {
    local region="$1"
    local names rc=0

    names=$(aws eks list-clusters --region "${region}" --query 'clusters[]' --output text 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        SKIPPED_REGIONS+=("${region}|$(classify_aws_error "${names}")")
        return 0
    fi
    if [ -z "${names}" ] || [ "${names}" = "None" ]; then
        return 0
    fi

    local cluster addon nodegroups fargate ng_count fg_count roles missing role state
    for cluster in ${names}; do
        cluster_is_wanted "${cluster}" || continue

        addon=$(addon_status_for "${region}" "${cluster}")

        nodegroups=$(aws eks list-nodegroups --region "${region}" --cluster-name "${cluster}" \
            --query 'nodegroups[]' --output text 2>/dev/null || true)
        fargate=$(aws eks list-fargate-profiles --region "${region}" --cluster-name "${cluster}" \
            --query 'fargateProfileNames[]' --output text 2>/dev/null || true)
        ng_count=$(count_of "${nodegroups}")
        fg_count=$(count_of "${fargate}")

        roles=$(node_roles_for "${region}" "${cluster}" "${nodegroups}")
        missing=""
        for role in ${roles}; do
            state=$(role_has_cw_policy "${role}")
            if [ "${state}" != "present" ]; then
                missing="${missing}${role} "
            fi
        done

        CLUSTER_RECORDS+=("${region}|${cluster}|${addon}|${ng_count}|${fg_count}|${roles}|${missing% }")
        collect_log_groups "${region}" "${cluster}"
    done
}

discover_clusters() {
    local region
    for region in "${REGIONS[@]}"; do
        [ -z "${region}" ] && continue
        discover_clusters_in_region "${region}"
    done
}

# ─── Phase 2: log groups ──────────────────────────────────────────────────────

# The addon creates these with retention "Never Expire". Reporting them is half the
# point of the audit: the metric charge is the one people anticipate, and the log
# storage charge is the one that quietly compounds.
collect_log_groups() {
    local region="$1" cluster="$2"
    [ "${HAS_JQ}" = false ] && return 0

    local json rc=0
    json=$(aws logs describe-log-groups --region "${region}" \
        --log-group-name-prefix "${LOG_GROUP_PREFIX}/${cluster}/" --output json 2>&1) || rc=$?
    [ "${rc}" -ne 0 ] && return 0

    local name retention
    while IFS=$'\t' read -r name retention; do
        [ -z "${name}" ] && continue
        [ -z "${retention}" ] || [ "${retention}" = "null" ] && retention="never"
        LOG_GROUP_RECORDS+=("${region}|${name}|${retention}")
    done < <(echo "${json}" | jq -r '.logGroups[]? | [.logGroupName, (.retentionInDays // "null")] | @tsv')
}

render_log_group_table() {
    [ "${HAS_JQ}" = false ] && return 0

    echo
    print_info "=== Container Insights log groups ==="
    echo

    if [ ${#LOG_GROUP_RECORDS[@]} -eq 0 ]; then
        echo "  No ${LOG_GROUP_PREFIX}/* log groups exist yet in the audited regions."
        echo "  They are created by the addon, so this is expected wherever it is not installed."
        return 0
    fi

    print_audit_table_header "Log group (region, under ${LOG_GROUP_PREFIX}/)" "Retention"

    local record region name retention marker never=0
    for record in "${LOG_GROUP_RECORDS[@]}"; do
        IFS='|' read -r region name retention <<< "${record}"
        if [ "${retention}" = "never" ]; then
            marker="!"
            never=$((never + 1))
            retention="Never Expire - accumulates forever"
        else
            marker="✓"
            retention="${retention} days"
        fi
        # The ${LOG_GROUP_PREFIX}/ stem is constant and already named in the heading.
        print_audit_table_row "${marker}" "${region}  ${name#"${LOG_GROUP_PREFIX}"/}" "${retention}"
    done

    print_audit_table_footer

    if [ "${never}" -gt 0 ]; then
        echo
        print_warning "${never} log group(s) have no retention policy."
        echo "  The addon creates them that way. Storage accrues indefinitely and outlives"
        echo "  any later decision about the metrics. Set a retention with:"
        echo "    aws logs put-retention-policy --log-group-name NAME --retention-in-days ${DEFAULT_RETENTION_DAYS} --region REGION"
    fi
}

# ─── Phase 3: rendering the cluster audit ─────────────────────────────────────

# Matches how Frugal classifies a cluster: one with BOTH Fargate profiles and EC2 node
# groups is MIXED, and must read as per-node. Classifying it per-request would produce
# fabricated request-rounding findings for its EC2-backed pods.
billing_mode_for() {
    local nodegroups="$1" fargate="$2"
    if [ "${nodegroups}" -eq 0 ] && [ "${fargate}" -gt 0 ]; then
        echo "Fargate"
    elif [ "${fargate}" -gt 0 ]; then
        echo "mixed (EC2 + Fargate)"
    else
        echo "EC2"
    fi
}

cluster_needs_addon() {
    local addon="$1"
    [ "${addon}" != "installed" ]
}

render_cluster_table() {
    echo
    print_info "=== Container Insights (${ADDON_NAME}) ==="
    echo

    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        print_info "No EKS clusters were found in any of the regions audited."
        echo "  If you do run EKS, the clusters are probably in another region or another"
        echo "  account. Re-run with: --regions 'us-east-1,eu-west-1'"
        return 0
    fi

    print_audit_table_header "Cluster (region / name)" "Addon, compute, node roles"

    local record region cluster addon ng fg roles missing marker detail mode
    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        mode=$(billing_mode_for "${ng}" "${fg}")

        if cluster_needs_addon "${addon}"; then
            marker="+"
        elif [ -n "${missing}" ]; then
            # Installed but the agent cannot publish: the worst state to report as "✓",
            # because the cluster looks configured and produces nothing.
            marker="!"
        else
            marker="✓"
        fi

        detail="${addon}, ${mode}"
        if [ -n "${missing}" ]; then
            detail="${detail}, role(s) missing policy: ${missing}"
        elif [ -n "${roles}" ]; then
            detail="${detail}, node role(s) ok"
        fi

        print_audit_table_row "${marker}" "${region} / ${cluster}" "${detail}"
    done

    print_audit_table_footer
    echo
    echo "Legend: ✓ = addon installed and node roles can publish"
    echo "        ! = addon installed but a node role lacks CloudWatchAgentServerPolicy"
    echo "            (the cluster looks configured and publishes nothing)"
    echo "        + = addon not installed"
}

# Reads whether enhanced container insights was explicitly turned OFF on an installed
# addon. This is a different failure from a missing addon and from a missing node-role
# policy, and it is invisible to both checks: the addon is ACTIVE, the node role can
# publish, and the cluster still produces the wrong metrics.
#
# Enhanced container insights is the addon's DEFAULT, so absence of the key means it is
# on. Only an explicit `false` is reported — inferring anything from an empty
# `configurationValues` would warn on every correctly-configured cluster.
#
# It matters because the per-CONTAINER series are the enhanced ones. Without them Frugal
# still sees pod-level CPU and memory, but loses the container-level requests it sizes
# against, the node capacity it measures node shape from, and the pod network counters
# the abandoned-workload trap reads.
enhanced_insights_disabled() {
    local region="$1" cluster="$2" values

    values=$(aws eks describe-addon --region "${region}" --cluster-name "${cluster}" \
        --addon-name "${ADDON_NAME}" --query 'addon.configurationValues' \
        --output text 2>/dev/null) || return 1

    [ -z "${values}" ] && return 1
    [ "${values}" = "None" ] && return 1

    # Matched on the JSON text rather than parsed: the key sits several levels deep
    # under agent.config.logs.metrics_collected.kubernetes, and the addon accepts both
    # JSON and YAML in this field, so a jq path would silently miss the YAML form.
    # ERE, not BRE: `\?` is a GNU extension and this script also runs on macOS's BSD grep.
    echo "${values}" | tr -d ' ' | grep -qEi '"?enhanced_container_insights"?:false'
}

# Called after the table because it is a caveat on rows the table already marked ✓ —
# the addon IS installed, so it is not a missing-prerequisite finding.
print_enhanced_insights_notes() {
    local record region cluster addon ng fg roles missing
    # bash 3.2 (macOS /bin/bash) errors on an empty array expansion under `set -u`,
    # and this runs unconditionally from display_summary. Without the guard an
    # account with no EKS clusters aborts the audit that promises to always exit 0.
    [ ${#CLUSTER_RECORDS[@]} -eq 0 ] && return 0
    local degraded=()

    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        [ "${addon}" = "installed" ] || continue
        if enhanced_insights_disabled "${region}" "${cluster}"; then
            degraded+=("${region}/${cluster}")
        fi
    done

    [ ${#degraded[@]} -eq 0 ] && return 0

    echo
    print_warning "Enhanced container insights is explicitly disabled on:"
    local c
    for c in "${degraded[@]}"; do
        echo "  - ${c}"
    done
    echo
    echo "  The addon is active and publishing, so the audit above marks these clusters"
    echo "  ✓ — but they emit pod-level metrics without the per-container series. Frugal"
    echo "  can still see a pod's CPU and memory; it cannot see each container's request,"
    echo "  the node's allocatable capacity, or pod network throughput. Right-sizing"
    echo "  findings degrade accordingly."
    echo
    echo "  To re-enable, set enhanced_container_insights back to true:"
    echo "    aws eks describe-addon --region REGION --cluster-name CLUSTER \\"
    echo "      --addon-name ${ADDON_NAME} --query 'addon.configurationValues' --output text"
    echo "    aws eks update-addon --region REGION --cluster-name CLUSTER \\"
    echo "      --addon-name ${ADDON_NAME} --configuration-values '<edited JSON>'"
}

# Fargate-only clusters have no node instance role, so the policy step does not apply
# and the addon cannot be installed the way this script installs it. Say so explicitly
# rather than reporting them as clusters with zero roles.
print_fargate_and_karpenter_notes() {
    local record region cluster addon ng fg roles missing
    # bash 3.2 (macOS /bin/bash) errors on an empty array expansion under `set -u`,
    # and this runs unconditionally from display_summary. Without the guard an
    # account with no EKS clusters aborts the audit that promises to always exit 0.
    [ ${#CLUSTER_RECORDS[@]} -eq 0 ] && return 0
    local fargate_only=() roleless=()

    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        if [ "${ng}" -eq 0 ] && [ "${fg}" -gt 0 ]; then
            fargate_only+=("${region}/${cluster}")
        elif [ "${ng}" -eq 0 ] && [ -z "${roles}" ]; then
            roleless+=("${region}/${cluster}")
        fi
    done

    if [ ${#fargate_only[@]} -gt 0 ]; then
        echo
        print_warning "Fargate-only cluster(s): ${fargate_only[*]}"
        echo "  These have no node instance role, so this script cannot install the addon on"
        echo "  them. Container Insights on Fargate is a different mechanism (a sidecar"
        echo "  collector or an ADOT pipeline) and is out of scope here."
    fi

    if [ ${#roleless[@]} -gt 0 ]; then
        echo
        print_warning "Cluster(s) with no EKS node groups and no Fargate profiles: ${roleless[*]}"
        echo "  Their nodes are probably Karpenter-managed or self-managed. The instance role"
        echo "  then lives on the EC2NodeClass or the launch template, not on an EKS node"
        echo "  group, so this script cannot see it. Read it from a running node:"
        echo "    aws ec2 describe-instances --region REGION \\"
        echo "      --filters 'Name=tag:eks:cluster-name,Values=CLUSTER' \\"
        echo "      --query 'Reservations[].Instances[].IamInstanceProfile.Arn' --output text"
        echo "  then attach ${CW_AGENT_POLICY_ARN} to the role behind that instance profile."
    fi
}

print_cluster_remediation() {
    local record region cluster addon ng fg roles missing role
    # bash 3.2 (macOS /bin/bash) errors on an empty array expansion under `set -u`,
    # and this runs unconditionally from display_summary. Without the guard an
    # account with no EKS clusters aborts the audit that promises to always exit 0.
    [ ${#CLUSTER_RECORDS[@]} -eq 0 ] && return 0
    local printed=false

    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        if ! cluster_needs_addon "${addon}" && [ -z "${missing}" ]; then
            continue
        fi
        # CLUSTER_RECORDS holds the pre-run state, so a cluster this run already fixed
        # would otherwise be listed as still needing the commands.
        if [ "$(cluster_outcome_class "${region}" "${cluster}")" = "applied" ]; then
            continue
        fi
        if [ "${printed}" = false ]; then
            echo
            echo "To enable Container Insights manually:"
            printed=true
        fi
        echo
        echo "  # ${region}/${cluster}"
        for role in ${missing}; do
            echo "  aws iam attach-role-policy --role-name ${role} --policy-arn ${CW_AGENT_POLICY_ARN}"
        done
        if cluster_needs_addon "${addon}"; then
            echo "  aws eks create-addon --region ${region} --cluster-name ${cluster} --addon-name ${ADDON_NAME}"
            echo "  aws eks wait addon-active --region ${region} --cluster-name ${cluster} --addon-name ${ADDON_NAME}"
            if [ "${RETENTION_DAYS}" -ne 0 ]; then
                echo "  # then, once ACTIVE (it creates the log groups):"
                echo "  aws logs put-retention-policy --region ${region} \\"
                echo "    --log-group-name ${LOG_GROUP_PREFIX}/${cluster}/application --retention-in-days ${RETENTION_DAYS}"
            fi
        fi
    done
}

# Counts clusters that cannot produce utilisation data AS OF NOW. A cluster this run
# just enabled is no longer missing, and re-reading CLUSTER_RECORDS alone would make a
# fully successful --enable print "N cluster(s) cannot produce utilization data today"
# directly under its own "Container Insights enabled" lines.
count_clusters_missing_insights() {
    local record addon ng fg roles missing region cluster count=0
    if [ ${#CLUSTER_RECORDS[@]} -eq 0 ]; then
        echo 0
        return 0
    fi
    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        # A cluster this run successfully enabled is no longer missing, whatever the
        # record captured during discovery says.
        [ "$(cluster_outcome_class "${region}" "${cluster}")" = "applied" ] && continue
        if cluster_needs_addon "${addon}" || [ -n "${missing}" ]; then
            count=$((count + 1))
        fi
    done
    echo "${count}"
}


# ─── Phase 4: the cost conversation ───────────────────────────────────────────

# What the clusters already cost, in the one component that is deterministic. Quoted
# next to the enablement offer because "is this telemetry worth it?" is a real question
# on a small cluster, and this is the honest half of the answer.
print_control_plane_cost() {
    local n=${#CLUSTER_RECORDS[@]}
    [ "${n}" -eq 0 ] && return 0

    local monthly
    monthly=$(awk -v h="${EKS_CONTROL_PLANE_USD_PER_HOUR}" -v m="${HOURS_PER_MONTH}" -v n="${n}" \
        'BEGIN { printf "%.2f", h * m * n }')

    echo
    print_info "=== What these clusters already cost ==="
    echo
    echo "  ${n} cluster(s) x \$${EKS_CONTROL_PLANE_USD_PER_HOUR}/hour control plane = \$${monthly}/month"
    echo
    echo "  That is the control plane alone, before any compute. It is the one EKS number"
    echo "  that is fixed and knowable: on a small cluster it is usually the majority of"
    echo "  the bill. Weigh the telemetry below against it — a cluster costing a few"
    echo "  hundred dollars a month may not justify the spend needed to right-size it."
}

print_cost_rate_caveats() {
    echo
    print_info "=== What Container Insights will cost ==="
    echo
    echo "  Two separate charges, and the second is usually the larger:"
    echo
    echo "    1. CloudWatch metrics       — billed per observed resource; scales with pods and nodes"
    echo "    2. CloudWatch Logs ingestion — fluent-bit ships your container logs"
    echo
    echo "  On most clusters log ingestion exceeds the metric charge, sometimes by a wide"
    echo "  margin, because it scales with how chatty your applications are rather than"
    echo "  with cluster size."
    echo
    echo "  This script does NOT quote you a total, and that is deliberate. The metric"
    echo "  count depends on your pod and container count, and the log volume depends on"
    echo "  what your applications write — neither exists until the addon runs, and no"
    echo "  API can measure them beforehand. Any figure printed here would be a guess"
    echo "  dressed up as a measurement."
    echo
    echo "  Reference rates (on-demand list, us-east-1), so you can do your own arithmetic:"
    echo
    echo "    Custom metric        \$${CW_METRIC_USD_PER_MONTH} per metric per month (first 10,000)"
    echo "    Logs ingestion       \$${CW_LOGS_INGEST_USD_PER_GIB} per GiB"
    echo "    Logs storage         \$${CW_LOGS_STORAGE_USD_PER_GIB_MONTH} per GiB per month"
    echo
    echo "  Rates change and vary by region. Check https://aws.amazon.com/cloudwatch/pricing/"
    echo
    # 0 is this script's sentinel for "leave retention alone", so interpolating it
    # promises aggressive expiry in the sentence shown immediately before the enable
    # prompt, right before doing the opposite.
    echo "  The single biggest lever on the total is log retention. The addon's own"
    if [ "${RETENTION_DAYS}" -eq 0 ]; then
        echo "  default is Never Expire, and --retention-days 0 leaves it that way: nothing"
        echo "  below will expire until you set a policy yourself."
    else
        echo "  default is Never Expire; this script caps NEW log groups at ${RETENTION_DAYS} days."
        echo "  A group that already has a retention policy is never shortened."
    fi
}

print_no_backfill_warning() {
    echo
    print_warning "Container Insights has no backfill."
    echo "  Metrics only accrue from the moment the addon becomes ACTIVE, and right-sizing"
    echo "  analysis needs a 7-day window to compute a trustworthy p95 — long"
    echo "  enough to cover a full weekly cycle including weekends and weekly batch jobs."
    echo "  Enabling it on the day of an analysis produces nothing. Enable it as early as"
    echo "  you can."
}

print_scad_pointer() {
    echo
    print_info "=== The other half: cost attribution ==="
    echo
    echo "  This script audits UTILIZATION only. Attributing EKS spend to individual"
    echo "  workloads needs Split Cost Allocation Data, an hourly CUR with resource IDs,"
    echo "  the six aws:eks:* cost allocation tags, and s3:GetObject on the CUR bucket."
    echo
    echo "  Those live in the PAYER account, not here. Audit them with:"
    echo "    ./frugal-cur-setup.sh --audit-only"
    echo
    echo "  The two rails are independent: neither substitutes for the other."
}

print_skipped_regions() {
    [ ${#SKIPPED_REGIONS[@]} -eq 0 ] && return 0

    echo
    print_warning "${#SKIPPED_REGIONS[@]} region(s) could not be audited:"
    local record region reason
    for record in "${SKIPPED_REGIONS[@]}"; do
        IFS='|' read -r region reason <<< "${record}"
        echo "  ${region} — $(reason_text "${reason}")"
    done
    echo
    echo "  Clusters in these regions are invisible to this audit AND to Frugal. That is"
    echo "  not the same as having none: coverage gaps read as healthy unless reported."
}

# ─── Phase 5: enable / disable ────────────────────────────────────────────────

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

cluster_outcome_class() {
    local region="$1" cluster="$2"
    local record r c class detail
    for record in "${CLUSTER_OUTCOMES[@]:-}"; do
        [ -z "${record}" ] && continue
        IFS='|' read -r r c class detail <<< "${record}"
        if [ "${r}" = "${region}" ] && [ "${c}" = "${cluster}" ]; then
            echo "${class}"
            return 0
        fi
    done
    echo ""
}

# Fills PENDING_CLUSTERS with the clusters the requested action would change.
select_pending_clusters() {
    local action="$1"
    local record region cluster addon ng fg roles missing

    PENDING_CLUSTERS=()
    [ ${#CLUSTER_RECORDS[@]} -eq 0 ] && return 0

    for record in "${CLUSTER_RECORDS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"
        if [ "${action}" = "enable" ]; then
            # A cluster whose addon is installed but whose node role cannot publish is
            # still pending: it is producing nothing, and attaching the policy fixes it.
            if cluster_needs_addon "${addon}" || [ -n "${missing}" ]; then
                # Nothing this script can do for a cluster with no node role to grant.
                if [ "${ng}" -eq 0 ]; then
                    continue
                fi
                PENDING_CLUSTERS+=("${record}")
            fi
        else
            # NOT the inverse of the enable test. `cluster_needs_addon` is false only for
            # `installed`, but a degraded, creating or updating addon is present and
            # billing for metrics and log ingestion just the same -- skipping those made
            # --undo report "no cluster has Container Insights" while charges ran on.
            # `absent` and `unknown` are the only states with nothing to remove.
            if [ "${addon}" != "absent" ] && [ "${addon}" != "unknown" ]; then
                PENDING_CLUSTERS+=("${record}")
            fi
        fi
    done
}

attach_policy_to_role() {
    local role="$1"

    local touched
    for touched in "${ROLES_TOUCHED[@]:-}"; do
        [ "${touched}" = "${role}" ] && return 0
    done

    print_info "  Attaching CloudWatchAgentServerPolicy to node role ${role}..."
    local output rc=0
    output=$(aws iam attach-role-policy --role-name "${role}" \
        --policy-arn "${CW_AGENT_POLICY_ARN}" 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        print_error "  Failed to attach the policy to ${role}: ${output}"
        return 1
    fi
    ROLES_TOUCHED+=("${role}")
    return 0
}

apply_retention() {
    local region="$1" cluster="$2"

    [ "${RETENTION_DAYS}" -eq 0 ] && return 0

    # Only AFTER the addon is ACTIVE: it is the addon that creates the log groups, so
    # running this first silently finds nothing to set.
    # Name AND current retention: shortening an existing policy is not a setting change,
    # it is a deletion. CloudWatch drops everything older than the new window as soon as
    # it is applied, and --undo deliberately refuses to touch log groups because they may
    # be the only copy. So a group that already expires is left exactly as it is.
    local groups
    groups=$(aws logs describe-log-groups --region "${region}" \
        --log-group-name-prefix "${LOG_GROUP_PREFIX}/${cluster}/" \
        --query 'logGroups[].[logGroupName,retentionInDays]' --output text 2>/dev/null || true)

    if [ -z "${groups}" ] || [ "${groups}" = "None" ]; then
        print_warning "  No ${LOG_GROUP_PREFIX}/${cluster}/* log groups exist yet."
        echo "         They appear once the agents start shipping logs. Set retention then:"
        echo "           aws logs put-retention-policy --region ${region} \\"
        echo "             --log-group-name ${LOG_GROUP_PREFIX}/${cluster}/application \\"
        echo "             --retention-in-days ${RETENTION_DAYS}"
        return 0
    fi

    local group current
    while IFS=$'\t' read -r group current; do
        [ -z "${group}" ] && continue
        # `None` is how --output text renders a null retentionInDays: Never Expire, which
        # is the addon's default and the state this script exists to cap.
        if [ "${current}" != "None" ] && [ -n "${current}" ]; then
            if [ "${current}" -le "${RETENTION_DAYS}" ]; then
                print_info "  Retention already ${current} days on ${group} — left as is."
            else
                print_warning "  ${group} already expires at ${current} days."
                echo "         Left untouched: lowering it to ${RETENTION_DAYS} would delete every"
                echo "         log entry older than ${RETENTION_DAYS} days, immediately and irreversibly."
                echo "         To shorten it deliberately:"
                echo "           aws logs put-retention-policy --region ${region} \\"
                echo "             --log-group-name ${group} --retention-in-days ${RETENTION_DAYS}"
            fi
            continue
        fi
        if aws logs put-retention-policy --region "${region}" \
            --log-group-name "${group}" --retention-in-days "${RETENTION_DAYS}" 2>/dev/null; then
            print_info "  Retention set to ${RETENTION_DAYS} days on ${group} (was Never Expire)"
        else
            print_warning "  Could not set retention on ${group} — set it manually."
        fi
    done <<< "${groups}"
}

enable_cluster() {
    local region="$1" cluster="$2" addon="$3" missing="$4"
    local role failed=false

    for role in ${missing}; do
        attach_policy_to_role "${role}" || failed=true
    done

    if [ "${failed}" = true ]; then
        CLUSTER_OUTCOMES+=("${region}|${cluster}|failed|could not attach CloudWatchAgentServerPolicy")
        return 1
    fi

    if cluster_needs_addon "${addon}"; then
        print_info "  Installing ${ADDON_NAME} on ${region}/${cluster}..."
        local output rc=0
        output=$(aws eks create-addon --region "${region}" --cluster-name "${cluster}" \
            --addon-name "${ADDON_NAME}" 2>&1) || rc=$?

        # Re-running create-addon on a cluster that already has it is a SUCCESS, not an
        # error: the state the caller asked for is the state that exists.
        if [ "${rc}" -ne 0 ]; then
            if echo "${output}" | grep -q "ResourceInUseException"; then
                print_info "  Addon already present — nothing to create."
            else
                print_error "  Failed to install the addon: ${output}"
                CLUSTER_OUTCOMES+=("${region}|${cluster}|failed|create-addon failed")
                return 1
            fi
        fi

        print_info "  Waiting for the addon to become ACTIVE (up to ${ADDON_WAIT_TIMEOUT_SECONDS}s)..."
        if ! aws eks wait addon-active --region "${region}" --cluster-name "${cluster}" \
            --addon-name "${ADDON_NAME}" 2>/dev/null; then
            print_warning "  The addon did not report ACTIVE in time. It often still settles;"
            print_warning "  check with: aws eks describe-addon --region ${region} \\"
            print_warning "    --cluster-name ${cluster} --addon-name ${ADDON_NAME}"
            CLUSTER_OUTCOMES+=("${region}|${cluster}|failed|addon did not reach ACTIVE")
            return 1
        fi
    fi

    apply_retention "${region}" "${cluster}"
    CLUSTER_OUTCOMES+=("${region}|${cluster}|applied|Container Insights enabled")
    return 0
}

disable_cluster() {
    local region="$1" cluster="$2"

    print_info "  Removing ${ADDON_NAME} from ${region}/${cluster}..."
    local output rc=0
    output=$(aws eks delete-addon --region "${region}" --cluster-name "${cluster}" \
        --addon-name "${ADDON_NAME}" 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        if echo "${output}" | grep -q "ResourceNotFoundException"; then
            print_info "  Addon was already absent."
            CLUSTER_OUTCOMES+=("${region}|${cluster}|skipped|addon already absent")
            return 0
        fi
        print_error "  Failed to remove the addon: ${output}"
        CLUSTER_OUTCOMES+=("${region}|${cluster}|failed|delete-addon failed")
        return 1
    fi

    # NOT "applied": the two guards that skip an applied cluster mean "this run already
    # fixed it". A removal is the opposite, and classing it as applied hid the clusters
    # that had just LOST telemetry from the coverage warning on every --undo run.
    CLUSTER_OUTCOMES+=("${region}|${cluster}|removed|Container Insights removed")
    return 0
}

apply_action() {
    local action="$1"
    local record region cluster addon ng fg roles missing
    local any_failed=false

    for record in "${PENDING_CLUSTERS[@]}"; do
        IFS='|' read -r region cluster addon ng fg roles missing <<< "${record}"

        echo
        if [ "${action}" = "enable" ]; then
            if [ "${ASSUME_YES}" != true ]; then
                if ! confirm "Enable Container Insights on ${region}/${cluster}? (y/N): "; then
                    print_info "  Skipped ${region}/${cluster}."
                    CLUSTER_OUTCOMES+=("${region}|${cluster}|skipped|declined at the prompt")
                    continue
                fi
            fi
            enable_cluster "${region}" "${cluster}" "${addon}" "${missing}" || any_failed=true
        else
            if [ "${ASSUME_YES}" != true ]; then
                if ! confirm "Remove Container Insights from ${region}/${cluster}? (y/N): "; then
                    print_info "  Skipped ${region}/${cluster}."
                    CLUSTER_OUTCOMES+=("${region}|${cluster}|skipped|declined at the prompt")
                    continue
                fi
            fi
            disable_cluster "${region}" "${cluster}" || any_failed=true
        fi
    done

    [ "${any_failed}" = true ] && return 1
    return 0
}

report_cluster_outcomes() {
    [ ${#CLUSTER_OUTCOMES[@]} -eq 0 ] && return 0

    echo
    print_info "=== What this run changed ==="
    echo

    local record region cluster class detail
    for record in "${CLUSTER_OUTCOMES[@]}"; do
        IFS='|' read -r region cluster class detail <<< "${record}"
        case "${class}" in
            applied) echo "  ✓ ${region}/${cluster} — ${detail}" ;;
            removed) echo "  ✓ ${region}/${cluster} — ${detail}" ;;
            skipped) echo "  · ${region}/${cluster} — ${detail}" ;;
            *)       echo "  ✗ ${region}/${cluster} — ${detail}" ;;
        esac
    done
}

# ─── Summary ──────────────────────────────────────────────────────────────────

display_summary() {
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    print_info "=== EKS prerequisites summary ==="

    print_skipped_regions
    print_fargate_and_karpenter_notes
    print_enhanced_insights_notes
    print_no_backfill_warning

    local missing
    missing=$(count_clusters_missing_insights)
    if [ "${missing}" -gt 0 ]; then
        echo
        print_warning "${missing} cluster(s) cannot produce utilization data today."
        echo "  Frugal will report them as UNMEASURED rather than healthy — but the waste"
        echo "  is still there, and still unpriced."
        print_cluster_remediation
    fi

    print_scad_pointer

    echo
    echo "See aws/EKS_PREREQUISITES.md for what each prerequisite unlocks."
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ─── --undo ───────────────────────────────────────────────────────────────────

# Unlike the GKE script's --undo, this one CAN reverse what it did: removing the addon
# stops the metric and log-ingestion charges. What it cannot do is remove the bill
# already incurred, or the log groups the addon created - those may be the only copy of
# those logs the customer has, so the script prints the delete commands instead of
# running them.
print_undo_caveats() {
    echo
    print_warning "Removing the addon does not remove everything it created."
    echo
    echo "  Stopped by removing the addon:  new metric publication, new log ingestion."
    echo "  NOT stopped:                    storage charges for the logs already shipped."
    echo
    echo "  The log groups below remain, with whatever retention they currently have. They"
    echo "  may be the only copy of those logs you have, so this script will not delete"
    echo "  them for you."

    # Mirrors render_log_group_table: collect_log_groups returns early without jq, so the
    # list is empty for a reason that has nothing to do with what exists in the account.
    # Claiming "none found" here would tell someone their Never-Expire groups were gone.
    if [ "${HAS_JQ}" = false ]; then
        echo
        echo "  (jq is not installed, so the log groups were not enumerated. Check for"
        echo "   ${LOG_GROUP_PREFIX}/* in each audited region before assuming there are none.)"
        return 0
    fi

    if [ ${#LOG_GROUP_RECORDS[@]} -eq 0 ]; then
        echo
        echo "  (No ${LOG_GROUP_PREFIX}/* log groups were found in the audited regions.)"
        return 0
    fi

    echo
    echo "  To delete them, once you are sure:"
    local record region name retention
    for record in "${LOG_GROUP_RECORDS[@]}"; do
        IFS='|' read -r region name retention <<< "${record}"
        echo "    aws logs delete-log-group --region ${region} --log-group-name ${name}"
    done
    echo
    echo "  To keep them but cap the storage cost instead:"
    echo "    aws logs put-retention-policy --region REGION --log-group-name NAME --retention-in-days ${DEFAULT_RETENTION_DAYS}"

    echo
    echo "  The CloudWatchAgentServerPolicy attachments on your node roles are also left"
    echo "  in place. They grant no read access to your data and cost nothing; detach them"
    echo "  manually if you want the roles back exactly as they were:"
    local record2 region2 cluster addon ng fg roles missing role
    for record2 in "${CLUSTER_RECORDS[@]:-}"; do
        [ -z "${record2}" ] && continue
        IFS='|' read -r region2 cluster addon ng fg roles missing <<< "${record2}"
        for role in ${roles}; do
            echo "    aws iam detach-role-policy --role-name ${role} --policy-arn ${CW_AGENT_POLICY_ARN}"
        done
    done | sort -u
}

# ─── Main ─────────────────────────────────────────────────────────────────────

run_audit() {
    discover_regions
    discover_clusters
    render_cluster_table
    render_log_group_table
    print_control_plane_cost
}

main() {
    print_info "Auditing EKS cost-analysis prerequisites in account ${ACCOUNT_ID}..."
    run_audit

    # --audit-only is strictly read-only: no offer, no prompts, no mutation.
    if [ "${AUDIT_ONLY}" = true ]; then
        display_summary
        exit 0
    fi

    local action="${INSIGHTS_ACTION}"

    if [ -z "${action}" ]; then
        local missing
        missing=$(count_clusters_missing_insights)
        if [ "${missing}" -eq 0 ]; then
            display_summary
            exit 0
        fi
        # The offer must be INVISIBLE without a terminal, not merely defaulted: a bare
        # read at EOF is a silent `set -e` exit.
        if [ ! -t 0 ]; then
            display_summary
            exit 0
        fi
        print_cost_rate_caveats
        echo
        if ! confirm "Enable Container Insights on these ${missing} cluster(s) now? (y/N): "; then
            print_info "No changes made."
            display_summary
            exit 0
        fi
        action="enable"
    elif [ "${ASSUME_YES}" != true ] && [ ! -t 0 ]; then
        print_error "No terminal is attached, so the per-cluster confirmations cannot be shown."
        print_error "Re-run with --yes to apply without prompting, or --audit-only to just audit."
        exit 1
    elif [ "${action}" = "enable" ]; then
        print_cost_rate_caveats
    fi

    select_pending_clusters "${action}"

    if [ ${#PENDING_CLUSTERS[@]} -eq 0 ]; then
        if [ "${action}" = "enable" ]; then
            local still_missing
            still_missing=$(count_clusters_missing_insights)
            if [ "${still_missing}" -gt 0 ]; then
                # select_pending_clusters drops clusters with no managed node group, so
                # an estate of only Fargate or Karpenter clusters lands here having been
                # offered an enable that this script cannot perform.
                print_warning "${still_missing} cluster(s) still need Container Insights, but none has a managed node group."
                echo "  This script attaches CloudWatchAgentServerPolicy to node-group instance"
                echo "  roles, and there is none to attach to. Nothing was changed."
                echo "  See the Fargate and Karpenter notes below for what to do instead."
            else
                print_info "Every cluster this script can act on already has Container Insights."
            fi
        else
            print_info "No cluster in the audited regions has Container Insights installed."
        fi
        [ "${UNDO_MODE}" = true ] && print_undo_caveats
        display_summary
        exit 0
    fi

    if [ "${UNDO_MODE}" = true ]; then
        print_undo_caveats
        echo
        if [ "${ASSUME_YES}" != true ] && ! confirm "Continue and remove the addon from ${#PENDING_CLUSTERS[@]} cluster(s)? (y/N): "; then
            print_info "No changes made."
            display_summary
            exit 0
        fi
    fi

    local rc=0
    apply_action "${action}" || rc=$?

    report_cluster_outcomes
    # Already printed in full before the confirmation prompt -- a second full copy reads
    # as new information. One line pointing back at it is enough.
    if [ "${UNDO_MODE}" = true ] && [ "${rc}" -eq 0 ]; then
        echo
        print_info "The --undo caveats printed above still apply: the log groups and the node-role policy attachments remain."
    fi
    display_summary

    # An explicit --enable/--no-enable run that failed to apply what the caller asked
    # for must exit non-zero. The audit path never reaches here.
    exit "${rc}"
}

parse_arguments "$@"
preflight
main
