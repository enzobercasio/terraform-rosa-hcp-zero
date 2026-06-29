#!/usr/bin/env bash
#
# prereqs.sh
# -----------------------------------------------------------------------------
# Read-only pre-flight verifier for the "ROSA HCP Zero-Egress" install checklist.
# Every check maps 1:1 to a row ID (A.1 ... F.6) in the source spreadsheet.
#
# DESIGN PRINCIPLE: This script is STRICTLY NON-DESTRUCTIVE. It only ever runs
# describe / list / get / version commands. It NEVER creates, attaches, deletes
# or mutates anything. Safe to run repeatedly, and safe to run in front of a
# customer as a governance gate.
#
# Each item resolves to one of:
#   PASS    - verified automatically, requirement met
#   FAIL    - verified automatically, requirement NOT met (blocks install)
#   WARN    - met but with a caveat worth a human glance
#   MANUAL  - cannot be fully verified by API; needs human confirmation
#   SKIP    - not applicable given current config (e.g. Terraform path not chosen,
#             or a required variable like VPC_ID was not supplied)
#
# Exit code: 0 if no FAILs, 1 if any FAIL. (MANUAL / WARN / SKIP do not fail.)
#
# ./prereq.sh --config prereq.env --report prereqs.csv
# ./prereq.sh --section A  # just the Bastion & Tooling checks
#
# Reference: https://github.com/manujoy7/ROSAHcpZeroEgressPrerequisites
# -----------------------------------------------------------------------------

set -o pipefail

# =============================================================================
# CONFIGURATION  (override via environment, or a --config <file> sourced below)
# =============================================================================
# Core context
REGION="${REGION:-ap-southeast-1}"

# Minimum tool versions (from the checklist; bump as Red Hat raises the floor)
MIN_ROSA_VERSION="${MIN_ROSA_VERSION:-1.2.45}"
MIN_AWS_VERSION="${MIN_AWS_VERSION:-2.0.0}"
MIN_TERRAFORM_VERSION="${MIN_TERRAFORM_VERSION:-1.4.6}"
MIN_OC_VERSION="${MIN_OC_VERSION:-4.17.0}"

# Install path: "cli" or "terraform". Drives whether Terraform checks apply (A.4).
INSTALL_PATH="${INSTALL_PATH:-cli}"

# Service quota: Running On-Demand Standard instances (vCPUs). L-1216C47A.
EC2_VCPU_QUOTA_CODE="${EC2_VCPU_QUOTA_CODE:-L-1216C47A}"
MIN_EC2_VCPU_QUOTA="${MIN_EC2_VCPU_QUOTA:-100}"

# Landing-zone identifiers. Leave blank to SKIP the dependent checks.
VPC_ID="${VPC_ID:-}"                       # e.g. vpc-0abc123...
EXPECTED_PRIVATE_SUBNETS="${EXPECTED_PRIVATE_SUBNETS:-3}"  # 1 (single-AZ) or 3 (multi-AZ)

# IAM / ROSA prefixes. Defaults match ROSA's standard naming.
ACCOUNT_ROLES_PREFIX="${ACCOUNT_ROLES_PREFIX:-ManagedOpenShift}"
OPERATOR_ROLES_PREFIX="${OPERATOR_ROLES_PREFIX:-}"  # blank -> SKIP E.4 (project specific)
OIDC_ID="${OIDC_ID:-}"                              # blank -> derived from rosa if possible

# Cluster config params (mirror the spreadsheet "Parameters" sheet).
CLUSTER_NAME="${CLUSTER_NAME:-}"
MACHINE_CIDR="${MACHINE_CIDR:-}"
DOMAIN_PREFIX="${DOMAIN_PREFIX:-}"

# Outbound endpoints the bastion/jump host must reach (A.7).
OUTBOUND_ENDPOINTS=("sso.redhat.com" "api.openshift.com" "iam.amazonaws.com")

# VPC interface endpoints required for zero-egress (D.1-D.6). S3 is a gateway.
INTERFACE_ENDPOINT_SUFFIXES=("ecr.api" "ecr.dkr" "sts" "kms" "ec2")
GATEWAY_ENDPOINT_SUFFIX="s3"

# =============================================================================
# Plumbing
# =============================================================================
REPORT_FILE=""
SECTION_FILTER=""
PASS_N=0; FAIL_N=0; WARN_N=0; MANUAL_N=0; SKIP_N=0
declare -a REPORT_ROWS=()

if [[ -t 1 ]]; then
  C_RESET=$'\e[0m'; C_PASS=$'\e[32m'; C_FAIL=$'\e[31m'
  C_WARN=$'\e[33m'; C_MANUAL=$'\e[36m'; C_SKIP=$'\e[90m'; C_HEAD=$'\e[1m'
