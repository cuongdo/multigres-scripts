#!/usr/bin/env bash
#
# verify-cluster.sh — Verify a Multigres cluster deployed on Kubernetes is fully healthy.
#
# Usage: verify-cluster.sh <cluster-name>
#
# Prerequisites:
#   - kubectl configured with the correct context
#   - psql available for connectivity check
#   - AWS_PROFILE set if using S3 backups

set -euo pipefail

##############################################################################
# Helpers
##############################################################################

PASS=0
FAIL=0

pass() {
  echo "[PASS] $*"
  PASS=$((PASS + 1))
}

fail() {
  echo "[FAIL] $*"
  FAIL=$((FAIL + 1))
}

##############################################################################
# Args
##############################################################################

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <cluster-name>" >&2
  exit 1
fi

CLUSTER="$1"

# Label selectors
SEL_INSTANCE="app.kubernetes.io/instance=${CLUSTER}"
SEL_POOL="${SEL_INSTANCE},app.kubernetes.io/component=shard-pool"

# Namespace — use current context's namespace, or default
NS=$(kubectl config view --minify -o jsonpath='{..namespace}' 2>/dev/null || true)
NS="${NS:-default}"
NS_FLAG=(-n "$NS")

echo "Verifying Multigres cluster: ${CLUSTER} (namespace: ${NS})"
echo "-----------------------------------------------------------"

##############################################################################
# 1. All pods Running
##############################################################################

check_pods() {
  local pods
  pods=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_INSTANCE}" \
    --no-headers 2>/dev/null) || { fail "All pods running: could not list pods"; return; }

  if [[ -z "$pods" ]]; then
    fail "All pods running: no pods found for cluster ${CLUSTER}"
    return
  fi

  local total=0 ok=0 bad_lines=""
  while IFS= read -r line; do
    total=$((total + 1))
    local name ready status
    name=$(awk '{print $1}' <<<"$line")
    ready=$(awk '{print $2}' <<<"$line")
    status=$(awk '{print $3}' <<<"$line")

    if [[ "$status" != "Running" ]]; then
      bad_lines+="  ${name}: ${status} (${ready})\n"
      continue
    fi

    # Validate READY counts: shard-pool pods should be 2/2, others 1/1
    local component
    component=$(kubectl get pod "${NS_FLAG[@]}" "$name" \
      -o jsonpath='{.metadata.labels.app\.kubernetes\.io/component}' 2>/dev/null)

    local expected_ready
    case "$component" in
      shard-pool) expected_ready="2/2" ;;
      *)          expected_ready="1/1" ;;
    esac

    if [[ "$ready" != "$expected_ready" ]]; then
      bad_lines+="  ${name}: ready ${ready}, expected ${expected_ready}\n"
      continue
    fi

    ok=$((ok + 1))
  done <<<"$pods"

  if [[ $ok -eq $total ]]; then
    pass "All pods running (${ok}/${total})"
  else
    fail "All pods running (${ok}/${total})"
    echo -e "$bad_lines"
  fi
}

check_pods

##############################################################################
# 2. Stanza created
##############################################################################

check_stanza() {
  local pool_pod
  pool_pod=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

  if [[ -z "$pool_pod" ]]; then
    fail "Stanza created: no shard-pool pod found"
    return
  fi

  local log_path="/var/lib/pooler/pgbackrest/log/multigres-stanza-create.log"
  local log_content
  log_content=$(kubectl exec "${NS_FLAG[@]}" "$pool_pod" -c postgres \
    -- cat "$log_path" 2>/dev/null) || {
    fail "Stanza created: log not found at ${log_path} in ${pool_pod}"
    return
  }

  # pgbackrest logs "stanza-create command end: completed successfully" on success
  if echo "$log_content" | grep -q "completed successfully"; then
    pass "Stanza created (${pool_pod})"
  else
    fail "Stanza created: log does not indicate success in ${pool_pod}"
  fi
}

check_stanza

##############################################################################
# 3. S3 backups configured
##############################################################################

