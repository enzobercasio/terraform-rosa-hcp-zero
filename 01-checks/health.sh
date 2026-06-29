#!/usr/bin/env bash
#
# health.sh
# -----------------------------------------------------------------------------
# Post-install health check for a ROSA HCP zero-egress cluster.
# Sibling to prereqs.sh — same status model & flags.
#
# Run AFTER the cluster reaches 'ready' state, from the jump host (logged in to
# both `rosa` and `oc`). Verifies the cluster came up healthy AND that the
# zero-egress posture actually holds (section E) — the part a generic
# health check misses.
#
# DESIGN PRINCIPLE: read-only by default. Only describe/list/get. Nothing is
# created or modified unless you pass --smoke-test, which creates and then
# deletes one temporary 1Gi PVC to prove dynamic storage provisioning works.
#
# Each item resolves to: PASS / FAIL / WARN / MANUAL / SKIP.
# Exit code: 0 if no FAILs, 1 if any FAIL.
#
# Sections:
#   A. Access & Identity        B. Cluster State & Version
#   C. Nodes & Machine Pools    D. Cluster Operators
#   E. Zero-Egress Integrity    F. Workloads, Ingress & Auth
#   G. Storage
#
# ./health.sh --cluster my-cluster --report health.csv
# ./health.sh --cluster my-cluster --section E   # just zero-egress
# ./health.sh --cluster my-cluster --smoke-test  # + ephemeral PVC bind
# ./health.sh --config health.env --report health.csv
#
# Reference: https://github.com/manujoy7/ROSAHcpZeroEgressPrerequisites (§7)
# -----------------------------------------------------------------------------

set -o pipefail

# =============================================================================
# CONFIGURATION (override via environment or --config <file>)
# =============================================================================
REGION="${REGION:-ap-southeast-1}"
CLUSTER_NAME="${CLUSTER_NAME:-}"          # required for rosa-based checks
EXPECTED_WORKERS="${EXPECTED_WORKERS:-3}" # worker node count (HCP: all nodes are workers)
EXPECTED_INSTANCE_TYPE="${EXPECTED_INSTANCE_TYPE:-m5.2xlarge}"
ECR_MIRROR_MATCH="${ECR_MIRROR_MATCH:-dkr.ecr.${REGION}.amazonaws.com}"  # zero-egress image mirror host fragment
SMOKE_TEST=0                              # set by --smoke-test (creates+deletes 1 PVC)
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-60}"      # seconds to wait for PVC Bound

# Core namespaces scanned for image-pull / crashloop failures.
CORE_NS_PREFIX="${CORE_NS_PREFIX:-openshift-}"

# =============================================================================
# Plumbing (shared shape with the prereq script)
# =============================================================================
REPORT_FILE=""; SECTION_FILTER=""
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

Read-only post-install health check for a ROSA HCP zero-egress cluster.

Options:
  --config <file>     Source a shell file of KEY=VALUE overrides.
  --cluster <name>    ROSA cluster name (or set CLUSTER_NAME).
  --section <A-G>     Run only one section (e.g. --section E for zero-egress).
  --report <file>     Write a CSV report (ID,Status,Requirement,Detail).
  --expected-workers <n>   Expected worker node count (default: ${EXPECTED_WORKERS}).
  --smoke-test        Also create+delete one temporary 1Gi PVC to prove
                      dynamic provisioning. This is the ONLY mutating action;
                      it is opt-in and self-cleans.
  -h | --help         Show this help.

Read-only unless --smoke-test is passed. Exit 1 if any FAIL.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)            [[ -f "$2" ]] && source "$2"; shift 2;;
    --cluster)           CLUSTER_NAME="$2"; shift 2;;
    --section)           SECTION_FILTER="${2^^}"; shift 2;;
    --report)            REPORT_FILE="$2"; shift 2;;
    --expected-workers)  EXPECTED_WORKERS="$2"; shift 2;;
    --smoke-test)        SMOKE_TEST=1; shift;;
    -h|--help)           usage; exit 0;;
    *) echo "Unknown option: $1" >&2; usage; exit 2;;
  esac
done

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

section() {
  [[ -n "$SECTION_FILTER" && "$SECTION_FILTER" != "$1" ]] && return 1
  printf "\n${C_HEAD}%s. %s${C_RESET}\n" "$1" "$2"
  return 0
}

have() { command -v "$1" >/dev/null 2>&1; }