else
  C_RESET=""; C_PASS=""; C_FAIL=""; C_WARN=""; C_MANUAL=""; C_SKIP=""; C_HEAD=""
fi

usage() {
  cat <<EOF
Usage: $0 [options]

Read-only ROSA HCP zero-egress prerequisite checker. Maps to checklist IDs A.1-F.6.

Options:
  --config <file>     Source a shell file of KEY=VALUE overrides before running.
  --section <A-F>     Run only one section (e.g. --section D for VPC endpoints).
  --report <file>     Write a CSV report (ID,Requirement,Status,Detail).
  --install-path <p>  "cli" (default) or "terraform".
  --region <r>        AWS region (default: ${REGION}).
  --vpc-id <id>       VPC to inspect for sections C and D.
  -h | --help         Show this help.

Key environment overrides: REGION, VPC_ID, ACCOUNT_ROLES_PREFIX,
OPERATOR_ROLES_PREFIX, OIDC_ID, CLUSTER_NAME, MACHINE_CIDR, EXPECTED_PRIVATE_SUBNETS.

This script never mutates AWS or ROSA state. Exit 1 if any FAIL.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)       [[ -f "$2" ]] && source "$2"; shift 2;;
    --section)      SECTION_FILTER="${2^^}"; shift 2;;
    --report)       REPORT_FILE="$2"; shift 2;;
    --install-path) INSTALL_PATH="$2"; shift 2;;
    --region)       REGION="$2"; shift 2;;
    --vpc-id)       VPC_ID="$2"; shift 2;;
    -h|--help)      usage; exit 0;;
    *) echo "Unknown option: $1" >&2; usage; exit 2;;
  esac
done

# --- result recorder ---------------------------------------------------------
record() {  # record <ID> <STATUS> <Requirement> <Detail>
  local id="$1" status="$2" req="$3" detail="$4" color label
  case "$status" in
    PASS)   color="$C_PASS";   label="PASS  "; ((PASS_N++));;
    FAIL)   color="$C_FAIL";   label="FAIL  "; ((FAIL_N++));;
    WARN)   color="$C_WARN";   label="WARN  "; ((WARN_N++));;
    MANUAL) color="$C_MANUAL"; label="MANUAL"; ((MANUAL_N++));;
    SKIP)   color="$C_SKIP";   label="SKIP  "; ((SKIP_N++));;
  esac
  printf "  %-5s ${color}[%s]${C_RESET} %-44s %s\n" "$id" "$label" "$req" "${detail:+— $detail}"
  REPORT_ROWS+=("$id|$status|$req|$detail")
}

section() {  # section <Letter> <Title>
  [[ -n "$SECTION_FILTER" && "$SECTION_FILTER" != "$1" ]] && return 1
  printf "\n${C_HEAD}%s. %s${C_RESET}\n" "$1" "$2"
  return 0
}

have() { command -v "$1" >/dev/null 2>&1; }

# semver >= compare. version_ge A B -> true if A >= B
version_ge() {
  [[ "$1" == "$2" ]] && return 0
  local lower
  lower=$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)
  [[ "$lower" == "$2" ]]
}

# extract first semver-looking token from stdin
first_semver() { grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1; }

# wrapper: run aws in target region, swallow stderr, return empty on failure
awsq() { aws "$@" --region "$REGION" --output text 2>/dev/null; }

AWS_READY=0   # set after A.3 so later AWS checks can short-circuit cleanly
ROSA_READY=0  # set after B.6