check_s3_config() {
  local pool_pod
  pool_pod=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

  if [[ -z "$pool_pod" ]]; then
    fail "S3 backups configured: no shard-pool pod found"
    return
  fi

  local conf_path="/var/lib/pooler/pgbackrest/pgbackrest.conf"
  local conf_content
  conf_content=$(kubectl exec "${NS_FLAG[@]}" "$pool_pod" -c postgres \
    -- cat "$conf_path" 2>/dev/null) || {
    fail "S3 backups configured: config not found at ${conf_path} in ${pool_pod}"
    return
  }

  if echo "$conf_content" | grep -q "repo1-type=s3"; then
    pass "S3 backups configured (${pool_pod})"
  else
    fail "S3 backups configured: repo1-type=s3 not found in pgbackrest.conf"
  fi
}

check_s3_config

##############################################################################
# 4. Primary bootstrap completed
##############################################################################

check_primary_init() {
  # primary.init events are emitted by multipooler (in shard-pool pods)
  local pool_pods
  pool_pods=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)

  if [[ -z "$pool_pods" ]]; then
    fail "Primary bootstrap: no shard-pool pods found"
    return
  fi

  local found=false
  for pod in $pool_pods; do
    local logs
    logs=$(kubectl logs "${NS_FLAG[@]}" "$pod" -c multipooler 2>/dev/null) || continue
    if echo "$logs" | grep '"event_type":"primary.init"' | grep -q '"outcome":"success"'; then
      found=true
      break
    fi
  done

  if $found; then
    pass "Primary bootstrap completed"
  else
    fail "Primary bootstrap: no primary.init success event found in multipooler logs"
  fi
}

check_primary_init

##############################################################################
# 5. Standby restores completed
##############################################################################

check_standby_init() {
  # standby.init events are emitted by multipooler (in shard-pool pods)
  local pool_pods
  pool_pods=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)

  if [[ -z "$pool_pods" ]]; then
    fail "Standby restores: no shard-pool pods found"
    return
  fi

  # Count total shard-pool pods; standbys = total - 1 (primary)
  local pool_count
  pool_count=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    --no-headers 2>/dev/null | wc -l | tr -d ' ')
  local expected_standbys=$(( pool_count - 1 ))

  if [[ $expected_standbys -le 0 ]]; then
    pass "Standby restores: no standbys expected (single-node cluster)"
    return
  fi

  # Collect all standby.init success events across shard-pool multipooler logs
  local total_success=0
  for pod in $pool_pods; do
    local logs
    logs=$(kubectl logs "${NS_FLAG[@]}" "$pod" -c multipooler 2>/dev/null) || continue
    local count
    count=$(echo "$logs" | grep '"event_type":"restore.attempt"' |
            grep -c '"outcome":"success"' || true)
    total_success=$((total_success + count))
  done

  if [[ $total_success -ge $expected_standbys ]]; then
    pass "Standby restores completed (${total_success}/${expected_standbys})"
  else
    fail "Standby restores: ${total_success}/${expected_standbys} restore.attempt success events"
  fi
}

check_standby_init

##############################################################################
# 6. Streaming replication active
##############################################################################

