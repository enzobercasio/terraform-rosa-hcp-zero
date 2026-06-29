#!/usr/bin/env bash
#
# access.sh
# -----------------------------------------------------------------------------
# Windows variant of the ROSA HCP zero-egress access script.
#
# Stands up a PRIVATE Windows Server 2022 jump host (no public IP, no inbound
# ports) reachable only through SSM, with the aws, oc and rosa CLIs installed.
# You RDP into it over an SSM port-forward and run the CLIs from inside the VPC
# — the box reaches the cluster's private API directly, so no tunnel is needed.
#
# Subcommands:
#   up        Create SG + instance profile + SSM endpoints, launch the host,
#             and bootstrap the CLIs via user-data.
#   connect   Open an SSM port-forward for RDP (3389 -> localhost:LOCAL_RDP_PORT).
#   password  Decrypt the Windows Administrator password (needs the key pair).
#   status    Show instance state, SSM registration, and CLI install marker.
#   down      Terminate the host (and optionally purge SG/role/endpoints).
#
# ZERO-EGRESS NOTE: a private host has no internet path. By default the CLIs are
# pulled from S3 (INSTALL_SOURCE=s3) via the S3 gateway endpoint. Stage these
# keys under s3://$INSTALL_BUCKET/$INSTALL_PREFIX/ before running 'up':
#     AWSCLIV2.msi
#     openshift-client-windows.zip
#     rosa-windows.zip
# Use INSTALL_SOURCE=internet only in a subnet that actually has egress.
# -----------------------------------------------------------------------------

set -euo pipefail

# =============================================================================
# CONFIG (override via environment or --config <file>)
# =============================================================================
REGION="${REGION:-ap-southeast-1}"
CLUSTER_NAME="${CLUSTER_NAME:-}"          # if set, VPC/SUBNET auto-discovered from rosa
VPC_ID="${VPC_ID:-}"                      # fallback / override when no cluster yet
SUBNET_ID="${SUBNET_ID:-}"               # must be a PRIVATE subnet
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.large}"
WINDOWS_AMI="${WINDOWS_AMI:-}"           # blank -> latest WS2022 Full Base via SSM
KEY_NAME="${KEY_NAME:-rosa-win-jumphost}" # created if missing; needed for password
KEY_FILE="${KEY_FILE:-./${KEY_NAME}.pem}"

# CLI install source: "s3" (zero-egress, default) or "internet"
INSTALL_SOURCE="${INSTALL_SOURCE:-s3}"
INSTALL_BUCKET="${INSTALL_BUCKET:-}"      # required when INSTALL_SOURCE=s3
INSTALL_PREFIX="${INSTALL_PREFIX:-rosa-cli}"
# Canonical URLs used when INSTALL_SOURCE=internet
AWS_MSI_URL="${AWS_MSI_URL:-https://awscli.amazonaws.com/AWSCLIV2.msi}"
OC_ZIP_URL="${OC_ZIP_URL:-https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-windows.zip}"
ROSA_ZIP_URL="${ROSA_ZIP_URL:-https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-windows.zip}"

# Resource names
TAG_NAME="${TAG_NAME:-rosa-win-jumphost}"
SG_NAME="${SG_NAME:-rosa-win-jumphost-sg}"
ROLE_NAME="${ROLE_NAME:-rosa-win-jumphost-role}"
PROFILE_NAME="${PROFILE_NAME:-rosa-win-jumphost-profile}"
LOCAL_RDP_PORT="${LOCAL_RDP_PORT:-13389}"

# SSM interface endpoints required for SSM in a zero-egress VPC
SSM_ENDPOINTS=("ssm" "ssmmessages" "ec2messages")

# =============================================================================
# Plumbing
# =============================================================================
if [[ -t 1 ]]; then
  C_RESET=$'\e[0m'; C_OK=$'\e[32m'; C_ERR=$'\e[31m'; C_WARN=$'\e[33m'; C_HEAD=$'\e[1m'