# =============================================================================
# A. Bastion & Tooling
# =============================================================================
check_section_A() {
  section A "Bastion & Tooling" || return

  # A.1 Bastion EC2 in VPC — probe instance metadata (best-effort, non-fatal)
  local token doc vpc
  token=$(curl -s --max-time 2 -X PUT "http://169.254.169.254/latest/api/token" \
            -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null)
  if [[ -n "$token" ]]; then
    doc=$(curl -s --max-time 2 -H "X-aws-ec2-metadata-token: $token" \
            "http://169.254.169.254/latest/dynamic/instance-identity/document" 2>/dev/null)
    if [[ -n "$doc" ]]; then
      local imds_region; imds_region=$(echo "$doc" | grep -oE '"region"[[:space:]]*:[[:space:]]*"[^"]*"' | cut -d'"' -f4)
      record A.1 PASS "Bastion EC2 in VPC" "running on EC2${imds_region:+ in $imds_region}"
    else
      record A.1 MANUAL "Bastion EC2 in VPC" "EC2 metadata partial — confirm host is in the ROSA VPC"
    fi
  else
    record A.1 MANUAL "Bastion EC2 in VPC" "not on EC2 (or IMDS blocked) — confirm bastion placement manually"
  fi

  # A.2 ROSA CLI
  if have rosa; then
    local v; v=$(rosa version 2>/dev/null | first_semver)
    if [[ -n "$v" ]] && version_ge "$v" "$MIN_ROSA_VERSION"; then
      record A.2 PASS "ROSA CLI v${MIN_ROSA_VERSION}+ installed" "found v$v"
    else
      record A.2 FAIL "ROSA CLI v${MIN_ROSA_VERSION}+ installed" "found v${v:-unknown}, need >= $MIN_ROSA_VERSION"
    fi
  else
    record A.2 FAIL "ROSA CLI v${MIN_ROSA_VERSION}+ installed" "rosa not on PATH"
  fi

  # A.3 AWS CLI installed & configured
  if have aws; then
    local v acct; v=$(aws --version 2>&1 | first_semver)
    acct=$(awsq sts get-caller-identity --query Account)
    if [[ -n "$acct" ]]; then
      AWS_READY=1
      record A.3 PASS "AWS CLI installed & configured" "v$v, account $acct"
    else
      record A.3 FAIL "AWS CLI installed & configured" "v$v installed but 'sts get-caller-identity' failed (no/invalid creds)"
    fi
  else
    record A.3 FAIL "AWS CLI installed & configured" "aws not on PATH"
  fi

  # A.4 Terraform — only if terraform path
  if [[ "$INSTALL_PATH" == "terraform" ]]; then
    if have terraform; then
      local v; v=$(terraform version 2>/dev/null | first_semver)
      if [[ -n "$v" ]] && version_ge "$v" "$MIN_TERRAFORM_VERSION"; then
        record A.4 PASS "Terraform v${MIN_TERRAFORM_VERSION}+ installed" "found v$v"
      else
        record A.4 FAIL "Terraform v${MIN_TERRAFORM_VERSION}+ installed" "found v${v:-unknown}, need >= $MIN_TERRAFORM_VERSION"
      fi
    else
      record A.4 FAIL "Terraform v${MIN_TERRAFORM_VERSION}+ installed" "terraform not on PATH"
    fi
  else
    record A.4 SKIP "Terraform v${MIN_TERRAFORM_VERSION}+ installed" "INSTALL_PATH=$INSTALL_PATH (Terraform not required)"
  fi

  # A.5 oc CLI
  if have oc; then
    local v; v=$(oc version --client 2>/dev/null | first_semver)
    if [[ -n "$v" ]] && version_ge "$v" "$MIN_OC_VERSION"; then
      record A.5 PASS "oc CLI installed" "found v$v"
    else
      record A.5 WARN "oc CLI installed" "found v${v:-unknown} (recommend >= $MIN_OC_VERSION; needed for post-install verification)"
    fi
  else
    record A.5 WARN "oc CLI installed" "oc not on PATH (only needed for post-install verification)"
  fi

  # A.6 git & jq
  local missing=()
  have git || missing+=("git"); have jq || missing+=("jq")
  if [[ ${#missing[@]} -eq 0 ]]; then
    record A.6 PASS "git & jq installed" "both present"
  else
    record A.6 FAIL "git & jq installed" "missing: ${missing[*]}"
  fi

  # A.7 Required outbound access
  local ep failed=() ok=()
  for ep in "${OUTBOUND_ENDPOINTS[@]}"; do
    if curl -sS --max-time 5 -o /dev/null "https://$ep" 2>/dev/null; then ok+=("$ep")
    else failed+=("$ep"); fi
  done
  if [[ ${#failed[@]} -eq 0 ]]; then
    record A.7 PASS "Required outbound access" "reachable: ${ok[*]}"
  else
    record A.7 FAIL "Required outbound access" "unreachable: ${failed[*]}"
  fi
}

# =============================================================================
# B. Red Hat & AWS Account Access
# =============================================================================
check_section_B() {
  section B "Red Hat & AWS Account Access" || return

  # B.1 AWS permissions sufficient — cannot enumerate the full IAM policy safely;
  # light probe of a few read calls used during install.
  if [[ $AWS_READY -eq 1 ]]; then
    local probes_ok=0 probes_total=3
    awsq iam list-roles --max-items 1 >/dev/null 2>&1 && ((probes_ok++))
    awsq ec2 describe-availability-zones --query 'AvailabilityZones[0].ZoneName' >/dev/null 2>&1 && ((probes_ok++))
    awsq service-quotas list-services --max-items 1 >/dev/null 2>&1 && ((probes_ok++))
    if [[ $probes_ok -eq $probes_total ]]; then
      record B.1 MANUAL "AWS permissions sufficient" "read probes passed ($probes_ok/$probes_total); confirm full IAM/EC2/STS/S3 set vs docs"
    else
      record B.1 WARN "AWS permissions sufficient" "only $probes_ok/$probes_total read probes passed — review IAM policy"
    fi
  else
    record B.1 SKIP "AWS permissions sufficient" "AWS CLI not ready (see A.3)"
  fi

  # B.2 AWS SCP — only meaningful inside an Organization
  if [[ $AWS_READY -eq 1 ]]; then
    local scp; scp=$(aws organizations list-policies --filter SERVICE_CONTROL_POLICY \
                       --query 'Policies[].Name' --output text 2>/dev/null)
    if [[ $? -eq 0 && -n "$scp" ]]; then
      record B.2 MANUAL "AWS SCP required permissions" "SCPs present — confirm none deny ROSA actions: $scp"
    else
      record B.2 SKIP "AWS SCP required permissions" "account not in an Organization (or no SCP access) — N/A"
    fi
  else
    record B.2 SKIP "AWS SCP required permissions" "AWS CLI not ready (see A.3)"
  fi

  # B.3 AWS service quotas (vCPU)
  if [[ $AWS_READY -eq 1 ]]; then
    local q; q=$(awsq service-quotas get-service-quota \
                  --service-code ec2 --quota-code "$EC2_VCPU_QUOTA_CODE" --query 'Quota.Value')
    if [[ -n "$q" ]]; then
      local qi=${q%.*}
      if [[ "$qi" -ge "$MIN_EC2_VCPU_QUOTA" ]]; then
        record B.3 PASS "AWS service quotas verified" "Standard vCPU quota = $qi (>= $MIN_EC2_VCPU_QUOTA)"
      else
        record B.3 FAIL "AWS service quotas verified" "Standard vCPU quota = $qi, need >= $MIN_EC2_VCPU_QUOTA (request increase; 1-5 days)"
      fi
    else
      record B.3 WARN "AWS service quotas verified" "could not read quota $EC2_VCPU_QUOTA_CODE in $REGION"
    fi
  else
    record B.3 SKIP "AWS service quotas verified" "AWS CLI not ready (see A.3)"
  fi

  # B.4 / B.5 / B.6 — Red Hat account, OCP access, OCM token via rosa login
  if have rosa; then
    local who; who=$(rosa whoami 2>/dev/null)
    if [[ -n "$who" ]]; then
      ROSA_READY=1
      local rh_user ocm_org
      rh_user=$(echo "$who" | awk -F': *' '/Red Hat Username|RHIT/{print $2; exit}')
      ocm_org=$(echo "$who" | awk -F': *' '/OCM Organization Name|Organization Name/{print $2; exit}')
      record B.4 PASS "Red Hat Account created" "logged in${rh_user:+ as $rh_user}"
      record B.5 PASS "OCP Access (OCM)" "${ocm_org:+org: $ocm_org}"
      record B.6 PASS "OCM Offline token / rosa login" "session valid"
    else
      record B.4 FAIL "Red Hat Account created" "rosa whoami failed — run 'rosa login --token=...'"
      record B.5 FAIL "OCP Access (OCM)" "not logged in"
      record B.6 FAIL "OCM Offline token / rosa login" "no valid ROSA session"
    fi
  else
    record B.4 SKIP "Red Hat Account created" "rosa not installed (see A.2)"
    record B.5 SKIP "OCP Access (OCM)" "rosa not installed (see A.2)"
    record B.6 FAIL "OCM Offline token / rosa login" "rosa not installed (see A.2)"
  fi

  # B.7 ELB service-linked role
  if [[ $AWS_READY -eq 1 ]]; then
    if awsq iam get-role --role-name AWSServiceRoleForElasticLoadBalancing --query 'Role.RoleName' >/dev/null 2>&1; then
      record B.7 PASS "ELB service-linked role exists" "AWSServiceRoleForElasticLoadBalancing present"
    else
      record B.7 FAIL "ELB service-linked role exists" "create with: aws iam create-service-linked-role --aws-service-name elasticloadbalancing.amazonaws.com"
    fi
  else
    record B.7 SKIP "ELB service-linked role exists" "AWS CLI not ready (see A.3)"
  fi

  # B.8 ROSA enabled in AWS Console — no clean read API
  record B.8 MANUAL "ROSA enabled in AWS Console" "confirm 'Get started' completed in AWS Console > ROSA"

  # B.9 ROSA HCP activation & AWS account linking — verify ocm-role + user-role linked
  if [[ $ROSA_READY -eq 1 ]]; then
    local ocm_linked user_linked
    ocm_linked=$(rosa list ocm-role 2>/dev/null | grep -iE 'Yes' | head -n1)
    user_linked=$(rosa list user-role 2>/dev/null | grep -iE 'Yes' | head -n1)
    if [[ -n "$ocm_linked" && -n "$user_linked" ]]; then
      record B.9 PASS "ROSA HCP activation & AWS linking" "ocm-role and user-role linked"
    elif [[ -n "$ocm_linked" || -n "$user_linked" ]]; then
      record B.9 WARN "ROSA HCP activation & AWS linking" "only one of ocm-role/user-role linked — check 'rosa list ocm-role' & 'rosa list user-role'"
    else
      record B.9 FAIL "ROSA HCP activation & AWS linking" "no linked ocm-role/user-role + verify HCP marketplace subscription is Active"
    fi
  else
    record B.9 SKIP "ROSA HCP activation & AWS linking" "ROSA session not ready (see B.6)"
  fi
}

# =============================================================================
# C. AWS Landing Zone — VPC, Subnets, DNS
# =============================================================================
check_section_C() {
  section C "AWS Landing Zone — VPC, Subnets, DNS" || return

  if [[ $AWS_READY -ne 1 ]]; then
    for id in C.1 C.2 C.3 C.4 C.5 C.6; do record "$id" SKIP "VPC/subnet/DNS check" "AWS CLI not ready (see A.3)"; done
    return
  fi
  if [[ -z "$VPC_ID" ]]; then
    for id in C.1 C.2 C.3 C.4 C.5 C.6; do record "$id" SKIP "VPC/subnet/DNS check" "set VPC_ID to enable"; done
    return
  fi

  # C.1 VPC exists (+ CIDR)
  local vpc_cidr; vpc_cidr=$(awsq ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock')
  if [[ -n "$vpc_cidr" && "$vpc_cidr" != "None" ]]; then
    record C.1 PASS "VPC created / exists" "$VPC_ID CIDR $vpc_cidr"
  else
    record C.1 FAIL "VPC created / exists" "$VPC_ID not found in $REGION"
    for id in C.2 C.3 C.4 C.5 C.6; do record "$id" SKIP "depends on VPC" "VPC not resolved"; done
    return
  fi

  # C.2 Private subnets present (no public IP on launch == proxy for private)
  local priv_count
  priv_count=$(awsq ec2 describe-subnets \
      --filters "Name=vpc-id,Values=$VPC_ID" "Name=map-public-ip-on-launch,Values=false" \
      --query 'length(Subnets)')
  priv_count=${priv_count:-0}
  if [[ "$priv_count" -ge "$EXPECTED_PRIVATE_SUBNETS" ]]; then
    record C.2 PASS "Private subnets present" "$priv_count private subnet(s) (expected >= $EXPECTED_PRIVATE_SUBNETS)"
  else
    record C.2 FAIL "Private subnets present" "$priv_count found, expected >= $EXPECTED_PRIVATE_SUBNETS"
  fi

  # C.3 Private subnet tag kubernetes.io/role/internal-elb=1
  local tagged
  tagged=$(awsq ec2 describe-subnets \
      --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:kubernetes.io/role/internal-elb,Values=1" \
      --query 'length(Subnets)')
  tagged=${tagged:-0}
  if [[ "$tagged" -ge 1 ]]; then
    record C.3 PASS "Private subnet tag internal-elb=1" "$tagged subnet(s) tagged"
  else
    record C.3 FAIL "Private subnet tag internal-elb=1" "no subnet has kubernetes.io/role/internal-elb=1"
  fi

  # C.4 DNS hostnames enabled
  local dnsh; dnsh=$(awsq ec2 describe-vpc-attribute --vpc-id "$VPC_ID" \
                      --attribute enableDnsHostnames --query 'EnableDnsHostnames.Value')
  [[ "$dnsh" == "True" ]] \
    && record C.4 PASS "DNS hostnames enabled" "enableDnsHostnames=true" \
    || record C.4 FAIL "DNS hostnames enabled" "enableDnsHostnames=${dnsh:-unknown}"

  # C.5 DNS resolution enabled
  local dnss; dnss=$(awsq ec2 describe-vpc-attribute --vpc-id "$VPC_ID" \
                      --attribute enableDnsSupport --query 'EnableDnsSupport.Value')
  [[ "$dnss" == "True" ]] \
    && record C.5 PASS "DNS resolution enabled" "enableDnsSupport=true" \
    || record C.5 FAIL "DNS resolution enabled" "enableDnsSupport=${dnss:-unknown}"

  # C.6 DHCP option set hands out AmazonProvidedDNS.
  # Zero-egress private DNS (the hosted zones behind the ECR/STS/KMS interface
  # endpoints, see D.7) only resolves if VPC queries reach the Amazon Route 53
  # Resolver. Custom DNS servers work only if they forward AWS service domains
  # to the VPC resolver — flagged as WARN for human confirmation.
  local dopt dns
  dopt=$(awsq ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].DhcpOptionsId')
  if [[ -z "$dopt" || "$dopt" == "None" ]]; then
    record C.6 WARN "DHCP options use AmazonProvidedDNS" "no DHCP option set associated with $VPC_ID"
  else
    dns=$(awsq ec2 describe-dhcp-options --dhcp-options-ids "$dopt" \
            --query "DhcpOptions[0].DhcpConfigurations[?Key=='domain-name-servers'].Values[].Value")
    if [[ -z "$dns" ]]; then
      record C.6 PASS "DHCP options use AmazonProvidedDNS" "$dopt (no override; defaults to AmazonProvidedDNS)"
    elif grep -qiw "AmazonProvidedDNS" <<<"$dns"; then
      record C.6 PASS "DHCP options use AmazonProvidedDNS" "$dopt -> AmazonProvidedDNS"
    else
      record C.6 WARN "DHCP options use AmazonProvidedDNS" "$dopt uses custom DNS ($(echo $dns | tr '\n' ' ')) — must forward AWS service domains to the VPC resolver or endpoint DNS will fail"
    fi
  fi
}

# =============================================================================
# D. VPC Endpoints
# =============================================================================
check_section_D() {
  section D "VPC Endpoints (zero-egress)" || return

  if [[ $AWS_READY -ne 1 ]]; then
    for id in D.1 D.2 D.3 D.4 D.5 D.6 D.7; do record "$id" SKIP "VPC endpoint check" "AWS CLI not ready (see A.3)"; done
    return
  fi
  if [[ -z "$VPC_ID" ]]; then
    for id in D.1 D.2 D.3 D.4 D.5 D.6 D.7; do record "$id" SKIP "VPC endpoint check" "set VPC_ID to enable"; done
    return
  fi

  # Pull all endpoints once: "ServiceName  PrivateDnsEnabled  State"
  local eps; eps=$(aws ec2 describe-vpc-endpoints --region "$REGION" \
      --filters "Name=vpc-id,Values=$VPC_ID" \
      --query 'VpcEndpoints[].[ServiceName,PrivateDnsEnabled,State]' --output text 2>/dev/null)

  # Map interface suffix -> checklist ID
  declare -A IF_ID=( [ecr.api]=D.1 [ecr.dkr]=D.2 [sts]=D.4 [kms]=D.5 [ec2]=D.6 )
  local suffix svc line state
  for suffix in "${INTERFACE_ENDPOINT_SUFFIXES[@]}"; do
    svc="com.amazonaws.${REGION}.${suffix}"
    line=$(grep -F "$svc" <<<"$eps" | head -n1)
    state=$(awk '{print $3}' <<<"$line")
    if [[ -n "$line" && "$state" == "available" ]]; then
      record "${IF_ID[$suffix]}" PASS "Interface endpoint: $suffix" "$svc available"
    elif [[ -n "$line" ]]; then
      record "${IF_ID[$suffix]}" WARN "Interface endpoint: $suffix" "$svc present but state=$state"
    else
      record "${IF_ID[$suffix]}" FAIL "Interface endpoint: $suffix" "$svc missing"
    fi
  done

  # D.3 S3 gateway endpoint
  svc="com.amazonaws.${REGION}.${GATEWAY_ENDPOINT_SUFFIX}"
  line=$(grep -F "$svc" <<<"$eps" | head -n1)
  if [[ -n "$line" ]]; then
    record D.3 PASS "S3 gateway endpoint" "$svc present"
  else
    record D.3 FAIL "S3 gateway endpoint" "$svc missing"
  fi

  # D.7 Private DNS enabled on all interface endpoints
  local total_if enabled_if
  total_if=$(awk -v r="com.amazonaws.${REGION}" '$1 ~ r && $1 !~ /\.s3$/' <<<"$eps" | wc -l | tr -d ' ')
  enabled_if=$(awk -v r="com.amazonaws.${REGION}" '$1 ~ r && $1 !~ /\.s3$/ && $2=="True"' <<<"$eps" | wc -l | tr -d ' ')
  if [[ "$total_if" -gt 0 && "$enabled_if" -eq "$total_if" ]]; then
    record D.7 PASS "Private DNS on interface endpoints" "$enabled_if/$total_if have PrivateDnsEnabled=true"
  elif [[ "$total_if" -gt 0 ]]; then
    record D.7 FAIL "Private DNS on interface endpoints" "only $enabled_if/$total_if have PrivateDnsEnabled=true"
  else
    record D.7 SKIP "Private DNS on interface endpoints" "no interface endpoints found"
  fi
}

# =============================================================================
# E. IAM — Account Roles, OIDC, Operator Roles
# =============================================================================
check_section_E() {
  section E "IAM — Account Roles, OIDC, Operator Roles" || return

  # E.1 Account-wide STS roles (HCP)
  if [[ $ROSA_READY -eq 1 ]]; then
    local roles
    roles=$(rosa list account-roles 2>/dev/null | grep -iE "$ACCOUNT_ROLES_PREFIX.*(Installer|Support|Worker)" | wc -l | tr -d ' ')
    if [[ "${roles:-0}" -ge 3 ]]; then
      record E.1 PASS "Account-wide STS roles created" "prefix '$ACCOUNT_ROLES_PREFIX' ($roles matching roles)"
    else
      record E.1 FAIL "Account-wide STS roles created" "expected Installer/Support/Worker for prefix '$ACCOUNT_ROLES_PREFIX'; found $roles"
    fi
  else
    record E.1 SKIP "Account-wide STS roles created" "ROSA session not ready (see B.6)"
  fi

  # E.2 Worker role has ECR ReadOnly
  if [[ $AWS_READY -eq 1 ]]; then
    local worker_role pol
    worker_role="${ACCOUNT_ROLES_PREFIX}-HCP-ROSA-Worker-Role"
    pol=$(awsq iam list-attached-role-policies --role-name "$worker_role" \
            --query 'AttachedPolicies[].PolicyName')
    if grep -q "AmazonEC2ContainerRegistryReadOnly" <<<"$pol"; then
      record E.2 PASS "Worker role has ECR ReadOnly" "$worker_role"
    elif [[ -n "$pol" ]]; then
      record E.2 FAIL "Worker role has ECR ReadOnly" "$worker_role missing AmazonEC2ContainerRegistryReadOnly"
    else
      record E.2 FAIL "Worker role has ECR ReadOnly" "$worker_role not found (check prefix / E.1 first)"
    fi
  else
    record E.2 SKIP "Worker role has ECR ReadOnly" "AWS CLI not ready (see A.3)"
  fi

  # E.3 OIDC config created (capture ID if not supplied)
  if [[ $ROSA_READY -eq 1 ]]; then
    if [[ -z "$OIDC_ID" ]] && have jq; then
      OIDC_ID=$(rosa list oidc-config -o json 2>/dev/null | jq -r '.[0].id // empty' 2>/dev/null)
    fi
    if [[ -n "$OIDC_ID" ]]; then
      record E.3 PASS "OIDC config created, ID recorded" "OIDC_ID=$OIDC_ID"
    else
      record E.3 FAIL "OIDC config created, ID recorded" "no OIDC config found ('rosa create oidc-config --mode=auto')"
    fi
  else
    record E.3 SKIP "OIDC config created, ID recorded" "ROSA session not ready (see B.6)"
  fi

  # E.4 Operator roles created (needs prefix)
  if [[ $ROSA_READY -ne 1 ]]; then
    record E.4 SKIP "Operator roles created" "ROSA session not ready (see B.6)"
  elif [[ -z "$OPERATOR_ROLES_PREFIX" ]]; then
    record E.4 SKIP "Operator roles created" "set OPERATOR_ROLES_PREFIX to enable"
  else
    local opcount
    opcount=$(rosa list operator-roles --prefix "$OPERATOR_ROLES_PREFIX" 2>/dev/null | grep -ciE 'arn:aws:iam')
    if [[ "${opcount:-0}" -ge 1 ]]; then
      record E.4 PASS "Operator roles created" "prefix '$OPERATOR_ROLES_PREFIX' ($opcount roles)"
    else
      record E.4 FAIL "Operator roles created" "none found for prefix '$OPERATOR_ROLES_PREFIX'"
    fi
  fi
}

# =============================================================================
# F. Cluster Configuration (Terraform OR CLI)
# =============================================================================
check_section_F() {
  section F "Cluster Configuration (Terraform OR CLI)" || return

  # F.1 Install path chosen
  if [[ "$INSTALL_PATH" == "cli" || "$INSTALL_PATH" == "terraform" ]]; then
    record F.1 PASS "Install path chosen" "INSTALL_PATH=$INSTALL_PATH"
  else
    record F.1 FAIL "Install path chosen" "INSTALL_PATH must be 'cli' or 'terraform' (got '$INSTALL_PATH')"
  fi

  # F.2 Cluster name <= 26 chars (+ domain prefix <= 15)
  if [[ -n "$CLUSTER_NAME" ]]; then
    local nlen=${#CLUSTER_NAME} dmsg=""
    if [[ -n "$DOMAIN_PREFIX" && ${#DOMAIN_PREFIX} -gt 15 ]]; then
      dmsg=" but domain prefix '${DOMAIN_PREFIX}' is ${#DOMAIN_PREFIX} chars (> 15)"
    fi
    if [[ $nlen -le 26 && -z "$dmsg" ]]; then
      record F.2 PASS "Cluster name <= 26 chars" "'$CLUSTER_NAME' = $nlen chars"
    elif [[ $nlen -le 26 ]]; then
      record F.2 FAIL "Cluster name <= 26 chars" "name OK ($nlen)$dmsg"
    else
      record F.2 FAIL "Cluster name <= 26 chars" "'$CLUSTER_NAME' = $nlen chars (> 26)$dmsg"
    fi
  else
    record F.2 MANUAL "Cluster name <= 26 chars" "set CLUSTER_NAME to validate (domain prefix <= 15)"
  fi

  # F.3 zero_egress property — config-time flag, not yet inspectable
  record F.3 MANUAL "zero_egress property set" "ensure --properties zero_egress:true at create time"

  # F.4 private = true / --private
  record F.4 MANUAL "private = true / --private" "ensure --private (Private API + Ingress) at create time"

  # F.5 subnet-ids = private subnets — confirm provided IDs are the private set
  if [[ $AWS_READY -eq 1 && -n "$VPC_ID" && -n "${AWS_SUBNET_IDS:-}" ]]; then
    local bad=() sid pub
    IFS=', ' read -r -a _subs <<<"$AWS_SUBNET_IDS"
    for sid in "${_subs[@]}"; do
      [[ -z "$sid" ]] && continue
      pub=$(awsq ec2 describe-subnets --subnet-ids "$sid" --query 'Subnets[0].MapPublicIpOnLaunch')
      [[ "$pub" == "True" ]] && bad+=("$sid")
    done
    if [[ ${#bad[@]} -eq 0 ]]; then
      record F.5 PASS "subnet-ids = private subnets" "${#_subs[@]} subnet(s), all private"
    else
      record F.5 FAIL "subnet-ids = private subnets" "public subnet(s) supplied: ${bad[*]}"
    fi
  else
    record F.5 MANUAL "subnet-ids = private subnets" "set AWS_SUBNET_IDS (comma-separated) + VPC_ID to validate"
  fi

  # F.6 machine-cidr must = VPC CIDR
  if [[ -n "$MACHINE_CIDR" && $AWS_READY -eq 1 && -n "$VPC_ID" ]]; then
    local vpc_cidr; vpc_cidr=$(awsq ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock')
    if [[ "$MACHINE_CIDR" == "$vpc_cidr" ]]; then
      record F.6 PASS "machine-cidr = VPC CIDR" "$MACHINE_CIDR"
    else
      record F.6 FAIL "machine-cidr = VPC CIDR" "machine_cidr=$MACHINE_CIDR but VPC CIDR=$vpc_cidr"
    fi
  elif [[ -n "$MACHINE_CIDR" ]]; then
    record F.6 MANUAL "machine-cidr = VPC CIDR" "machine_cidr=$MACHINE_CIDR — set VPC_ID to cross-check"
  else
    record F.6 MANUAL "machine-cidr = VPC CIDR" "set MACHINE_CIDR (+ VPC_ID) to validate"
  fi
}

# =============================================================================
# Run
# =============================================================================
printf "${C_HEAD}ROSA HCP Zero-Egress — Pre-Installation Checklist${C_RESET}\n"
printf "Region: %s   Install path: %s   %s\n" "$REGION" "$INSTALL_PATH" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
printf "Mode: read-only (no resources are created or modified)\n"

check_section_A
check_section_B
check_section_C
check_section_D
check_section_E
check_section_F

# --- summary -----------------------------------------------------------------
printf "\n${C_HEAD}Summary${C_RESET}\n"
printf "  ${C_PASS}PASS:%d${C_RESET}  ${C_FAIL}FAIL:%d${C_RESET}  ${C_WARN}WARN:%d${C_RESET}  ${C_MANUAL}MANUAL:%d${C_RESET}  ${C_SKIP}SKIP:%d${C_RESET}\n" \
  "$PASS_N" "$FAIL_N" "$WARN_N" "$MANUAL_N" "$SKIP_N"

if [[ -n "$REPORT_FILE" ]]; then
  { echo "ID,Status,Requirement,Detail"
    for row in "${REPORT_ROWS[@]}"; do
      IFS='|' read -r id st rq dt <<<"$row"
      printf '%s,%s,"%s","%s"\n' "$id" "$st" "${rq//\"/\"\"}" "${dt//\"/\"\"}"
    done
  } > "$REPORT_FILE"
  printf "Report written: %s\n" "$REPORT_FILE"
fi

if [[ $FAIL_N -gt 0 ]]; then
  printf "\n${C_FAIL}%d blocking item(s) need attention before install.${C_RESET}\n" "$FAIL_N"
  exit 1
fi
printf "\n${C_PASS}No blocking FAILs. Resolve any MANUAL/WARN items, then proceed.${C_RESET}\n"
exit 0