check_replication() {
  local pool_pods
  pool_pods=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)

  if [[ -z "$pool_pods" ]]; then
    fail "Streaming replication: no shard-pool pods found"
    return
  fi

  local pod_array
  read -ra pod_array <<<"$pool_pods"
  local pool_count=${#pod_array[@]}

  if [[ $pool_count -le 1 ]]; then
    pass "Streaming replication: single-node cluster, skipping"
    return
  fi

  local expected_standbys=$((pool_count - 1))
  local all_ok=true
  local errors=""

  for pod in "${pod_array[@]}"; do
    # Determine if this pod is the primary
    local is_recovery
    is_recovery=$(kubectl exec "${NS_FLAG[@]}" "$pod" -c postgres \
      -- psql -h 127.0.0.1 -U postgres -d postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null) || {
      errors+="  ${pod}: could not connect to postgres\n"
      all_ok=false
      continue
    }

    is_recovery=$(echo "$is_recovery" | tr -d '[:space:]')

    if [[ "$is_recovery" == "f" ]]; then
      # Primary: check pg_stat_replication
      local rep_count
      rep_count=$(kubectl exec "${NS_FLAG[@]}" "$pod" -c postgres \
        -- psql -h 127.0.0.1 -U postgres -d postgres -tAc \
        "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming';" 2>/dev/null)
      rep_count=$(echo "$rep_count" | tr -d '[:space:]')

      if [[ "$rep_count" -ge "$expected_standbys" ]]; then
        : # ok
      else
        errors+="  ${pod} (primary): ${rep_count}/${expected_standbys} streaming replicas\n"
        all_ok=false
      fi
    else
      # Standby: check pg_stat_wal_receiver
      local wal_status
      wal_status=$(kubectl exec "${NS_FLAG[@]}" "$pod" -c postgres \
        -- psql -h 127.0.0.1 -U postgres -d postgres -tAc \
        "SELECT status FROM pg_stat_wal_receiver;" 2>/dev/null)
      wal_status=$(echo "$wal_status" | tr -d '[:space:]')

      if [[ "$wal_status" == "streaming" ]]; then
        : # ok
      else
        errors+="  ${pod} (standby): wal_receiver status '${wal_status}', expected 'streaming'\n"
        all_ok=false
      fi
    fi
  done

  if $all_ok; then
    pass "Streaming replication active (${expected_standbys} standbys)"
  else
    fail "Streaming replication"
    echo -e "$errors"
  fi
}

check_replication

##############################################################################
# 7. SELECT 1 through multigateway
##############################################################################

check_gateway_select() {
  local svc="${CLUSTER}-multigateway"
  local local_port
  local_port=$(( (RANDOM % 10000) + 20000 ))

  # Verify the service exists
  if ! kubectl get svc "${NS_FLAG[@]}" "$svc" &>/dev/null; then
    fail "SELECT 1 via multigateway: service ${svc} not found"
    return
  fi

  # Get the postgres password from the first shard-pool pod's secret
  local pool_pod
  pool_pod=$(kubectl get pods "${NS_FLAG[@]}" -l "${SEL_POOL}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  local secret_name
  secret_name=$(kubectl get pod "${NS_FLAG[@]}" "$pool_pod" \
    -o jsonpath='{.spec.containers[?(@.name=="postgres")].env[?(@.name=="POSTGRES_PASSWORD")].valueFrom.secretKeyRef.name}' 2>/dev/null)
  local pg_password=""
  if [[ -n "$secret_name" ]]; then
    pg_password=$(kubectl get secret "${NS_FLAG[@]}" "$secret_name" \
      -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null) || true
  fi

  # Start port-forward in background
  kubectl port-forward "${NS_FLAG[@]}" "svc/${svc}" "${local_port}:15432" &>/dev/null &
  local pf_pid=$!

  # Give port-forward a moment to establish
  sleep 2

  # Ensure cleanup
  cleanup_pf() { kill "$pf_pid" 2>/dev/null || true; wait "$pf_pid" 2>/dev/null || true; }
  trap cleanup_pf EXIT

  local result
  if [[ -n "$pg_password" ]]; then
    result=$(PGPASSWORD="$pg_password" psql -h 127.0.0.1 -p "$local_port" -U postgres -d postgres \
      -tAc "SELECT 1;" 2>/dev/null) || true
  else
    result=$(psql -h 127.0.0.1 -p "$local_port" -U postgres -d postgres \
      -tAc "SELECT 1;" 2>/dev/null) || true
  fi

  cleanup_pf
  trap - EXIT

  result=$(echo "$result" | tr -d '[:space:]')
  if [[ "$result" == "1" ]]; then
    pass "SELECT 1 via multigateway"
  else
    fail "SELECT 1 via multigateway: expected '1', got '${result}'"
  fi
}

check_gateway_select

##############################################################################
# Summary
##############################################################################

echo "-----------------------------------------------------------"
echo "Results: ${PASS} passed, ${FAIL} failed"

if [[ $FAIL -gt 0 ]]; then
  exit 1
fi
exit 0