# Readiness flags + cached payloads (fetched once).
OC_READY=0; ROSA_READY=0; JQ_READY=0
ROSA_JSON=""; CV_JSON=""; NODES_JSON=""; CO_JSON=""

have jq && JQ_READY=1

# jq helper: run program against $1 (json string), empty on any failure
jqr() { [[ $JQ_READY -eq 1 ]] && jq -r "$2" <<<"$1" 2>/dev/null; }

# =============================================================================
# A. Access & Identity
# =============================================================================
check_section_A() {
  section A "Access & Identity" || return

  # A.1 oc logged in
  if have oc; then
    local who; who=$(oc whoami 2>/dev/null)
    if [[ -n "$who" ]]; then
      OC_READY=1
      local srv; srv=$(oc whoami --show-server 2>/dev/null)
      record A.1 PASS "oc logged in to cluster" "user: $who${srv:+ @ $srv}"
    else
      record A.1 FAIL "oc logged in to cluster" "not logged in — run 'oc login <api-url> ...'"
    fi
  else
    record A.1 FAIL "oc logged in to cluster" "oc not on PATH"
  fi

  # A.2 rosa logged in
  if have rosa; then
    if rosa whoami >/dev/null 2>&1; then
      ROSA_READY=1
      record A.2 PASS "rosa logged in" "session valid"
    else
      record A.2 FAIL "rosa logged in" "run 'rosa login --token=...'"
    fi
  else
    record A.2 WARN "rosa logged in" "rosa not on PATH (oc-based checks still run)"
  fi

  # A.3 jq present (most parsing depends on it)
  [[ $JQ_READY -eq 1 ]] \
    && record A.3 PASS "jq available" "JSON parsing enabled" \
    || record A.3 WARN "jq available" "jq missing — JSON-dependent checks will SKIP"

  # A.4 Cluster resolvable in OCM (caches ROSA_JSON)
  if [[ $ROSA_READY -eq 1 ]]; then
    if [[ -z "$CLUSTER_NAME" ]]; then
      record A.4 SKIP "Cluster resolvable in OCM" "set --cluster <name> to enable rosa checks"
    else
      ROSA_JSON=$(rosa describe cluster -c "$CLUSTER_NAME" -o json 2>/dev/null)
      if [[ -n "$ROSA_JSON" ]]; then
        record A.4 PASS "Cluster resolvable in OCM" "$CLUSTER_NAME found"
      else
        record A.4 FAIL "Cluster resolvable in OCM" "'$CLUSTER_NAME' not found by rosa describe"
      fi
    fi
  else
    record A.4 SKIP "Cluster resolvable in OCM" "rosa session not ready (see A.2)"
  fi

  # A.5 API server healthz
  if [[ $OC_READY -eq 1 ]]; then
    local hz; hz=$(oc get --raw='/healthz' 2>/dev/null)
    [[ "$hz" == "ok" ]] \
      && record A.5 PASS "API server /healthz" "ok" \
      || record A.5 FAIL "API server /healthz" "returned '${hz:-no response}'"
  else
    record A.5 SKIP "API server /healthz" "oc not ready (see A.1)"
  fi
}

