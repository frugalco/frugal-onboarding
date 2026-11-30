#!/bin/bash

# Script to audit (and optionally configure) the AWS billing prerequisites Frugal needs
# for per-workload Kubernetes COST attribution:
#
#   1. Split cost allocation data (SCAD) enabled for EKS
#   2. A Cost and Usage Report carrying SPLIT_COST_ALLOCATION_DATA + RESOURCES, HOURLY
#   3. The six aws:eks:* cost allocation tags, activated
#   4. s3:GetObject for Frugal on the CUR bucket
#
# Frugal reads the CUR by streaming the gzipped CSV straight out of S3. There is no
# Athena client, no Glue table and no workgroup, so none of the athena:* / glue:*
# permissions those would need are requested here.
#
# The utilization side of the story is audited by the sibling script
# frugal-eks-setup.sh, which runs per member account. The two are independent: SCAD
# records what pods RESERVED and never what they used, so it cannot power the
# right-sizing analysis on its own.
#
# Usage: ./frugal-cur-setup.sh [options]
#
# CONTRACT: the audit path never mutates anything and always exits 0, even when it
# finds problems - it is meant to be safe to run in CI and to circulate internally.
# Non-zero is reserved for "could not run at all" (bad arguments, wrong account, no
# credentials) and for explicit --enable / --undo runs that failed to apply a change
# the caller asked for.
#
# THIS SCRIPT MUST RUN IN THE PAYER ACCOUNT. Split cost allocation data is an
# organization-level preference and the CUR is delivered to the management account.
# Running it in the member account that happens to host the cluster does nothing, and
# that is the single most common way this step goes wrong - so it is checked first and
# refused loudly rather than warned about.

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

# The legacy CUR API is a us-east-1-only endpoint regardless of where the bucket lives.
# Calling it in any other region fails to resolve, which reads as "no reports exist".
CUR_API_REGION="us-east-1"

DEFAULT_REPORT_NAME="frugal-cur"

# All three are required, and each fails differently:
#   RESOURCES                  - without it there are no resource IDs, so the control
#                                plane cost (which carries no cluster tag) cannot be
#                                joined to a cluster at all
#   SPLIT_COST_ALLOCATION_DATA - without it there are no per-pod rows
#   HOURLY                     - daily granularity collapses the split rows
REQUIRED_SCHEMA_ELEMENTS="RESOURCES SPLIT_COST_ALLOCATION_DATA"
REQUIRED_TIME_UNIT="HOURLY"

# The six AWS-generated tags that carry Kubernetes identity into the CUR. They are
# INACTIVE by default: an inactive tag still exists on the resource, it simply never
# becomes a CUR column.
EKS_TAG_KEYS="aws:eks:cluster-name aws:eks:namespace aws:eks:node aws:eks:workload-name aws:eks:workload-type aws:eks:deployment"

# Karpenter stamps this UserDefined tag on every EC2 instance and EBS volume it
# launches. Activating it (cost allocation, not --enable's CUR/tags-only scope) gives
# Frugal a bill-measured EKS trend on estates that skip the CUR entirely: Frugal maps
# the nodepool names to their clusters.
KARPENTER_NODEPOOL_TAG="karpenter.sh/nodepool"

# How far back a cost allocation tag backfill can reach. AWS's own limit; see
# https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/cost-allocation-backfill.html
BACKFILL_MONTHS_BACK=12

# Sids this script owns in the bucket policy. Named so --undo can remove exactly what
# was added without touching statements the customer wrote.
SID_BILLING_WRITE="FrugalCurBillingReportsWrite"
SID_FRUGAL_READ="FrugalCurReadAccess"

BILLING_REPORTS_SERVICE="billingreports.amazonaws.com"

# ─── Globals ──────────────────────────────────────────────────────────────────

REPORT_NAME="${DEFAULT_REPORT_NAME}"
BUCKET_NAME=""
BUCKET_PREFIX="cur"
FRUGAL_ROLE_ARN=""
AWS_PROFILE_NAME=""
COUNT_ROWS=false

AUDIT_ONLY=true
ENABLE_MODE=false
UNDO_MODE=false
ASSUME_YES=false
TAGS_ONLY=false

ACCOUNT_ID=""
PAYER_ACCOUNT_ID=""

# The report definition this script decided to work with, and what is wrong with it.
FOUND_REPORT_JSON=""
# True when the report in FOUND_REPORT_JSON already existed and we adopted it, false
# when this script created it. The only thing that makes deleting it safe.
REPORT_ADOPTED=false
REPORT_ISSUES=()
# The aws:eks:* keys the audit saw as Active. --tags-only --undo deactivates only these,
# so a key that is inactive or not yet generated is never sent.
EKS_TAGS_ACTIVE=()
# "key|state|detail" for the audit table
AUDIT_ROWS=()

# ─── Usage ────────────────────────────────────────────────────────────────────