else C_RESET=""; C_OK=""; C_ERR=""; C_WARN=""; C_HEAD=""; fi
log()  { printf "%s\n" "$*"; }
ok()   { printf "${C_OK}✓ %s${C_RESET}\n" "$*"; }
warn() { printf "${C_WARN}! %s${C_RESET}\n" "$*"; }
die()  { printf "${C_ERR}✗ %s${C_RESET}\n" "$*" >&2; exit 1; }
aws_() { aws --region "$REGION" "$@"; }   # NOTE: a function, never use with exec

usage() {
  cat <<EOF
Usage: $0 {up|connect|password|status|down} [--config <file>]

  up        Launch the private Windows jump host with aws/oc/rosa installed.
  connect   SSM port-forward RDP to localhost:${LOCAL_RDP_PORT}.
  password  Decrypt the Administrator password (needs ${KEY_FILE}).
  status    Show instance + SSM + CLI-install status.
  down      Terminate the host. Add --purge to also remove SG/role/key.

Key env vars: REGION, CLUSTER_NAME (or VPC_ID+SUBNET_ID), INSTALL_SOURCE
(s3|internet), INSTALL_BUCKET, INSTALL_PREFIX, INSTANCE_TYPE, KEY_NAME.
EOF
}

# ---- discovery --------------------------------------------------------------
discover_network() {
  if [[ -n "$CLUSTER_NAME" ]]; then
    local j; j=$(rosa describe cluster -c "$CLUSTER_NAME" -o json 2>/dev/null) || true
    if [[ -n "$j" ]] && have jq; then
      [[ -z "$VPC_ID" ]]    && VPC_ID=$(jq -r '.aws.subnet_ids as $s | .network.vpc_id // empty' <<<"$j" 2>/dev/null)
      [[ -z "$SUBNET_ID" ]] && SUBNET_ID=$(jq -r '(.aws.subnet_ids // [])[0] // empty' <<<"$j" 2>/dev/null)
    fi
  fi
  # If VPC still unknown but we have a subnet, derive VPC from it.
  if [[ -z "$VPC_ID" && -n "$SUBNET_ID" ]]; then
    VPC_ID=$(aws_ ec2 describe-subnets --subnet-ids "$SUBNET_ID" \
              --query 'Subnets[0].VpcId' --output text 2>/dev/null)
  fi
  [[ -n "$VPC_ID" && "$VPC_ID" != "None" ]] || die "VPC not resolved — set VPC_ID or CLUSTER_NAME."
  [[ -n "$SUBNET_ID" && "$SUBNET_ID" != "None" ]] || die "Private SUBNET_ID not resolved — set SUBNET_ID or CLUSTER_NAME."
}

have() { command -v "$1" >/dev/null 2>&1; }

resolve_ami() {
  [[ -n "$WINDOWS_AMI" ]] && return
  WINDOWS_AMI=$(aws_ ssm get-parameters \
    --names /aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base \
    --query 'Parameters[0].Value' --output text 2>/dev/null)
  [[ -n "$WINDOWS_AMI" && "$WINDOWS_AMI" != "None" ]] || die "Could not resolve a Windows Server 2022 AMI."
}

instance_id() {
  aws_ ec2 describe-instances \
    --filters "Name=tag:Name,Values=$TAG_NAME" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null | awk '{print $1}'
}

# ---- ensure supporting resources -------------------------------------------
ensure_key() {
  if ! aws_ ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
    aws_ ec2 create-key-pair --key-name "$KEY_NAME" \
      --query 'KeyMaterial' --output text > "$KEY_FILE"
    chmod 400 "$KEY_FILE"
    ok "Created key pair $KEY_NAME ($KEY_FILE)"
  else
    [[ -f "$KEY_FILE" ]] || warn "Key pair $KEY_NAME exists in AWS but $KEY_FILE is missing — 'password' will fail without it."
  fi
}