# =============================================================================
# B. Cluster State & Version
# =============================================================================
check_section_B() {
  section B "Cluster State & Version" || return

  # B.1 ROSA cluster state == ready
  if [[ -n "$ROSA_JSON" ]]; then
    local state; state=$(jqr "$ROSA_JSON" '.state // empty')
    [[ "$state" == "ready" ]] \
      && record B.1 PASS "Cluster state = ready" "$state" \
      || record B.1 FAIL "Cluster state = ready" "state=${state:-unknown}"
  else
    record B.1 SKIP "Cluster state = ready" "rosa cluster JSON unavailable (see A.4)"
  fi

  # B.2 HCP / hosted control plane confirmed
  if [[ -n "$ROSA_JSON" ]]; then
    local hcp; hcp=$(jqr "$ROSA_JSON" '.hypershift.enabled // (.cluster_type=="hcp") // empty')
    [[ "$hcp" == "true" ]] \
      && record B.2 PASS "Hosted control plane (HCP)" "hypershift enabled" \
      || record B.2 WARN "Hosted control plane (HCP)" "could not confirm HCP from cluster JSON"
  else
    record B.2 SKIP "Hosted control plane (HCP)" "rosa cluster JSON unavailable (see A.4)"
  fi

  # B.3 ClusterVersion Available & not Failing (caches CV_JSON)
  if [[ $OC_READY -eq 1 && $JQ_READY -eq 1 ]]; then
    CV_JSON=$(oc get clusterversion version -o json 2>/dev/null)
    if [[ -n "$CV_JSON" ]]; then
      local avail failing ver
      avail=$(jqr "$CV_JSON" '[.status.conditions[]|select(.type=="Available")|.status][0] // "?"')
      failing=$(jqr "$CV_JSON" '[.status.conditions[]|select(.type=="Failing")|.status][0] // "False"')
      ver=$(jqr "$CV_JSON" '.status.desired.version // "?"')
      if [[ "$avail" == "True" && "$failing" != "True" ]]; then
        record B.3 PASS "ClusterVersion healthy" "v$ver (Available=True, Failing=$failing)"
      else
        record B.3 FAIL "ClusterVersion healthy" "v$ver Available=$avail Failing=$failing"
      fi
    else
      record B.3 WARN "ClusterVersion healthy" "could not read clusterversion"
    fi
  else
    record B.3 SKIP "ClusterVersion healthy" "oc/jq not ready"
  fi

  # B.4 Not mid-upgrade (Progressing) — informational
  if [[ -n "$CV_JSON" ]]; then
    local prog; prog=$(jqr "$CV_JSON" '[.status.conditions[]|select(.type=="Progressing")|.status][0] // "?"')
    [[ "$prog" == "False" ]] \
      && record B.4 PASS "No upgrade in progress" "Progressing=False" \
      || record B.4 WARN "No upgrade in progress" "Progressing=$prog (cluster may be upgrading)"
  else
    record B.4 SKIP "No upgrade in progress" "clusterversion unavailable"
  fi
}

# =============================================================================
# C. Nodes & Machine Pools
# =============================================================================
check_section_C() {
  section C "Nodes & Machine Pools" || return

  if [[ $OC_READY -ne 1 || $JQ_READY -ne 1 ]]; then
    for id in C.1 C.2 C.3 C.4; do record "$id" SKIP "Node/pool check" "oc/jq not ready"; done
    return
  fi
  NODES_JSON=$(oc get nodes -o json 2>/dev/null)
  if [[ -z "$NODES_JSON" ]]; then
    for id in C.1 C.2 C.3 C.4; do record "$id" SKIP "Node/pool check" "could not list nodes"; done
    return
  fi

  # C.1 All nodes Ready
  local notready
  notready=$(jqr "$NODES_JSON" '.items[] | select((([.status.conditions[]|select(.type=="Ready")|.status][0]) // "Unknown")!="True") | .metadata.name')
  if [[ -z "$notready" ]]; then
    record C.1 PASS "All nodes Ready" "no NotReady nodes"
  else
    record C.1 FAIL "All nodes Ready" "NotReady: $(echo "$notready" | tr '\n' ' ')"
  fi

  # C.2 Expected worker count
  local n; n=$(jqr "$NODES_JSON" '.items | length')
  n=${n:-0}
  if [[ "$n" -ge "$EXPECTED_WORKERS" ]]; then
    record C.2 PASS "Worker node count" "$n node(s) (expected >= $EXPECTED_WORKERS)"
  else
    record C.2 FAIL "Worker node count" "$n node(s), expected >= $EXPECTED_WORKERS"
  fi

  # C.3 Instance type matches expectation
  local types badtype
  types=$(jqr "$NODES_JSON" '.items[].metadata.labels["node.kubernetes.io/instance-type"]' | sort -u | tr '\n' ' ')
  badtype=$(jqr "$NODES_JSON" '.items[] | select(.metadata.labels["node.kubernetes.io/instance-type"]!="'"$EXPECTED_INSTANCE_TYPE"'") | .metadata.name')
  if [[ -z "$badtype" ]]; then
    record C.3 PASS "Instance type" "all $EXPECTED_INSTANCE_TYPE"
  else
    record C.3 WARN "Instance type" "expected $EXPECTED_INSTANCE_TYPE, saw: ${types:-none}"
  fi

  # C.4 No node pressure (Memory/Disk/PID)
  local pressured
  pressured=$(jqr "$NODES_JSON" '.items[] | select([.status.conditions[]|select(.type=="MemoryPressure" or .type=="DiskPressure" or .type=="PIDPressure")|.status] | any(.=="True")) | .metadata.name')
  [[ -z "$pressured" ]] \
    && record C.4 PASS "No node resource pressure" "Memory/Disk/PID all nominal" \
    || record C.4 WARN "No node resource pressure" "pressure on: $(echo "$pressured" | tr '\n' ' ')"
}