show_usage() {
    echo "Usage: $0 [options]"
    echo ""
    echo "Audits the payer-account billing configuration Frugal needs to attribute EKS"
    echo "spend to individual Kubernetes workloads, then offers to configure it."
    echo ""
    echo "Options:"
    echo "  --report-name <name>     CUR report name (default: ${DEFAULT_REPORT_NAME})"
    echo "  --bucket <name>          S3 bucket for the CUR (default: ${DEFAULT_REPORT_NAME}-<account-id>)"
    echo "  --prefix <prefix>        S3 key prefix within the bucket (default: ${BUCKET_PREFIX})"
    echo "  --frugal-role-arn <arn>  Grant this principal s3:GetObject, s3:ListBucket and"
    echo "                           s3:GetBucketLocation via the bucket policy"
    echo "                           (needed only when Frugal's role is in another account)"
    echo "  --count-rows             Also count CUR rows - DOWNLOADS the report, can be slow"
    echo "  --profile <name>         AWS CLI profile to use"
    echo "  --audit-only             Audit and stop; never prompts, never changes anything (default)"
    echo "  --enable                 Create or repair the CUR, activate the tags, grant access"
    echo "  --undo                   Remove what this script created; explain what it cannot undo"
    echo "  --tags-only              Scope modifier, combines with --audit-only/--enable/--undo:"
    echo "                           skip the bucket/CUR steps entirely and touch only the cost"
    echo "                           allocation tags (aws:eks:* and karpenter.sh/nodepool). With"
    echo "                           --undo, deactivates the active aws:eks:* tags - including"
    echo "                           ones active before Frugal - and leaves karpenter.sh/nodepool."
    echo "  --yes                    Non-interactive; requires --enable or --undo"
    echo "  -h, --help               Show this help"
    echo ""
    echo "  --audit-only, --enable and --undo are mutually exclusive. --tags-only combines with"
    echo "  any one of them."
    echo ""
    echo "Examples:"
    echo "  What is configured today, and how big is the report? (default)"
    echo "    $0 --audit-only"
    echo ""
    echo "  Configure everything, including the cross-account bucket grant:"
    echo "    $0 --enable --frugal-role-arn arn:aws:iam::123456789012:role/frugal-readonly"
    echo ""
    echo "  Audit including a row count (downloads the report):"
    echo "    $0 --audit-only --count-rows"
    echo ""
    echo "  Activate the EKS cost allocation tags without a CUR - no bucket, no report:"
    echo "    $0 --tags-only --enable"
    echo ""
    echo "RUN THIS IN THE PAYER ACCOUNT. Split cost allocation data is configured on the"
    echo "organization's management account and the CUR is delivered there; running it in a"
    echo "member account does nothing. The script checks and refuses."
    echo ""
    echo "Split cost allocation data has NO BACKFILL and enabling takes UP TO 24 HOURS; do it"
    echo "on day one of onboarding, not on analysis day. The cost allocation TAGS are"
    echo "different: AWS can backfill their current activation status up to 12 months after"
    echo "the fact (--enable offers this). See aws/EKS_PREREQUISITES.md."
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
            --report-name)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--report-name requires a name"
                    exit 1
                fi
                REPORT_NAME="$2"
                shift 2
                ;;
            --bucket)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--bucket requires a bucket name"
                    exit 1
                fi
                BUCKET_NAME="$2"
                shift 2
                ;;
            --prefix)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--prefix requires a key prefix"
                    exit 1
                fi
                # A trailing slash produces a double slash in every CUR key, which is a
                # valid but confusing S3 path and breaks naive prefix matching later.
                BUCKET_PREFIX="${2%/}"
                shift 2
                ;;
            --frugal-role-arn)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--frugal-role-arn requires an IAM role or user ARN"
                    exit 1
                fi
                FRUGAL_ROLE_ARN="$2"
                if [[ ! "${FRUGAL_ROLE_ARN}" =~ ^arn:aws[a-z-]*:iam::[0-9]{12}:(role|user)/.+$ ]]; then
                    print_error "Invalid IAM ARN: ${FRUGAL_ROLE_ARN}"
                    print_error "Expected: arn:aws:iam::123456789012:role/frugal-readonly"
                    exit 1
                fi
                shift 2
                ;;
            --count-rows)
                COUNT_ROWS=true
                shift
                ;;
            --profile)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    print_error "--profile requires a profile name"
                    exit 1
                fi
                AWS_PROFILE_NAME="$2"
                shift 2
                ;;
            --audit-only)
                AUDIT_ONLY=true
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --enable)
                ENABLE_MODE=true
                AUDIT_ONLY=false
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --undo)
                UNDO_MODE=true
                AUDIT_ONLY=false
                mode_flags=$((mode_flags + 1))
                shift
                ;;
            --tags-only)
                # A scope modifier, not a mode: it narrows whichever of --audit-only /
                # --enable / --undo is in effect, so it must not count toward mode_flags.
                TAGS_ONLY=true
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

    if [ "${mode_flags}" -gt 1 ]; then
        print_error "--audit-only, --enable and --undo are mutually exclusive"
        exit 1
    fi

    # "Non-interactive" must never be able to silently mean "mutate".
    if [ "${ASSUME_YES}" = true ] && [ "${ENABLE_MODE}" = false ] && [ "${UNDO_MODE}" = false ]; then
        print_error "--yes requires --enable or --undo"
        print_error "The default mode is already non-interactive and read-only."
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
    export AWS_PAGER=""

    # Unlike frugal-eks-setup.sh, jq is required rather than optional here: the CUR
    # manifest and the bucket policy are both structured documents this script has to
    # read and, in --enable, rewrite. Degrading gracefully would mean silently skipping
    # the checks that matter most.
    if ! command -v jq &> /dev/null; then
        print_error "jq is not installed. This script requires jq to read the CUR manifest"
        print_error "and to edit the bucket policy without clobbering existing statements."
        echo ""
        echo "  macOS:   brew install jq"
        echo "  Ubuntu:  sudo apt-get install jq"
        exit 1
    fi

    if ! ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null); then
        print_error "AWS CLI is not configured or authenticated. Please run:"
        echo "  aws configure"
        echo "or set AWS credentials via environment variables"
        exit 1
    fi

    if [ -z "${BUCKET_NAME}" ]; then
        BUCKET_NAME="${DEFAULT_REPORT_NAME}-${ACCOUNT_ID}"
    fi
}

# The likeliest support issue this whole script exists to prevent. A member account can
# hold the cluster, the nodes and the workloads and still have nothing to configure
# here: SCAD is an organization preference and the CUR belongs to the payer.
require_payer_account() {
    local output rc=0
    output=$(aws organizations describe-organization --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        # Two very different situations produce a failure here, and conflating them
        # would either block a legitimate standalone account or wave through a member
        # account that simply cannot read the Organizations API.
        case "${output}" in
            *AWSOrganizationsNotInUseException*)
                print_info "This account is not part of an AWS Organization, so it is its own payer."
                PAYER_ACCOUNT_ID="${ACCOUNT_ID}"
                return 0
                ;;
            *)
                print_error "Could not determine which account is the payer:"
                print_error "  ${output}"
                echo
                print_error "organizations:DescribeOrganization is denied to member accounts by"
                print_error "default, so this failure usually means you are NOT in the payer."
                print_error "Re-run in the AWS Organizations management account."
                exit 1
                ;;
        esac
    fi

    PAYER_ACCOUNT_ID=$(echo "${output}" | jq -r '.Organization.MasterAccountId')

    if [ "${ACCOUNT_ID}" != "${PAYER_ACCOUNT_ID}" ]; then
        echo
        print_error "=== Wrong account ==="
        print_error "You are in account ${ACCOUNT_ID}, but the payer is ${PAYER_ACCOUNT_ID}."
        echo
        echo "  Split cost allocation data is an organization-level preference, and the Cost"
        echo "  and Usage Report is delivered to the management account. Configuring them"
        echo "  from a member account is not possible - not merely restricted."
        echo
        echo "  Re-run against the payer:"
        echo "    $0 --profile <payer-profile>"
        echo
        print_error "Nothing has been changed."
        exit 1
    fi

    print_info "Confirmed: account ${ACCOUNT_ID} is the organization's payer."
}

# ─── Table rendering ──────────────────────────────────────────────────────────

fit() {
    local text="$1" width="${2:-72}"
    if [ "${#text}" -le "${width}" ]; then
        echo "${text}"
    else
        echo "${text:0:$((width - 3))}..."
    fi
}

record_check() {
    AUDIT_ROWS+=("$1|$2|$3")
}

render_audit_table() {
    echo
    print_info "=== Billing configuration ==="
    echo
    echo "┌────┬──────────────────────────────────────┬──────────────────────────────────────────────────────────────────────────┐"
    printf "│    │ %-36s │ %-72s │\n" "Prerequisite" "State"
    echo "├────┼──────────────────────────────────────┼──────────────────────────────────────────────────────────────────────────┤"

    local row key state detail marker
    for row in "${AUDIT_ROWS[@]}"; do
        IFS='|' read -r key state detail <<< "${row}"
        case "${state}" in
            ok)      marker="✓" ;;
            unknown) marker="?" ;;
            *)       marker="+" ;;
        esac
        # Marker padded to two display columns; printf pads bytes, not columns.
        printf "│ %s │ %-36s │ %-72s │\n" "${marker} " "$(fit "${key}" 36)" "$(fit "${detail}" 72)"
    done

    echo "└────┴──────────────────────────────────────┴──────────────────────────────────────────────────────────────────────────┘"
    echo
    echo "Legend: ✓ = configured, + = missing or wrong, ? = could not be determined"
}

# ─── Phase 1: the report definition ───────────────────────────────────────────