ensure_role() {
  if ! aws_ iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
    aws_ iam create-role --role-name "$ROLE_NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    ok "Created IAM role $ROLE_NAME"
  fi
  aws_ iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null 2>&1 || true

  if [[ "$INSTALL_SOURCE" == "s3" && -n "$INSTALL_BUCKET" ]]; then
    aws_ iam put-role-policy --role-name "$ROLE_NAME" --policy-name rosa-cli-s3-read \
      --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
        {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\"],\"Resource\":\"arn:aws:s3:::${INSTALL_BUCKET}/${INSTALL_PREFIX}/*\"},
        {\"Effect\":\"Allow\",\"Action\":[\"s3:ListBucket\"],\"Resource\":\"arn:aws:s3:::${INSTALL_BUCKET}\",
         \"Condition\":{\"StringLike\":{\"s3:prefix\":[\"${INSTALL_PREFIX}/*\"]}}}]}" >/dev/null 2>&1 || true
  fi

  if ! aws_ iam get-instance-profile --instance-profile-name "$PROFILE_NAME" >/dev/null 2>&1; then
    aws_ iam create-instance-profile --instance-profile-name "$PROFILE_NAME" >/dev/null
    aws_ iam add-role-to-instance-profile --instance-profile-name "$PROFILE_NAME" --role-name "$ROLE_NAME" >/dev/null
    ok "Created instance profile $PROFILE_NAME"
    sleep 10   # allow IAM propagation
  fi
}

ensure_sg() {
  SG_ID=$(aws_ ec2 describe-security-groups \
    --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC_ID" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)
  if [[ -z "$SG_ID" || "$SG_ID" == "None" ]]; then
    SG_ID=$(aws_ ec2 create-security-group --group-name "$SG_NAME" \
      --description "ROSA Windows jump host (SSM only, no inbound)" \
      --vpc-id "$VPC_ID" --query 'GroupId' --output text)
    ok "Created security group $SG_ID (no inbound rules — SSM only)"
  fi
  # Intentionally NO ingress rules. Egress stays default (contained by lack of IGW).
}

ensure_ssm_endpoints() {
  local rt_subnet_az svc existing
  for svc in "${SSM_ENDPOINTS[@]}"; do
    existing=$(aws_ ec2 describe-vpc-endpoints \
      --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.${REGION}.${svc}" \
      --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null)
    if [[ -n "$existing" && "$existing" != "None" ]]; then
      log "  SSM endpoint present: $svc"
    else
      aws_ ec2 create-vpc-endpoint --vpc-id "$VPC_ID" --vpc-endpoint-type Interface \
        --service-name "com.amazonaws.${REGION}.${svc}" \
        --subnet-ids "$SUBNET_ID" --security-group-ids "$SG_ID" \
        --private-dns-enabled >/dev/null
      ok "Created SSM endpoint: $svc"
    fi
  done
}

# ---- user-data (PowerShell) -------------------------------------------------
build_userdata() {
  local f="$1"
  {
    echo "<powershell>"
    echo "\$Mode   = '$INSTALL_SOURCE'"
    echo "\$Bucket = '$INSTALL_BUCKET'"
    echo "\$Prefix = '$INSTALL_PREFIX'"
    echo "\$AwsUrl  = '$AWS_MSI_URL'"
    echo "\$OcUrl   = '$OC_ZIP_URL'"
    echo "\$RosaUrl = '$ROSA_ZIP_URL'"
    cat <<'PS'
$ErrorActionPreference = 'Stop'
$Tools = 'C:\rosa-tools'; $dl = Join-Path $Tools 'dl'
New-Item -ItemType Directory -Force -Path $Tools,$dl | Out-Null

function Fetch($key, $url, $out) {
  if ($Mode -eq 's3') { Read-S3Object -BucketName $Bucket -Key "$Prefix/$key" -File $out | Out-Null }
  else { Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing }
}

# AWS CLI v2 (MSI)
$awsMsi = Join-Path $dl 'AWSCLIV2.msi'
Fetch 'AWSCLIV2.msi' $AwsUrl $awsMsi
Start-Process msiexec.exe -ArgumentList "/i `"$awsMsi`" /qn" -Wait

# oc + kubectl
$ocZip = Join-Path $dl 'oc.zip'
Fetch 'openshift-client-windows.zip' $OcUrl $ocZip
Expand-Archive -Path $ocZip -DestinationPath (Join-Path $Tools 'oc') -Force

# rosa
$rosaZip = Join-Path $dl 'rosa.zip'
Fetch 'rosa-windows.zip' $RosaUrl $rosaZip
Expand-Archive -Path $rosaZip -DestinationPath (Join-Path $Tools 'rosa') -Force

# PATH (machine-wide)
$add = @((Join-Path $Tools 'oc'), (Join-Path $Tools 'rosa'), 'C:\Program Files\Amazon\AWSCLIV2')
$cur = [Environment]::GetEnvironmentVariable('Path','Machine')
foreach ($p in $add) { if ($cur -notlike "*$p*") { $cur = "$cur;$p" } }
[Environment]::SetEnvironmentVariable('Path', $cur, 'Machine')

# install marker (read back by 'status')
$marker = Join-Path $Tools 'install-complete.txt'
"installed: $(Get-Date -Format o)" | Out-File $marker -Encoding ascii
try { & (Join-Path $Tools 'oc\oc.exe') version --client      2>&1 | Out-File -Append $marker -Encoding ascii } catch {}
try { & (Join-Path $Tools 'rosa\rosa.exe') version           2>&1 | Out-File -Append $marker -Encoding ascii } catch {}
try { & 'C:\Program Files\Amazon\AWSCLIV2\aws.exe' --version 2>&1 | Out-File -Append $marker -Encoding ascii } catch {}
PS
    echo "</powershell>"
    echo "<persist>true</persist>"
  } > "$f"
}

# =============================================================================
# Subcommands
# =============================================================================
cmd_up() {
  have aws || die "aws CLI required locally."
  [[ "$INSTALL_SOURCE" == "s3" && -z "$INSTALL_BUCKET" ]] && \
    die "INSTALL_SOURCE=s3 needs INSTALL_BUCKET (stage AWSCLIV2.msi, openshift-client-windows.zip, rosa-windows.zip under \$INSTALL_PREFIX)."
  [[ -n "$(instance_id)" ]] && die "A jump host tagged '$TAG_NAME' already exists. Run 'down' first or check 'status'."

  discover_network
  resolve_ami
  log "${C_HEAD}Provisioning Windows jump host${C_RESET}"
  log "  VPC=$VPC_ID  Subnet=$SUBNET_ID  AMI=$WINDOWS_AMI  Source=$INSTALL_SOURCE"
  ensure_key
  ensure_role
  ensure_sg
  ensure_ssm_endpoints

  local ud; ud="$(mktemp)"; build_userdata "$ud"
  local iid
  iid=$(aws_ ec2 run-instances \
    --image-id "$WINDOWS_AMI" --instance-type "$INSTANCE_TYPE" \
    --subnet-id "$SUBNET_ID" --security-group-ids "$SG_ID" \
    --iam-instance-profile "Name=$PROFILE_NAME" \
    --key-name "$KEY_NAME" \
    --no-associate-public-ip-address \
    --metadata-options "HttpTokens=required,HttpEndpoint=enabled" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$TAG_NAME}]" \
    --user-data "file://$ud" \
    --query 'Instances[0].InstanceId' --output text)
  rm -f "$ud"
  ok "Launched $iid"
  log "Bootstrap (CLI install) runs via user-data; allow ~5-8 min. Track with: $0 status"
}

cmd_connect() {
  local iid; iid=$(instance_id); [[ -n "$iid" ]] || die "No jump host found. Run 'up' first."
  have session-manager-plugin || warn "AWS Session Manager plugin not found locally — RDP forward needs it."
  log "Starting SSM RDP port-forward: $iid 3389 -> localhost:${LOCAL_RDP_PORT}"
  log "Then RDP to localhost:${LOCAL_RDP_PORT} as 'Administrator' (get the password with: $0 password)."
  aws_ ssm start-session --target "$iid" \
    --document-name AWS-StartPortForwardingSession \
    --parameters "{\"portNumber\":[\"3389\"],\"localPortNumber\":[\"${LOCAL_RDP_PORT}\"]}"
}

cmd_password() {
  local iid; iid=$(instance_id); [[ -n "$iid" ]] || die "No jump host found."
  [[ -f "$KEY_FILE" ]] || die "Key file $KEY_FILE not found — cannot decrypt the Administrator password."
  local pw
  pw=$(aws_ ec2 get-password-data --instance-id "$iid" --priv-launch-key "$KEY_FILE" \
        --query 'PasswordData' --output text 2>/dev/null)
  [[ -n "$pw" ]] && { log "Administrator password:"; log "$pw"; } \
    || warn "Password not available yet (Windows takes ~4 min after launch to publish it)."
}

cmd_status() {
  local iid; iid=$(instance_id)
  [[ -n "$iid" ]] || { warn "No jump host found."; return; }
  log "${C_HEAD}Instance${C_RESET}"
  aws_ ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[].Instances[].{Id:InstanceId,State:State.Name,Type:InstanceType,PrivateIp:PrivateIpAddress}' \
    --output table
  log "${C_HEAD}SSM registration${C_RESET}"
  local ping
  ping=$(aws_ ssm describe-instance-information \
    --filters "Key=InstanceIds,Values=$iid" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)
  [[ "$ping" == "Online" ]] && ok "SSM: Online" || warn "SSM: ${ping:-not yet registered}"
  if [[ "$ping" == "Online" ]]; then
    log "${C_HEAD}CLI install marker${C_RESET}"
    local cid
    cid=$(aws_ ssm send-command --instance-ids "$iid" \
      --document-name AWS-RunPowerShellScript \
      --parameters 'commands=["Get-Content C:\\rosa-tools\\install-complete.txt -ErrorAction SilentlyContinue"]' \
      --query 'Command.CommandId' --output text 2>/dev/null) || true
    if [[ -n "$cid" ]]; then
      sleep 5
      aws_ ssm get-command-invocation --command-id "$cid" --instance-id "$iid" \
        --query 'StandardOutputContent' --output text 2>/dev/null \
        | sed 's/^/  /' || warn "Install marker not readable yet (bootstrap may still be running)."
    fi
  fi
}

cmd_down() {
  local purge=0; [[ "${1:-}" == "--purge" ]] && purge=1
  local iid; iid=$(instance_id)
  if [[ -n "$iid" ]]; then
    aws_ ec2 terminate-instances --instance-ids "$iid" >/dev/null
    ok "Terminating $iid"
    aws_ ec2 wait instance-terminated --instance-ids "$iid" 2>/dev/null || true
  else
    warn "No instance to terminate."
  fi
  if [[ $purge -eq 1 ]]; then
    SG_ID=$(aws_ ec2 describe-security-groups \
      --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=${VPC_ID:-}" \
      --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)
    [[ -n "$SG_ID" && "$SG_ID" != "None" ]] && aws_ ec2 delete-security-group --group-id "$SG_ID" 2>/dev/null && ok "Deleted SG $SG_ID" || true
    aws_ iam remove-role-from-instance-profile --instance-profile-name "$PROFILE_NAME" --role-name "$ROLE_NAME" 2>/dev/null || true
    aws_ iam delete-instance-profile --instance-profile-name "$PROFILE_NAME" 2>/dev/null || true
    aws_ iam delete-role-policy --role-name "$ROLE_NAME" --policy-name rosa-cli-s3-read 2>/dev/null || true
    aws_ iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore 2>/dev/null || true
    aws_ iam delete-role --role-name "$ROLE_NAME" 2>/dev/null || true
    aws_ ec2 delete-key-pair --key-name "$KEY_NAME" 2>/dev/null || true
    warn "SSM VPC endpoints left in place (shared infra). Remove manually if dedicated."
    ok "Purged jump-host IAM/SG/key."
  fi
}

# =============================================================================
# Dispatch
# =============================================================================
SUB="${1:-}"; shift || true
# allow --config anywhere
args=(); while [[ $# -gt 0 ]]; do
  case "$1" in --config) [[ -f "$2" ]] && source "$2"; shift 2;; *) args+=("$1"); shift;; esac
done
set -- "${args[@]:-}"

case "$SUB" in
  up)       cmd_up;;
  connect)  cmd_connect;;
  password) cmd_password;;
  status)   cmd_status;;
  down)     cmd_down "${1:-}";;
  -h|--help|"") usage;;
  *) echo "Unknown subcommand: $SUB" >&2; usage; exit 2;;
esac