# =============================================================================
# D. Cluster Operators
# =============================================================================
check_section_D() {
  section D "Cluster Operators" || return

  if [[ $OC_READY -ne 1 || $JQ_READY -ne 1 ]]; then
    for id in D.1 D.2; do record "$id" SKIP "Cluster operator check" "oc/jq not ready"; done
    return
  fi
  CO_JSON=$(oc get clusteroperators -o json 2>/dev/null)
  if [[ -z "$CO_JSON" ]]; then
    for id in D.1 D.2; do record "$id" SKIP "Cluster operator check" "could not list clusteroperators"; done
    return
  fi

  # Emit: name<TAB>Available<TAB>Degraded<TAB>Progressing
  local table; table=$(jqr "$CO_JSON" '.items[] | [
      .metadata.name,
      (([.status.conditions[]|select(.type=="Available")|.status][0]) // "?"),
      (([.status.conditions[]|select(.type=="Degraded")|.status][0]) // "?"),
      (([.status.conditions[]|select(.type=="Progressing")|.status][0]) // "?")
    ] | @tsv')

  local total=0 unhealthy=() progressing=()
  while IFS=$'\t' read -r name a d p; do
    [[ -z "$name" ]] && continue
    ((total++))
    [[ "$a" != "True" || "$d" == "True" ]] && unhealthy+=("$name(A=$a,D=$d)")
    [[ "$p" == "True" ]] && progressing+=("$name")
  done <<<"$table"

  # D.1 All operators Available and not Degraded
  if [[ ${#unhealthy[@]} -eq 0 ]]; then
    record D.1 PASS "All operators Available, not Degraded" "$total operators healthy"
  else
    record D.1 FAIL "All operators Available, not Degraded" "unhealthy: ${unhealthy[*]}"
  fi

  # D.2 None Progressing (transient = warn, not fail)
  if [[ ${#progressing[@]} -eq 0 ]]; then
    record D.2 PASS "No operators Progressing" "settled"
  else
    record D.2 WARN "No operators Progressing" "progressing: ${progressing[*]}"
  fi
}

# =============================================================================
# E. Zero-Egress Integrity  (the differentiator)
# =============================================================================
check_section_E() {
  section E "Zero-Egress Integrity" || return

  # E.1 zero_egress property = true
  if [[ -n "$ROSA_JSON" ]]; then
    local ze; ze=$(jqr "$ROSA_JSON" '.properties.zero_egress // empty')
    [[ "$ze" == "true" ]] \
      && record E.1 PASS "zero_egress property = true" "confirmed on cluster" \
      || record E.1 FAIL "zero_egress property = true" "properties.zero_egress=${ze:-unset}"
  else
    record E.1 SKIP "zero_egress property = true" "rosa cluster JSON unavailable (see A.4)"
  fi

  # E.2 Private API listener (internal)
  if [[ -n "$ROSA_JSON" ]]; then
    local listen; listen=$(jqr "$ROSA_JSON" '.api.listening // empty')
    [[ "$listen" == "internal" ]] \
      && record E.2 PASS "API listener private" "listening=internal" \
      || record E.2 WARN "API listener private" "api.listening=${listen:-unknown} (expect internal)"
  else
    record E.2 SKIP "API listener private" "rosa cluster JSON unavailable (see A.4)"
  fi

  # E.3 Image mirror config points at ECR (IDMS / ICSP)
  if [[ $OC_READY -eq 1 && $JQ_READY -eq 1 ]]; then
    local idms icsp mirrors
    idms=$(oc get imagedigestmirrorset -o json 2>/dev/null | jq -r '[.items[].spec.imageDigestMirrors[]?.mirrors[]?] | .[]' 2>/dev/null)
    icsp=$(oc get imagecontentsourcepolicy -o json 2>/dev/null | jq -r '[.items[].spec.repositoryDigestMirrors[]?.mirrors[]?] | .[]' 2>/dev/null)
    mirrors=$(printf '%s\n%s\n' "$idms" "$icsp")
    if grep -q "$ECR_MIRROR_MATCH" <<<"$mirrors"; then
      record E.3 PASS "Image mirror -> ECR" "mirror config references $ECR_MIRROR_MATCH"
    elif grep -qiE 'ecr' <<<"$mirrors"; then
      record E.3 WARN "Image mirror -> ECR" "ECR mirror present but not matching $ECR_MIRROR_MATCH"
    else
      record E.3 FAIL "Image mirror -> ECR" "no IDMS/ICSP mirror to ECR found (image pulls may fail)"
    fi
  else
    record E.3 SKIP "Image mirror -> ECR" "oc/jq not ready"
  fi

  # E.4 No image-pull failures cluster-wide (proves the ECR mirror is serving)
  if [[ $OC_READY -eq 1 && $JQ_READY -eq 1 ]]; then
    local pullfail count
    pullfail=$(oc get pods -A -o json 2>/dev/null | jq -r '
      .items[] | select(any(.status.containerStatuses[]?; (.state.waiting?.reason // "") | test("ImagePullBackOff|ErrImagePull|ImageInspectError")))
      | "\(.metadata.namespace)/\(.metadata.name)"' 2>/dev/null)
    count=$(grep -c . <<<"$pullfail"); [[ -z "$pullfail" ]] && count=0
    if [[ "$count" -eq 0 ]]; then
      record E.4 PASS "No image-pull failures" "ECR mirror serving all pods"
    else
      record E.4 FAIL "No image-pull failures" "$count pod(s) failing image pulls (check mirror/VPC endpoints): $(echo "$pullfail" | head -3 | tr '\n' ' ')..."
    fi
  else
    record E.4 SKIP "No image-pull failures" "oc/jq not ready"
  fi
}

# =============================================================================
# F. Workloads, Ingress & Auth
# =============================================================================
check_section_F() {
  section F "Workloads, Ingress & Auth" || return

  if [[ $OC_READY -ne 1 || $JQ_READY -ne 1 ]]; then
    for id in F.1 F.2 F.3 F.4; do record "$id" SKIP "Workload/ingress check" "oc/jq not ready"; done
    return
  fi

  # F.1 Ingress controller pods running
  local ing_total ing_run
  ing_total=$(oc get pods -n openshift-ingress -o json 2>/dev/null | jq -r '.items | length' 2>/dev/null)
  ing_run=$(oc get pods -n openshift-ingress -o json 2>/dev/null | jq -r '[.items[]|select(.status.phase=="Running")] | length' 2>/dev/null)
  ing_total=${ing_total:-0}; ing_run=${ing_run:-0}
  if [[ "$ing_total" -gt 0 && "$ing_run" -eq "$ing_total" ]]; then
    record F.1 PASS "Ingress controllers running" "$ing_run/$ing_total router pods Running"
  elif [[ "$ing_total" -gt 0 ]]; then
    record F.1 FAIL "Ingress controllers running" "$ing_run/$ing_total router pods Running"
  else
    record F.1 WARN "Ingress controllers running" "no pods found in openshift-ingress"
  fi

  # F.2 Console route present
  local chost; chost=$(oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null)
  [[ -n "$chost" ]] \
    && record F.2 PASS "Console route present" "$chost" \
    || record F.2 WARN "Console route present" "console route not found"

  # F.3 Identity provider configured (beyond kubeadmin)
  local idp_count
  idp_count=$(oc get oauth cluster -o json 2>/dev/null | jq -r '(.spec.identityProviders // []) | length' 2>/dev/null)
  idp_count=${idp_count:-0}
  if [[ "$idp_count" -ge 1 ]]; then
    record F.3 PASS "Identity provider configured" "$idp_count IdP(s) on oauth/cluster"
  else
    record F.3 WARN "Identity provider configured" "no IdP configured — only break-glass admin exists"
  fi

  # F.4 No crashlooping pods in core namespaces
  local crash count
  crash=$(oc get pods -A -o json 2>/dev/null | jq -r --arg p "$CORE_NS_PREFIX" '
    .items[] | select(.metadata.namespace | startswith($p))
    | select(any(.status.containerStatuses[]?; (.state.waiting?.reason // "")=="CrashLoopBackOff"))
    | "\(.metadata.namespace)/\(.metadata.name)"' 2>/dev/null)
  count=$(grep -c . <<<"$crash"); [[ -z "$crash" ]] && count=0
  if [[ "$count" -eq 0 ]]; then
    record F.4 PASS "No crashlooping core pods" "${CORE_NS_PREFIX}* namespaces clean"
  else
    record F.4 FAIL "No crashlooping core pods" "$count pod(s) in CrashLoopBackOff: $(echo "$crash" | head -3 | tr '\n' ' ')..."
  fi
}

# =============================================================================
# G. Storage
# =============================================================================
check_section_G() {
  section G "Storage" || return

  if [[ $OC_READY -ne 1 || $JQ_READY -ne 1 ]]; then
    for id in G.1 G.2; do record "$id" SKIP "Storage check" "oc/jq not ready"; done
    [[ $SMOKE_TEST -eq 1 ]] && record G.3 SKIP "PVC dynamic provisioning (smoke)" "oc/jq not ready"
    return
  fi

  # G.1 Default StorageClass exists
  local def_sc
  def_sc=$(oc get storageclass -o json 2>/dev/null | jq -r '.items[] | select((.metadata.annotations["storageclass.kubernetes.io/is-default-class"] // "false")=="true") | .metadata.name' 2>/dev/null)
  [[ -n "$def_sc" ]] \
    && record G.1 PASS "Default StorageClass present" "$def_sc" \
    || record G.1 FAIL "Default StorageClass present" "no default StorageClass set"

  # G.2 EBS CSI driver pods running
  local csi_total csi_run
  csi_total=$(oc get pods -n openshift-cluster-csi-drivers -o json 2>/dev/null | jq -r '.items | length' 2>/dev/null)
  csi_run=$(oc get pods -n openshift-cluster-csi-drivers -o json 2>/dev/null | jq -r '[.items[]|select(.status.phase=="Running")] | length' 2>/dev/null)
  csi_total=${csi_total:-0}; csi_run=${csi_run:-0}
  if [[ "$csi_total" -gt 0 && "$csi_run" -eq "$csi_total" ]]; then
    record G.2 PASS "EBS CSI driver healthy" "$csi_run/$csi_total CSI pods Running"
  elif [[ "$csi_total" -gt 0 ]]; then
    record G.2 WARN "EBS CSI driver healthy" "$csi_run/$csi_total CSI pods Running"
  else
    record G.2 WARN "EBS CSI driver healthy" "no pods in openshift-cluster-csi-drivers"
  fi

  # G.3 OPTIONAL smoke test — create + delete a 1Gi PVC (only mutating action)
  if [[ $SMOKE_TEST -eq 1 ]]; then
    local ns="rosa-health-smoke-$$" pvc="smoke-pvc" phase=""
    oc create namespace "$ns" >/dev/null 2>&1
    cat <<EOF | oc apply -f - >/dev/null 2>&1
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $pvc
  namespace: $ns
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
EOF
    local waited=0
    while [[ $waited -lt $SMOKE_TIMEOUT ]]; do
      phase=$(oc get pvc "$pvc" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)
      [[ "$phase" == "Bound" ]] && break
      sleep 3; waited=$((waited+3))
    done
    oc delete namespace "$ns" --wait=false >/dev/null 2>&1
    [[ "$phase" == "Bound" ]] \
      && record G.3 PASS "PVC dynamic provisioning (smoke)" "1Gi PVC Bound in ${waited}s, namespace cleaned up" \
      || record G.3 FAIL "PVC dynamic provisioning (smoke)" "PVC phase=${phase:-pending} after ${SMOKE_TIMEOUT}s"
  fi
}

# =============================================================================
# Run
# =============================================================================
printf "${C_HEAD}ROSA HCP Zero-Egress — Post-Install Health Check${C_RESET}\n"
printf "Cluster: %s   Region: %s   %s\n" "${CLUSTER_NAME:-<unset>}" "$REGION" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
printf "Mode: %s\n" "$([[ $SMOKE_TEST -eq 1 ]] && echo 'read-only + PVC smoke test' || echo 'read-only (no resources created or modified)')"

check_section_A
check_section_B
check_section_C
check_section_D
check_section_E
check_section_F
check_section_G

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
  printf "\n${C_FAIL}%d health item(s) failed. Cluster is not fully healthy.${C_RESET}\n" "$FAIL_N"
  exit 1
fi
printf "\n${C_PASS}No FAILs. Review any WARN/MANUAL items, then hand the cluster over.${C_RESET}\n"
exit 0