# Prefers a report that already carries everything Frugal needs over one merely
# matching --report-name: a customer with an existing correctly-configured CUR should
# not be told to create a second one.
find_report_definition() {
    local output rc=0
    output=$(aws cur describe-report-definitions --region "${CUR_API_REGION}" --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        record_check "CUR report definition" "unknown" "cur:DescribeReportDefinitions denied"
        REPORT_ISSUES+=("cannot-read")
        return 0
    fi

    local qualified
    qualified=$(echo "${output}" | jq -c --arg unit "${REQUIRED_TIME_UNIT}" '
        [ .ReportDefinitions[]
          | select(.TimeUnit == $unit)
          | select((.AdditionalSchemaElements // []) | index("RESOURCES"))
          | select((.AdditionalSchemaElements // []) | index("SPLIT_COST_ALLOCATION_DATA")) ]
        | first // empty')

    if [ -n "${qualified}" ]; then
        FOUND_REPORT_JSON="${qualified}"
        local name bucket prefix
        name=$(echo "${qualified}" | jq -r '.ReportName')
        bucket=$(echo "${qualified}" | jq -r '.S3Bucket')
        prefix=$(echo "${qualified}" | jq -r '.S3Prefix')
        record_check "CUR report definition" "ok" "${name} -> s3://${bucket}/${prefix}"
        # Adopt the report we found; --bucket/--prefix were only ever defaults.
        REPORT_NAME="${name}"
        BUCKET_NAME="${bucket}"
        BUCKET_PREFIX="${prefix}"
        # ADOPTED, not created. --undo must never delete this: it is the customer's own
        # report, it may feed their Athena or QuickSight, and print_undo_caveats promises
        # we do not destroy their billing records.
        REPORT_ADOPTED=true
        return 0
    fi

    # No qualifying report. Is there one under our name that is merely misconfigured?
    local named
    named=$(echo "${output}" | jq -c --arg n "${REPORT_NAME}" \
        '[ .ReportDefinitions[] | select(.ReportName == $n) ] | first // empty')

    if [ -n "${named}" ]; then
        FOUND_REPORT_JSON="${named}"
        # PRE-EXISTING, merely misconfigured -- and pre-existing is the whole test for
        # whether --undo may delete it. Leaving this false let --undo destroy a customer's
        # own CUR just because it lacked a schema element. Provenance cannot be recomputed
        # from present-tense qualification state: a report this script created and a
        # report the customer created look identical on a later run, so the tie is broken
        # in the direction that cannot lose data.
        REPORT_ADOPTED=true
        local missing="" unit elements element
        unit=$(echo "${named}" | jq -r '.TimeUnit')
        elements=$(echo "${named}" | jq -r '(.AdditionalSchemaElements // [])[]' | tr '\n' ' ')
        for element in ${REQUIRED_SCHEMA_ELEMENTS}; do
            case " ${elements} " in
                *" ${element} "*) ;;
                *) missing="${missing}${element} " ;;
            esac
        done
        if [ "${unit}" != "${REQUIRED_TIME_UNIT}" ]; then
            missing="${missing}TimeUnit=${REQUIRED_TIME_UNIT} (is ${unit}) "
        fi
        record_check "CUR report definition" "missing" "${REPORT_NAME} exists but lacks: ${missing% }"
        REPORT_ISSUES+=("needs-repair")
        BUCKET_NAME=$(echo "${named}" | jq -r '.S3Bucket')
        BUCKET_PREFIX=$(echo "${named}" | jq -r '.S3Prefix')
        return 0
    fi

    local total
    total=$(echo "${output}" | jq -r '.ReportDefinitions | length')
    if [ "${total}" -gt 0 ]; then
        record_check "CUR report definition" "missing" \
            "${total} report(s) exist, none with SCAD + RESOURCES + HOURLY"
    else
        record_check "CUR report definition" "missing" "no Cost and Usage Report is configured"
    fi
    REPORT_ISSUES+=("needs-create")
}

# ─── Phase 2: the manifest ────────────────────────────────────────────────────

# The only way to answer "is split cost allocation data ACTUALLY arriving?". The report
# definition says what was REQUESTED; the manifest says what AWS is delivering. They
# diverge for up to 24 hours after a change, and permanently if the preference itself
# was never turned on - which has no API to read.
latest_manifest_key() {
    local keys
    keys=$(aws s3api list-objects-v2 --bucket "${BUCKET_NAME}" \
        --prefix "${BUCKET_PREFIX}/${REPORT_NAME}/" \
        --query "Contents[?ends_with(Key, '${REPORT_NAME}-Manifest.json')].Key" \
        --output text 2>/dev/null || true)

    [ -z "${keys}" ] || [ "${keys}" = "None" ] && return 1

    # Keys embed the billing period as <prefix>/<report>/YYYYMMDD-YYYYMMDD/..., so a
    # lexical sort is a chronological sort. The last one is the current period.
    echo "${keys}" | tr '\t' '\n' | sort | tail -1
}

audit_manifest() {
    local key
    if ! key=$(latest_manifest_key); then
        record_check "Split line items delivered" "unknown" "no CUR manifest found in s3://${BUCKET_NAME}/${BUCKET_PREFIX}"
        record_check "Report size" "unknown" "nothing delivered yet"
        return 0
    fi

    local manifest
    if ! manifest=$(aws s3 cp "s3://${BUCKET_NAME}/${key}" - 2>/dev/null); then
        record_check "Split line items delivered" "unknown" "s3:GetObject denied on the manifest"
        return 0
    fi

    local split_columns
    split_columns=$(echo "${manifest}" | jq -r '[.columns[]? | select(.category == "splitLineItem")] | length')

    if [ "${split_columns}" -gt 0 ]; then
        record_check "Split line items delivered" "ok" "${split_columns} splitLineItem/* columns in the latest manifest"
    else
        # This is the state that looks configured and produces nothing: the report asked
        # for SCAD, but the account-level preference was never enabled.
        record_check "Split line items delivered" "missing" \
            "manifest has no splitLineItem/* columns - the preference is off, or <24h old"
        REPORT_ISSUES+=("preference-off")
    fi

    audit_report_size "${manifest}" "${key}"
}

# The datum that decides whether a given customer can be served by a streaming S3 read.
# Legacy CUR redelivers the FULL MONTH TO DATE on every delivery, so this grows through
# the month and resets - a figure taken on the 2nd is not the figure for the 28th.
audit_report_size() {
    local manifest="$1" manifest_key="$2"

    local report_keys count total_bytes=0 size
    report_keys=$(echo "${manifest}" | jq -r '.reportKeys[]?')
    if [ -z "${report_keys}" ]; then
        record_check "Report size" "unknown" "the manifest lists no report parts"
        return 0
    fi

    count=$(echo "${report_keys}" | wc -l | tr -d ' ')

    local rkey
    while IFS= read -r rkey; do
        [ -z "${rkey}" ] && continue
        size=$(aws s3api head-object --bucket "${BUCKET_NAME}" --key "${rkey}" \
            --query 'ContentLength' --output text 2>/dev/null || echo 0)
        [ "${size}" = "None" ] && size=0
        total_bytes=$((total_bytes + size))
    done <<< "${report_keys}"

    local human period
    human=$(awk -v b="${total_bytes}" 'BEGIN { printf "%.1f MB", b / 1048576 }')
    # <prefix>/<report>/YYYYMMDD-YYYYMMDD/<report>-Manifest.json
    period=$(basename "$(dirname "${manifest_key}")")

    local detail="${human} gzipped across ${count} part(s), billing period ${period}"

    if [ "${COUNT_ROWS}" = true ]; then
        print_info "Counting rows - this downloads ${human} and may take a while..."
        local rows=0 part_rows
        while IFS= read -r rkey; do
            [ -z "${rkey}" ] && continue
            part_rows=$(aws s3 cp "s3://${BUCKET_NAME}/${rkey}" - 2>/dev/null | gunzip -c 2>/dev/null | wc -l | tr -d ' ') || part_rows=0
            rows=$((rows + part_rows))
        done <<< "${report_keys}"
        # One header line per part, and the header is not data.
        rows=$((rows - count))
        detail="${detail}, ${rows} rows"
    fi

    record_check "Report size" "ok" "${detail}"
}

# ─── Phase 3: the cost allocation tags ────────────────────────────────────────

# The most confusing failure on this page: with the tags inactive the CUR still gets
# split line items, so the report looks right - but every row's workload identity is
# blank, which is indistinguishable from SCAD being off.
audit_cost_allocation_tags() {
    local output rc=0
    output=$(aws ce list-cost-allocation-tags --type AWSGenerated --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        record_check "aws:eks:* cost allocation tags" "unknown" "ce:ListCostAllocationTags denied"
        has_issue "tags-unknown" || REPORT_ISSUES+=("tags-unknown")
        return 0
    fi

    local active inactive="" absent="" key status
    active=0
    for key in ${EKS_TAG_KEYS}; do
        status=$(echo "${output}" | jq -r --arg k "${key}" \
            '(.CostAllocationTags[] | select(.TagKey == $k) | .Status) // "ABSENT"')
        case "${status}" in
            Active) active=$((active + 1)); EKS_TAGS_ACTIVE+=("${key}") ;;
            ABSENT) absent="${absent}${key#aws:eks:} " ;;
            *)      inactive="${inactive}${key#aws:eks:} " ;;
        esac
    done

    if [ "${active}" -eq 6 ]; then
        record_check "aws:eks:* cost allocation tags" "ok" "all 6 activated"
        return 0
    fi

    local detail="${active}/6 activated"
    [ -n "${inactive}" ] && detail="${detail}; inactive: ${inactive% }"
    # A tag AWS has never seen on any resource is not listed at all. That is normal
    # before the first EKS workload runs, and is not the same as inactive.
    [ -n "${absent}" ] && detail="${detail}; not yet generated: ${absent% }"
    record_check "aws:eks:* cost allocation tags" "missing" "${detail}"
    REPORT_ISSUES+=("tags-inactive")
}

# Only Karpenter v1+ estates carry this tag, and it is UserDefined, not AWS-generated -
# a separate ce:ListCostAllocationTags call with --type UserDefined. Present-but-inactive
# is the interesting case: activating it is what lets a bill-measured EKS trend exist on
# an account that never ran the CUR half of this script at all.
audit_karpenter_nodepool_tag() {
    local output rc=0
    output=$(aws ce list-cost-allocation-tags --type UserDefined --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        record_check "${KARPENTER_NODEPOOL_TAG} tag" "unknown" "ce:ListCostAllocationTags denied"
        has_issue "tags-unknown" || REPORT_ISSUES+=("tags-unknown")
        return 0
    fi

    local status
    status=$(echo "${output}" | jq -r --arg k "${KARPENTER_NODEPOOL_TAG}" \
        '(.CostAllocationTags[] | select(.TagKey == $k) | .Status) // "ABSENT"')

    case "${status}" in
        Active)
            record_check "${KARPENTER_NODEPOOL_TAG} tag" "ok" "activated - gives EKS a bill-measured trend without aws:eks:cluster-name (Karpenter v1, pool names unique per cluster)"
            ;;
        ABSENT)
            record_check "${KARPENTER_NODEPOOL_TAG} tag" "unknown" "not seen on any resource - not a Karpenter estate, or too new to appear"
            ;;
        *)
            record_check "${KARPENTER_NODEPOOL_TAG} tag" "missing" "present but inactive - activating it gives EKS a bill-measured trend (Karpenter v1, pool names unique per cluster)"
            REPORT_ISSUES+=("karpenter-tag-inactive")
            ;;
    esac
}

# ─── Phase 4: bucket access ───────────────────────────────────────────────────

get_bucket_policy_json() {
    local output rc=0
    output=$(aws s3api get-bucket-policy --bucket "${BUCKET_NAME}" --query Policy --output text 2>&1) || rc=$?
    if [ "${rc}" -ne 0 ]; then
        case "${output}" in
            *NoSuchBucketPolicy*) echo '{"Version":"2012-10-17","Statement":[]}' ;;
            *) return 1 ;;
        esac
        return 0
    fi
    echo "${output}"
}

audit_bucket_access() {
    if ! aws s3api head-bucket --bucket "${BUCKET_NAME}" >/dev/null 2>&1; then
        record_check "CUR bucket" "missing" "s3://${BUCKET_NAME} does not exist or is unreachable"
        REPORT_ISSUES+=("no-bucket")
        record_check "Frugal read access" "unknown" "no bucket to grant on"
        return 0
    fi
    record_check "CUR bucket" "ok" "s3://${BUCKET_NAME}"

    local policy
    if ! policy=$(get_bucket_policy_json); then
        record_check "Frugal read access" "unknown" "s3:GetBucketPolicy denied"
        return 0
    fi

    # A bucket policy Principal is legally either an object or the bare string "*", and
    # `.Principal.Service` throws outright on the string form. Real customer buckets do
    # carry "*" statements, so every Principal read here has to be shape-tolerant.
    local writes_ok
    writes_ok=$(echo "${policy}" | jq -r --arg svc "${BILLING_REPORTS_SERVICE}" '
        def principal_services:
          if (.Principal | type) != "object" then []
          else ((.Principal.Service // []) | if type == "string" then [.] else . end)
          end;
        def statements:
          (.Statement // []) | if type == "object" then [.] else . end;
        [ statements[] | select(principal_services | index($svc)) ] | length')
    if [ "${writes_ok}" -gt 0 ]; then
        record_check "Billing can write to the bucket" "ok" "${BILLING_REPORTS_SERVICE} is granted"
    else
        record_check "Billing can write to the bucket" "missing" \
            "${BILLING_REPORTS_SERVICE} has no statement - put-report-definition will fail"
        REPORT_ISSUES+=("no-billing-write")
    fi

    if [ -z "${FRUGAL_ROLE_ARN}" ]; then
        # Cross-account S3 needs BOTH the IAM policy on Frugal's side and a bucket policy
        # here. Same-account needs only the IAM policy, so silence is the right answer
        # when we have not been told which principal to look for.
        record_check "Frugal read access" "unknown" "pass --frugal-role-arn to check the bucket policy"
        return 0
    fi

    local granted
    granted=$(echo "${policy}" | jq -r --arg arn "${FRUGAL_ROLE_ARN}" '
        def as_list: if type == "string" then [.] else (. // []) end;
        def principal_aws:
          if (.Principal | type) != "object" then []
          else (.Principal.AWS | as_list)
          end;
        def statements:
          (.Statement // []) | if type == "object" then [.] else . end;
        [ statements[]
          | select(.Effect == "Allow")
          | select(principal_aws | index($arn))
          | select((.Action | as_list) | any(. == "s3:GetObject" or . == "s3:*")) ] | length')

    if [ "${granted}" -gt 0 ]; then
        record_check "Frugal read access" "ok" "${FRUGAL_ROLE_ARN} can read the bucket"
    else
        record_check "Frugal read access" "missing" "${FRUGAL_ROLE_ARN} has no s3:GetObject here"
        REPORT_ISSUES+=("no-frugal-read")
    fi
}

# ─── The preference that has no API ───────────────────────────────────────────

# There is no AWS API that reads or sets the split-cost-allocation preference: it lives
# in the Billing console. The only observable proxy is whether splitLineItem/* columns
# appear in the delivered manifest, which is what audit_manifest checks. If AWS has
# since shipped an API for it, this script does not use it yet.
print_preference_instructions() {
    echo
    print_warning "The split cost allocation preference is CONSOLE-ONLY."
    echo
    echo "  No AWS API reads or sets it, so this script can neither enable it nor report"
    echo "  it directly. What it can do is check whether the delivered report actually"
    echo "  contains splitLineItem/* columns - which is the only proof that matters."
    echo
    echo "  Enable it at:"
    echo "    Billing and Cost Management -> Cost Management Preferences ->"
    echo "    Split cost allocation data -> 'Include Amazon Elastic Kubernetes Service'"
    echo
    echo "  https://console.aws.amazon.com/billing/home#/preferences/costmanagement"
}

# ─── Summary ──────────────────────────────────────────────────────────────────

has_issue() {
    local wanted="$1" issue
    for issue in "${REPORT_ISSUES[@]:-}"; do
        [ "${issue}" = "${wanted}" ] && return 0
    done
    return 1
}

# The action list below says WHAT will change; this says why any of it is worth doing.
# The bucket-policy grant is the one action a customer would reasonably hesitate over --
# third-party read access on a billing bucket -- so the reason for it has to be on screen
# at the prompt, not in a doc. frugal-aws-setup.sh explains the IAM half of the same
# grant at its own prompt; this is the bucket-policy half.
print_why_scad() {
    echo
    print_info "=== Why this matters ==="
    echo
    echo "  Frugal reads split cost allocation data to attribute EKS spend to individual"
    echo "  workloads instead of reporting one per-cluster total."
    echo
    echo "  Those rows exist ONLY inside the CUR file in this bucket - no AWS API returns"
    echo "  them - so reading them means reading that object. The grant is read-only and"
    echo "  scoped to this one bucket; it is never granted on '*'."
    echo
    echo "  Declining is a supported outcome: Frugal still reports per-workload cost,"
    echo "  apportioned from each pod's CPU and memory requests rather than read from the"
    echo "  bill. What is lost is precision, and splitLineItem/UnusedCost - the share of"
    echo "  each node nobody reserved - which has no substitute."
}

print_no_backfill_warning() {
    echo
    print_warning "Split cost allocation data has no backfill."
    echo "  A new or modified report takes UP TO 24 HOURS to deliver with the new columns,"
    echo "  and AWS does not retroactively add split line items to periods before the"
    echo "  preference was enabled. Enabling this on the day of an analysis produces"
    echo "  nothing. Do it on day one of onboarding."
}

# Cost allocation tags are the one prerequisite on this page that AWS CAN backfill -
# SCAD and Container Insights cannot. Kept separate from print_no_backfill_warning so
# neither note reads as contradicting the other.
print_tag_backfill_note() {
    echo
    print_info "Cost allocation tags CAN be backfilled, up to ${BACKFILL_MONTHS_BACK} months."
    echo "  Unlike SCAD and Container Insights, AWS can retroactively apply a tag's CURRENT"
    echo "  activation status to past months: aws ce start-cost-allocation-tag-backfill"
    echo "  --backfill-from <first of a month>. One request per 24 hours, none while another"
    echo "  is in progress, and it only recovers cost where the tag was actually on the"
    echo "  resource at the time. --enable offers this automatically after activation."
    echo "  https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/cost-allocation-backfill.html"
}

print_utilization_pointer() {
    echo
    print_info "=== The other half: utilization ==="
    echo
    echo "  This script audits COST ATTRIBUTION only. Split cost allocation data records"
    echo "  what pods RESERVED, never what they used - measured on a live cluster,"
    echo "  splitLineItem/ActualUsage was empty on all 3,660 split rows."
    echo
    echo "  Utilization comes from Container Insights, per member account. Audit it with:"
    echo "    ./frugal-eks-setup.sh --audit-only"
    echo
    echo "  The two rails are independent: neither substitutes for the other."
}

print_remediation() {

    if has_issue "needs-create" || has_issue "needs-repair"; then
        echo
        echo "To create or repair the report manually:"
        echo "  aws cur put-report-definition --region ${CUR_API_REGION} --report-definition '{"
        echo "    \"ReportName\": \"${REPORT_NAME}\","
        echo "    \"TimeUnit\": \"${REQUIRED_TIME_UNIT}\","
        echo "    \"Format\": \"textORcsv\","
        echo "    \"Compression\": \"GZIP\","
        echo "    \"AdditionalSchemaElements\": [\"RESOURCES\", \"SPLIT_COST_ALLOCATION_DATA\"],"
        echo "    \"S3Bucket\": \"${BUCKET_NAME}\","
        echo "    \"S3Prefix\": \"${BUCKET_PREFIX}\","
        echo "    \"S3Region\": \"${CUR_API_REGION}\","
        echo "    \"RefreshClosedReports\": true,"
        echo "    \"ReportVersioning\": \"OVERWRITE_REPORT\""
        echo "  }'"
    fi

    if has_issue "tags-inactive"; then
        echo
        echo "To activate the cost allocation tags manually:"
        echo "  aws ce update-cost-allocation-tags-status --cost-allocation-tags-status \\"
        local key last
        last="${EKS_TAG_KEYS##* }"
        for key in ${EKS_TAG_KEYS}; do
            if [ "${key}" = "${last}" ]; then
                echo "    TagKey=${key},Status=Active"
            else
                echo "    TagKey=${key},Status=Active \\"
            fi
        done
    fi

    if has_issue "karpenter-tag-inactive"; then
        echo
        echo "To activate the ${KARPENTER_NODEPOOL_TAG} cost allocation tag manually:"
        echo "  aws ce update-cost-allocation-tags-status --cost-allocation-tags-status \\"
        echo "    TagKey=${KARPENTER_NODEPOOL_TAG},Status=Active"
    fi

    if has_issue "no-frugal-read" && [ -n "${FRUGAL_ROLE_ARN}" ]; then
        echo
        echo "To grant Frugal read access, BOTH sides are needed:"
        echo "  # 1. the bucket policy, here in the payer account:"
        echo "  $0 --enable --frugal-role-arn ${FRUGAL_ROLE_ARN}"
        # arn:PARTITION:iam::ACCOUNT:role/NAME -> field 5 is the account. A ##*:: strip
        # would leave "ACCOUNT:role/NAME", which is not an account id.
        local grantee_account grantee_name
        grantee_account=$(echo "${FRUGAL_ROLE_ARN}" | cut -d: -f5)
        grantee_name="${FRUGAL_ROLE_ARN##*/}"
        echo "  # 2. the IAM policy, in the account that owns that role:"
        echo "  ./frugal-aws-setup.sh ${grantee_name} ${grantee_account} --cur-bucket ${BUCKET_NAME}"
    fi

    return 0
}

display_summary() {
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    print_info "=== EKS cost attribution summary ==="

    if [ "${TAGS_ONLY}" != true ]; then
        if has_issue "preference-off" || has_issue "needs-create" || has_issue "needs-repair"; then
            print_preference_instructions
        fi
        print_no_backfill_warning
    fi

    print_tag_backfill_note
    print_remediation

    if [ "${TAGS_ONLY}" != true ]; then
        print_utilization_pointer
    fi

    echo
    echo "See aws/EKS_PREREQUISITES.md for what each prerequisite unlocks."
    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ─── Phase 5: enable ──────────────────────────────────────────────────────────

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

create_bucket_if_missing() {
    has_issue "no-bucket" || return 0

    print_info "Creating s3://${BUCKET_NAME}..."
    # us-east-1 is the one region where create-bucket must NOT be given a
    # LocationConstraint; passing it there is an InvalidLocationConstraint error.
    if ! aws s3api create-bucket --bucket "${BUCKET_NAME}" --region "${CUR_API_REGION}" 2>&1; then
        print_error "Could not create the bucket. Pick another name with --bucket."
        return 1
    fi

    # Billing writes the report here; nothing else should be able to read it.
    aws s3api put-public-access-block --bucket "${BUCKET_NAME}" \
        --public-access-block-configuration \
        "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true" >/dev/null
    aws s3api put-bucket-encryption --bucket "${BUCKET_NAME}" \
        --server-side-encryption-configuration \
        '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null

    print_info "Bucket created, public access blocked, SSE-S3 enabled."
    return 0
}

# Merges this script's statements into whatever policy already exists, keyed by Sid.
# A blind put-bucket-policy would silently delete the customer's own statements - on a
# bucket that may hold more than the CUR.
apply_bucket_policy() {
    local policy
    if ! policy=$(get_bucket_policy_json); then
        print_error "Could not read the current bucket policy; refusing to overwrite it."
        return 1
    fi

    local updated
    updated=$(echo "${policy}" | jq \
        --arg sid "${SID_BILLING_WRITE}" \
        --arg svc "${BILLING_REPORTS_SERVICE}" \
        --arg bucket "arn:aws:s3:::${BUCKET_NAME}" \
        --arg account "${ACCOUNT_ID}" '
        .Version = "2012-10-17"
        | .Statement = ((.Statement // []) | (if type == "object" then [.] else . end) | map(select(.Sid != $sid)))
        | .Statement += [{
            Sid: $sid,
            Effect: "Allow",
            Principal: { Service: $svc },
            Action: ["s3:GetBucketAcl", "s3:GetBucketPolicy", "s3:PutObject"],
            Resource: [$bucket, ($bucket + "/*")],
            Condition: { StringEquals: { "aws:SourceAccount": $account } }
          }]')

    if [ -n "${FRUGAL_ROLE_ARN}" ]; then
        updated=$(echo "${updated}" | jq \
            --arg sid "${SID_FRUGAL_READ}" \
            --arg arn "${FRUGAL_ROLE_ARN}" \
            --arg bucket "arn:aws:s3:::${BUCKET_NAME}" '
            .Statement = ((.Statement // []) | (if type == "object" then [.] else . end) | map(select(.Sid != $sid)))
            | .Statement += [{
                Sid: $sid,
                Effect: "Allow",
                Principal: { AWS: $arn },
                Action: ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"],
                Resource: [$bucket, ($bucket + "/*")]
              }]')
    fi

    print_info "Updating the bucket policy (preserving existing statements)..."
    if ! aws s3api put-bucket-policy --bucket "${BUCKET_NAME}" --policy "${updated}" 2>&1; then
        print_error "Failed to update the bucket policy."
        return 1
    fi
    print_info "Bucket policy updated."
    return 0
}

put_report_definition() {
    has_issue "needs-create" || has_issue "needs-repair" || return 0

    local definition
    definition=$(jq -n \
        --arg name "${REPORT_NAME}" \
        --arg unit "${REQUIRED_TIME_UNIT}" \
        --arg bucket "${BUCKET_NAME}" \
        --arg prefix "${BUCKET_PREFIX}" \
        --arg region "${CUR_API_REGION}" '{
        ReportName: $name,
        TimeUnit: $unit,
        Format: "textORcsv",
        Compression: "GZIP",
        AdditionalSchemaElements: ["RESOURCES", "SPLIT_COST_ALLOCATION_DATA"],
        S3Bucket: $bucket,
        S3Prefix: $prefix,
        S3Region: $region,
        RefreshClosedReports: true,
        ReportVersioning: "OVERWRITE_REPORT"
      }')

    local verb="Creating" cmd="put-report-definition" args=(--report-definition "${definition}")
    if has_issue "needs-repair"; then
        verb="Repairing"
        cmd="modify-report-definition"
        args=(--report-name "${REPORT_NAME}" --report-definition "${definition}")
    fi

    print_info "${verb} the Cost and Usage Report '${REPORT_NAME}'..."
    local output rc=0
    output=$(aws cur "${cmd}" --region "${CUR_API_REGION}" "${args[@]}" 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        if echo "${output}" | grep -q "DuplicateReportNameException"; then
            print_info "A report with this name already exists - nothing to create."
            return 0
        fi
        print_error "Failed: ${output}"
        return 1
    fi
    print_info "Report definition applied."
    return 0
}

activate_tags() {
    has_issue "tags-inactive" || has_issue "karpenter-tag-inactive" || return 0

    local statuses=() key what
    if has_issue "tags-inactive"; then
        for key in ${EKS_TAG_KEYS}; do
            statuses+=("TagKey=${key},Status=Active")
        done
        what="the six aws:eks:*"
    fi
    if has_issue "karpenter-tag-inactive"; then
        statuses+=("TagKey=${KARPENTER_NODEPOOL_TAG},Status=Active")
        what="${what:+${what} and }${KARPENTER_NODEPOOL_TAG}"
    fi

    print_info "Activating ${what} cost allocation tag(s)..."
    local output rc=0
    output=$(aws ce update-cost-allocation-tags-status \
        --cost-allocation-tags-status "${statuses[@]}" --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        print_error "Failed to activate the tags: ${output}"
        return 1
    fi

    # A tag AWS has never generated cannot be activated, and the API reports that per
    # tag rather than failing. Surfacing it prevents a false "all done".
    local errors failed
    errors=$(echo "${output}" | jq -r '(.Errors // [])[] | "  \(.TagKey): \(.Message)"')
    failed=$(echo "${output}" | jq -r '(.Errors // []) | length')
    if [ "${failed:-0}" -ge "${#statuses[@]}" ]; then
        # Nothing was activated, so there is nothing to call done or to backfill.
        print_error "None of the tags could be activated:"
        echo "${errors}"
        echo "  A tag AWS has never seen on any resource cannot be activated yet. Re-run"
        echo "  this script once EKS workloads have been running for a day."
        return 1
    elif [ -n "${errors}" ]; then
        print_warning "Some tags could not be activated:"
        echo "${errors}"
        echo "  A tag AWS has never seen on any resource cannot be activated yet. Re-run"
        echo "  this script once EKS workloads have been running for a day."
    else
        print_info "Tags activated."
    fi
    return 0
}

# ─── Cost allocation tag backfill ─────────────────────────────────────────────

# `date` itself is the portability boundary: GNU accepts "-d <relative>", BSD/macOS
# accepts "-v-Nm" and rejects -d outright. Probing -v-1d is cheap and avoids a uname
# check that would drift from what actually matters (which flags this date binary takes).
#
# AWS counts the current month as one of the twelve: its own example backfills from
# January when requesting in December. So the start is BACKFILL_MONTHS_BACK - 1 months
# before the current month; subtracting a full twelve is rejected as too far back.
# Both branches step from the 1st, so month-end rollover (e.g. Oct 31 - 11 months =
# "Nov 31") can never shift the result into the wrong month.
backfill_from_date() {
    local offset=$((BACKFILL_MONTHS_BACK - 1))
    if date -v-1d >/dev/null 2>&1; then
        date -v1d -v-"${offset}"m +%Y-%m-01T00:00:00Z
    else
        date -d "$(date +%Y-%m-01) -${offset} months" +%Y-%m-01T00:00:00Z
    fi
}

# A new request while one is PROCESSING is rejected by AWS anyway, but checking first
# turns that into a clean skip instead of a confusing failed call after the confirm
# prompt already promised to make one.
backfill_in_progress() {
    local output rc=0
    output=$(aws ce list-cost-allocation-tag-backfill-history --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        print_warning "Could not check backfill history: ${output}"
        print_warning "Proceeding without that check - a request while one is already running is denied by AWS."
        return 1
    fi

    local processing
    processing=$(echo "${output}" | jq -r '[(.BackfillRequests // [])[] | select(.BackfillStatus == "PROCESSING")] | length')
    [ "${processing}" -gt 0 ]
}

offer_backfill() {
    echo
    print_info "=== Cost allocation tag backfill ==="
    echo
    echo "  AWS can backfill the CURRENT activation status of your cost allocation tags up"
    echo "  to ${BACKFILL_MONTHS_BACK} months back. This re-applies the status of ALL active tags across that"
    echo "  history, not only the ones this run just activated - if another tag was recently"
    echo "  deactivated, backfilling also removes it from the historical data."
    echo
    echo "  One request per 24 hours, and none while another is already in progress. It only"
    echo "  recovers cost where the tag was actually on the resource at the time. Cost"
    echo "  Explorer, the CUR and Data Exports refresh within about 24 hours of the backfill"
    echo "  succeeding."

    if backfill_in_progress; then
        print_info "A backfill is already PROCESSING - skipping the offer."
        return 0
    fi

    local backfill_from
    backfill_from=$(backfill_from_date)
    echo
    echo "  Backfill from: ${backfill_from}"

    if [ "${ASSUME_YES}" != true ]; then
        echo
        if ! confirm "Request a ${BACKFILL_MONTHS_BACK}-month tag backfill now? (y/N): "; then
            print_info "Skipping the backfill. Re-run with --enable to request it later."
            return 0
        fi
    fi

    print_info "Requesting a cost allocation tag backfill from ${backfill_from}..."
    local output rc=0
    output=$(aws ce start-cost-allocation-tag-backfill --backfill-from "${backfill_from}" --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        # Activation already succeeded; a denied or rate-limited backfill call does not
        # undo that, so it stays a warning rather than failing the whole --enable run.
        print_warning "Backfill request failed - activation already succeeded, so this is not fatal:"
        print_warning "  ${output}"
        return 0
    fi

    print_info "Backfill requested. Cost Explorer, the CUR and Data Exports refresh within about 24 hours."
    return 0
}

enable_main() {
    # Fatal, not a warning. Without DescribeReportDefinitions the audit could not see
    # whether a report exists, so BUCKET_NAME is still the default and needs-create was
    # never recorded: --enable would create an empty bucket and a policy for a report it
    # will not make, then print "the first delivery can take up to 24 hours" having done
    # nothing that leads to one. Irrelevant under --tags-only, which never reads the
    # report definition in the first place.
    if [ "${TAGS_ONLY}" != true ] && has_issue "cannot-read"; then
        echo
        print_error "cur:DescribeReportDefinitions is denied, so the existing CUR setup could not be read."
        echo
        echo "  --enable will not guess. Acting blind here risks creating a duplicate report"
        echo "  alongside one you already have, or a bucket and policy for a report that is"
        echo "  never created."
        echo
        echo "  Grant cur:DescribeReportDefinitions to this caller and re-run:"
        echo "    aws cur describe-report-definitions --region ${CUR_API_REGION}"
        return 1
    fi

    # Without the list call the audit cannot tell inactive from active, records no
    # tags-inactive, and activate_tags would skip the update. Under --tags-only that is
    # the whole run, so it would end in "Done" having activated nothing.
    if has_issue "tags-unknown"; then
        echo
        if [ "${TAGS_ONLY}" = true ]; then
            print_error "ce:ListCostAllocationTags is denied, so the tags' status could not be read. Nothing was activated."
            echo
            echo "  Grant ce:ListCostAllocationTags (alongside ce:UpdateCostAllocationTagsStatus)"
            echo "  to this caller and re-run."
            return 1
        fi
        print_warning "ce:ListCostAllocationTags is denied, so this run will NOT activate any cost"
        print_warning "allocation tags. Grant it and re-run with --tags-only --enable."
    fi

    [ "${TAGS_ONLY}" != true ] && print_why_scad
    echo
    print_info "=== What --enable will do ==="
    echo
    if [ "${TAGS_ONLY}" != true ]; then
        has_issue "no-bucket" && echo "  - create s3://${BUCKET_NAME} (public access blocked, SSE-S3)"
        echo "  - add a bucket policy statement letting ${BILLING_REPORTS_SERVICE} write the report"
        [ -n "${FRUGAL_ROLE_ARN}" ] && echo "  - add a bucket policy statement letting ${FRUGAL_ROLE_ARN} read it"
        has_issue "needs-create" && echo "  - create the CUR '${REPORT_NAME}' with SCAD + RESOURCES, HOURLY"
        has_issue "needs-repair" && echo "  - modify the CUR '${REPORT_NAME}' to add what it is missing"
    fi
    has_issue "tags-inactive" && echo "  - activate the six aws:eks:* cost allocation tags"
    has_issue "karpenter-tag-inactive" && echo "  - activate the ${KARPENTER_NODEPOOL_TAG} cost allocation tag"
    echo "  - offer a ${BACKFILL_MONTHS_BACK}-month cost allocation tag backfill once activation succeeds"
    echo

    if [ "${TAGS_ONLY}" != true ]; then
        echo "  Existing bucket policy statements are preserved: this script only replaces its"
        echo "  own two Sids (${SID_BILLING_WRITE}, ${SID_FRUGAL_READ})."
        echo
        echo "  It CANNOT enable the split cost allocation preference itself - that is"
        echo "  console-only. See the instructions printed in the summary."
    fi

    if [ "${ASSUME_YES}" != true ]; then
        echo
        if ! confirm "Proceed? (y/N): "; then
            print_info "No changes made."
            display_summary
            exit 0
        fi
    fi

    local rc=0
    if [ "${TAGS_ONLY}" != true ]; then
        create_bucket_if_missing || rc=1
        apply_bucket_policy || rc=1
        put_report_definition || rc=1
    fi
    activate_tags || rc=1

    if [ "${rc}" -eq 0 ]; then
        echo
        if [ "${TAGS_ONLY}" != true ]; then
            print_info "Done. The first delivery carrying these settings can take up to 24 hours."
            print_info "Re-run with --audit-only tomorrow to confirm splitLineItem/* columns arrived."
        else
            print_info "Done. Cost Explorer reflects activated tags within about 24 hours."
        fi
        offer_backfill
    fi
    return "${rc}"
}

# ─── --undo ───────────────────────────────────────────────────────────────────

print_undo_caveats() {
    echo
    print_warning "--undo does not reverse everything."
    echo
    if [ "${REPORT_ADOPTED}" = true ]; then
        echo "  Removed:      the two bucket policy statements this script owns."
        echo
        echo "                NOT the report definition '${REPORT_NAME}' — that one already"
        echo "                existed and was adopted, so it is yours, not ours."
    else
        echo "  Removed:      the CUR report definition '${REPORT_NAME}', and the two bucket"
        echo "                policy statements this script owns."
    fi
    echo
    echo "  NOT removed, deliberately:"
    echo "    - The S3 bucket and its contents. Those are your billing records, and"
    echo "      deleting them is not something a setup script should decide."
    echo "    - The split cost allocation preference. It may predate Frugal and may feed"
    echo "      your own tooling; it is console-only in any case."
    echo "    - The aws:eks:* cost allocation tag activations. Same reason - they are"
    echo "      account-wide and other reports may depend on them."
    echo
    echo "  To finish by hand, once you are sure:"
    echo "    aws s3 rb s3://${BUCKET_NAME} --force"
    echo "    # and turn the preference off in the Billing console"
}

# Deliberately narrower than the caveats above: a normal --undo leaves the aws:eks:*
# tags active because other reports may depend on them. --tags-only --undo is the one
# path that touched only the tags in the first place, so undoing it means reversing
# exactly that - deactivating them - rather than leaving them the way the general undo
# does. The script records nothing about which tags it activated, so it cannot tell a
# Frugal activation from one that predates it; undo_tags_only_main says so before the
# prompt. Only keys the audit saw as Active are sent.
deactivate_tags() {
    local statuses=() key
    for key in "${EKS_TAGS_ACTIVE[@]:-}"; do
        [ -n "${key}" ] && statuses+=("TagKey=${key},Status=Inactive")
    done

    if [ "${#statuses[@]}" -eq 0 ]; then
        print_info "No aws:eks:* cost allocation tag is active - nothing to deactivate."
        return 0
    fi

    print_info "Deactivating ${#statuses[@]} active aws:eks:* cost allocation tag(s)..."
    local output rc=0
    output=$(aws ce update-cost-allocation-tags-status \
        --cost-allocation-tags-status "${statuses[@]}" --output json 2>&1) || rc=$?

    if [ "${rc}" -ne 0 ]; then
        print_error "Failed to deactivate the tags: ${output}"
        return 1
    fi

    # Same per-tag Errors array activate_tags reads: an exit-0 response can still be a
    # partial undo, and that must not be reported as complete.
    local errors
    errors=$(echo "${output}" | jq -r '(.Errors // [])[] | "  \(.TagKey): \(.Message)"')
    if [ -n "${errors}" ]; then
        print_error "Some tags could not be deactivated:"
        echo "${errors}"
        return 1
    fi

    print_info "Tags deactivated."
    echo "  A backfill already applied is not reversed by this - it re-ran the tags'"
    echo "  status at the time it ran. ${KARPENTER_NODEPOOL_TAG} is left untouched: it is"
    echo "  your own tag and may be used outside Frugal's cost attribution."
    return 0
}

undo_tags_only_main() {
    if has_issue "tags-unknown"; then
        echo
        print_error "ce:ListCostAllocationTags is denied, so the tags' status could not be read. Nothing was deactivated."
        echo "  Grant it to this caller and re-run."
        return 1
    fi

    if [ "${#EKS_TAGS_ACTIVE[@]}" -eq 0 ]; then
        print_info "No aws:eks:* cost allocation tag is active - nothing to deactivate."
        return 0
    fi

    echo
    print_warning "--tags-only --undo deactivates the active aws:eks:* cost allocation tags only."
    echo "  Nothing else --tags-only can touch (there is no bucket or report in this scope)"
    echo "  needs undoing."
    echo
    echo "  This script does not record which tags it activated, so this deactivates every"
    echo "  active aws:eks:* tag - including any that were active before Frugal. The change"
    echo "  is account-wide, and a later tag backfill would apply it to up to"
    echo "  ${BACKFILL_MONTHS_BACK} months of history."

    if [ "${ASSUME_YES}" != true ]; then
        echo
        if ! confirm "Deactivate ${#EKS_TAGS_ACTIVE[@]} active aws:eks:* cost allocation tag(s)? (y/N): "; then
            print_info "No changes made."
            exit 0
        fi
    fi

    deactivate_tags
}

undo_main() {
    if [ "${TAGS_ONLY}" = true ]; then
        undo_tags_only_main
        return $?
    fi

    # enable_main treats cannot-read as fatal; undo has to as well. The denied-describe
    # path leaves state identical to "no report exists", so without this the run claims
    # to have removed a report definition and then says there was none to delete.
    if has_issue "cannot-read"; then
        print_error "Cannot determine the report state: cur:DescribeReportDefinitions was denied."
        echo "  --undo will not guess. Grant the permission and re-run, or remove the report"
        echo "  by hand once you have confirmed what exists:"
        echo "    aws cur describe-report-definitions --region ${CUR_API_REGION}"
        exit 1
    fi

    print_undo_caveats

    if [ "${ASSUME_YES}" != true ]; then
        echo
        if ! confirm "Remove the report definition and the bucket policy statements? (y/N): "; then
            print_info "No changes made."
            exit 0
        fi
    fi

    local rc=0

    if [ "${REPORT_ADOPTED}" = true ]; then
        # Adopted, never created here. Deleting it would destroy a customer's own CUR --
        # and whatever Athena, QuickSight or finance process reads it.
        print_warning "Leaving the report definition '${REPORT_NAME}' in place."
        echo "  This script did not create it; it already existed and satisfied the"
        echo "  requirements, so it was adopted rather than replaced. It may well be"
        echo "  feeding your own tooling. To remove it anyway, deliberately:"
        echo "    aws cur delete-report-definition --region ${CUR_API_REGION} \\"
        echo "      --report-name ${REPORT_NAME}"
    elif [ -n "${FOUND_REPORT_JSON}" ]; then
        print_info "Deleting the report definition '${REPORT_NAME}'..."
        if ! aws cur delete-report-definition --region "${CUR_API_REGION}" \
            --report-name "${REPORT_NAME}" >/dev/null 2>&1; then
            print_error "Could not delete the report definition."
            rc=1
        fi
    else
        print_info "No report definition to delete."
    fi

    local policy
    if policy=$(get_bucket_policy_json); then
        local stripped remaining
        stripped=$(echo "${policy}" | jq \
            --arg a "${SID_BILLING_WRITE}" --arg b "${SID_FRUGAL_READ}" \
            '.Statement = ((.Statement // []) | (if type == "object" then [.] else . end) | map(select(.Sid != $a and .Sid != $b)))')
        remaining=$(echo "${stripped}" | jq -r '.Statement | length')

        if [ "${remaining}" -eq 0 ]; then
            # An empty Statement array is not a valid bucket policy; the way to express
            # "no policy" is to delete it.
            print_info "No statements left - deleting the bucket policy."
            aws s3api delete-bucket-policy --bucket "${BUCKET_NAME}" >/dev/null 2>&1 || rc=1
        else
            print_info "Removing this script's statements, keeping the other ${remaining}."
            aws s3api put-bucket-policy --bucket "${BUCKET_NAME}" --policy "${stripped}" >/dev/null 2>&1 || rc=1
        fi
    else
        print_warning "Could not read the bucket policy; left it untouched."
    fi

    return "${rc}"
}

# ─── Main ─────────────────────────────────────────────────────────────────────

run_audit() {
    if [ "${TAGS_ONLY}" != true ]; then
        find_report_definition
        audit_bucket_access
        audit_manifest
    fi
    audit_cost_allocation_tags
    audit_karpenter_nodepool_tag
    render_audit_table
}

main() {
    print_info "Auditing EKS cost-attribution prerequisites in account ${ACCOUNT_ID}..."
    run_audit

    if [ "${AUDIT_ONLY}" = true ]; then
        display_summary
        exit 0
    fi

    if [ "${ASSUME_YES}" != true ] && [ ! -t 0 ]; then
        print_error "No terminal is attached, so the confirmation cannot be shown."
        print_error "Re-run with --yes to apply without prompting, or --audit-only to just audit."
        exit 1
    fi

    local rc=0
    if [ "${UNDO_MODE}" = true ]; then
        undo_main || rc=$?
    else
        enable_main || rc=$?
    fi

    display_summary
    exit "${rc}"
}

parse_arguments "$@"
preflight
require_payer_account
main
