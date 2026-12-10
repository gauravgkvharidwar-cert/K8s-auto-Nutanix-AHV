#!/usr/bin/env bash
###############################################################################
# delete-k8s-cluster.sh
#
# Deletes the Kubernetes VMs created by create-k8s-cluster.sh (the control
# plane, including HA members recorded in ~/.nutanix-k8s/control-planes) and
# workers recorded by scale-k8s-workers.sh in ~/.nutanix-k8s/scaled-workers.
#
# Stages:
#   1/4 Load config & authenticate
#   2/4 Find VMs by name
#   3/4 Power off & delete VMs
#   4/4 Cleanup jump VM (kubeconfig, known_hosts)
###############################################################################
set -euo pipefail

# ---------------------------------------------------------------------------
# Colours & helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()  { printf '%b[INFO] %b%s%b\n' "$BLUE" "$NC" "$*" ; }
ok()    { printf '%b[OK]   %b%s%b\n' "$GREEN" "$NC" "$*" ; }
warn()  { printf '%b[WARN] %b%s%b\n' "$YELLOW" "$NC" "$*" ; }
err()   { printf '%b[ERR]  %b%s%b\n' "$RED" "$NC" "$*" >&2 ; }
die()   { err "$*"; exit 1 ; }

stage() {
  printf '\n%b=== STAGE %s/%s: %s ===%b\n' "$BLUE" "$1" "$2" "$3" "$NC"
}

# ---------------------------------------------------------------------------
# Locate config.env
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.env"

if [[ ! -f "$CONFIG_FILE" ]]; then
  die "config.env not found at $CONFIG_FILE."
fi

# shellcheck source=./config.env
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# Defaults
OS_USER="${OS_USER:-ubuntu}"
PC_PORT="9440"
API_BASE="https://${PC_IP}:${PC_PORT}/api"
AUTH_HTTP_CODE=""

# API key defaults
PC_AUTH_METHOD="${PC_AUTH_METHOD:-basic}"
PC_API_KEY_NAME="${PC_API_KEY_NAME:-}"
PC_API_KEY_VALUE="${PC_API_KEY_VALUE:-}"
PC_API_KEY_TYPE="${PC_API_KEY_TYPE:-API key}"
PC_SERVICE_ACCOUNT="${PC_SERVICE_ACCOUNT:-}"

NODE_NAMES=(
  "${NODE_MASTER_NAME:-k8s-master}"
  "${NODE_WORKER1_NAME:-k8s-worker-1}"
  "${NODE_WORKER2_NAME:-k8s-worker-2}"
)
NODE_IPS=(
  "${NODE_MASTER_IP:-}"
  "${NODE_WORKER1_IP:-}"
  "${NODE_WORKER2_IP:-}"
)

# Workers added by scale-k8s-workers.sh. The original three nodes stay first.
SCALED_WORKERS_FILE="${HOME}/.nutanix-k8s/scaled-workers"
SCALED_LOADED=0

append_delete_target() {
  local name="$1" ip="$2" existing
  [[ -n "$name" ]] || return 1
  for existing in "${NODE_NAMES[@]}"; do
    [[ "$existing" == "$name" ]] && return 1
  done
  NODE_NAMES+=("$name")
  NODE_IPS+=("$ip")
  return 0
}

if [[ -f "$SCALED_WORKERS_FILE" ]]; then
  [[ -r "$SCALED_WORKERS_FILE" ]] || die "Cannot read ${SCALED_WORKERS_FILE}."
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS='|' read -r scaled_name scaled_ip _ <<< "$line"
    if append_delete_target "$scaled_name" "$scaled_ip"; then
      SCALED_LOADED=$((SCALED_LOADED + 1))
    fi
  done < "$SCALED_WORKERS_FILE"
fi

# Extra control planes from config and from the inventory file.
# shellcheck source=lib/control-planes.sh
source "${SCRIPT_DIR}/lib/control-planes.sh"
# shellcheck source=lib/ntnx-pages.sh
source "${SCRIPT_DIR}/lib/ntnx-pages.sh"
CONTROL_PLANE_PLAN_STRICT=0
CONTROL_PLANES_LOADED=0
if plan_control_planes; then
  for cp_index in "${!CP_NAMES[@]}"; do
    if append_delete_target "${CP_NAMES[$cp_index]}" "${CP_IPS[$cp_index]}"; then
      CONTROL_PLANES_LOADED=$((CONTROL_PLANES_LOADED + 1))
    fi
  done
else
  warn "Control-plane settings could not be planned. Extra masters are removed only when listed in ${HOME}/.nutanix-k8s/control-planes."
fi
CONTROL_PLANES_FILE="${CONTROL_PLANES_FILE:-${HOME}/.nutanix-k8s/control-planes}"
if [[ -f "$CONTROL_PLANES_FILE" ]]; then
  [[ -r "$CONTROL_PLANES_FILE" ]] || die "Cannot read ${CONTROL_PLANES_FILE}."
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS='|' read -r cp_name cp_ip _ <<< "$line"
    if append_delete_target "$cp_name" "$cp_ip"; then
      CONTROL_PLANES_LOADED=$((CONTROL_PLANES_LOADED + 1))
    fi
  done < "$CONTROL_PLANES_FILE"
fi

# ---------------------------------------------------------------------------
# Authentication setup — supports Basic Auth or API Key
# ---------------------------------------------------------------------------
if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
  [[ -n "$PC_API_KEY_VALUE" ]] || die "PC_API_KEY_VALUE is required when PC_AUTH_METHOD=apikey"
  info "Using API Key authentication (key: $PC_API_KEY_NAME, service account: $PC_SERVICE_ACCOUNT)"
else
  # Basic Auth
  if [[ -z "${PC_PASSWORD:-}" ]]; then
    read -r -s -p "Enter Prism Central password for ${PC_USERNAME}: " PC_PASSWORD
    echo ""
  fi
  [[ -n "$PC_PASSWORD" ]] || die "PC_PASSWORD is required when PC_AUTH_METHOD=basic"
  info "Using Basic Auth authentication (user: $PC_USERNAME)"
fi

# ---------------------------------------------------------------------------
# Validate Prism Central credentials (Basic Auth or API Key)
# ---------------------------------------------------------------------------
api_auth() {
  if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
    step "Validating Prism Central credentials (API Key: $PC_API_KEY_NAME)..."
  else
    step "Validating Prism Central credentials (HTTP Basic Auth)..."
  fi
  local resp http_code body

  # Test authentication using the IAM users endpoint (always available)
  local auth_endpoint="${API_BASE}/iam/v4.0/authn/users?limit=1"

  info "Trying endpoint: ${auth_endpoint}"

  local curl_headers=(-sk --max-time 30)
  curl_headers+=(-w "\n__HTTP_CODE__:%{http_code}")
  curl_headers+=(-X GET "${auth_endpoint}")
  curl_headers+=(-H "Accept: application/json")

  if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
    curl_headers+=(-H "X-Ntnx-Api-Key: ${PC_API_KEY_VALUE}")
  else
    curl_headers+=(-u "${PC_USERNAME}:${PC_PASSWORD}")
  fi

  resp=$(curl "${curl_headers[@]}" 2>/dev/null) || \
    die "Failed to contact Prism Central at ${API_BASE}"

  http_code=$(echo "$resp" | awk -F'__HTTP_CODE__:' '/__HTTP_CODE__:/ {print $2}')
  body=$(echo "$resp" | sed '/^__HTTP_CODE__:/d')

  if [[ "$http_code" != "200" ]]; then
    err "Prism Central returned HTTP ${http_code} for authentication."
    err "Response body: $body"
    die "Authentication failed. Check PC_AUTH_METHOD / credentials and Prism Central URL."
  fi

  ok "Authenticated to Prism Central (HTTP ${http_code})."
  AUTH_HTTP_CODE="$http_code"
}

step() { printf '  --> %s\n' "$*"; }

# ---------------------------------------------------------------------------
# API helpers — Prism Central v4. Credentials are never written to the log.
# API_LAST_ETAG is the ETag from the most recent call that ran in this
# shell. API_LAST_BODY is that call's response body. NTNX_IF_MATCH is
# consumed once as the If-Match header.
# Command substitution discards both variables, so any call whose ETag
# is needed afterwards must run in the current shell.
# ---------------------------------------------------------------------------
API_LAST_CODE=""
API_LAST_ETAG=""
API_LAST_BODY=""
NTNX_IF_MATCH=""

ntnx_request_id() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  else
    uuidgen
  fi
}

api_call() {
  local method="$1" path="$2" payload_file="${3:-}"
  local request_id hdr_file resp http_code body if_match attempt wait_s
  local -a curl_args
  if_match="${NTNX_IF_MATCH:-}"
  NTNX_IF_MATCH=""

  for attempt in 1 2 3 4 5 6; do
    request_id=$(ntnx_request_id)
    hdr_file=$(mktemp)
    curl_args=(-sk --max-time 120 -D "$hdr_file")
    curl_args+=(-H "Content-Type: application/json")
    curl_args+=(-H "Accept: application/json")
    curl_args+=(-H "NTNX-Request-Id: ${request_id}")
    curl_args+=(-w "\n__HTTP_CODE__:%{http_code}")
    curl_args+=(-X "$method")
    if [[ -n "$if_match" ]]; then
      curl_args+=(-H "If-Match: ${if_match}")
    fi
    if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
      curl_args+=(-H "X-Ntnx-Api-Key: ${PC_API_KEY_VALUE}")
    else
      curl_args+=(-u "${PC_USERNAME}:${PC_PASSWORD}")
    fi
    if [[ -n "$payload_file" && -f "$payload_file" ]]; then
      curl_args+=(--data @"$payload_file")
    fi

    resp=$(curl "${curl_args[@]}" "${API_BASE}${path}" 2>/dev/null) || {
      rm -f "$hdr_file"
      err "Failed to contact Prism Central for ${method} ${path}"
      return 1
    }
    http_code=$(printf '%s\n' "$resp" | awk -F'__HTTP_CODE__:' '/__HTTP_CODE__:/ {print $2}')
    body=$(printf '%s\n' "$resp" | sed '/^__HTTP_CODE__:/d')

    if [[ "$http_code" == "429" || "$http_code" == "503" ]]; then
      wait_s=$(awk '{
        line = $0
        gsub(/\r/, "", line)
        if (tolower(line) ~ /^retry-after:/) {
          sub(/^[^:]+:[ \t]*/, "", line)
          print line
          exit
        }
      }' "$hdr_file")
      rm -f "$hdr_file"
      if [[ "$attempt" -eq 6 ]]; then
        API_LAST_CODE="$http_code"
        API_LAST_ETAG=""
        API_LAST_BODY="$body"
        err "API call failed: ${method} ${path}"
        err "HTTP Code: ${http_code}"
        err "Response Body: ${body}"
        return 1
      fi
      if [[ ! "$wait_s" =~ ^[0-9]+$ || "$wait_s" -lt 1 || "$wait_s" -gt 60 ]]; then
        wait_s=$((2 ** attempt))
        [[ "$wait_s" -gt 30 ]] && wait_s=30
      fi
      warn "Prism Central rate limit on ${method} ${path} (HTTP ${http_code}). Waiting ${wait_s}s before retry ${attempt}/6."
      sleep "$wait_s"
      continue
    fi

    API_LAST_CODE="$http_code"
    # mawk ignores IGNORECASE, and Prism sends "ETag" on HTTP/1.1 and "etag" on HTTP/2.
    API_LAST_ETAG=$(awk '{
      line = $0
      gsub(/\r/, "", line)
      if (tolower(line) ~ /^etag:/) {
        sub(/^[^:]+:[ \t]*/, "", line)
        print line
        exit
      }
    }' "$hdr_file")
    API_LAST_BODY="$body"
    rm -f "$hdr_file"

    case "$http_code" in
      200|201|202|204) ;;
      *)
        err "API call failed: ${method} ${path}"
        err "HTTP Code: ${http_code}"
        err "Response Body: ${body}"
        return 1
        ;;
    esac
    printf '%s\n' "$body"
    return 0
  done
  err "API call failed: ${method} ${path}"
  return 1
}

task_id_from() {
  jq -r '.data.extId // .extId // empty'
}

wait_for_task() {
  local task_id="$1" desc="$2" timeout="${3:-600}"
  local encoded elapsed=0 interval=5 status task errors
  [[ -n "$task_id" && "$task_id" != "null" ]] || die "No task id returned for ${desc}."
  encoded=$(jq -nr --arg t "$task_id" '$t | @uri')
  info "Waiting for ${desc} (timeout ${timeout}s)..."
  while (( elapsed < timeout )); do
    task=$(api_call GET "/prism/v4.0/config/tasks/${encoded}") || return 1
    status=$(printf '%s\n' "$task" | jq -r '.data.status // empty')
    case "$status" in
      SUCCEEDED)
        ok "${desc} completed."
        return 0
        ;;
      FAILED|CANCELED|CANCELLED|ABORTED)
        errors=$(printf '%s\n' "$task" | jq -r '
          [ (.data.errorMessages // [])[]? | (.message // .errorMessage // .),
            (.data.legacyErrorMessage // empty) ]
          | map(select(type == "string" and length > 0)) | unique | join("; ")')
        err "${desc} failed (status ${status}). ${errors}"
        return 1
        ;;
      *)
        sleep "$interval"
        elapsed=$((elapsed + interval))
        ;;
    esac
  done
  err "Timed out waiting for ${desc}."
  return 1
}

# One list for every VM, walked with v4 pagination. A 429 is retried by api_call
# and is never treated as "VM not found".
load_vm_index_page() {
  local rows name uuid
  rows=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r '
    (.data // [])[]
    | select(.name != null and .extId != null)
    | [.name, .extId]
    | @tsv
  ') || return 1
  while IFS=$'\t' read -r name uuid || [[ -n "${name:-}" ]]; do
    if [[ -z "$name" || -z "$uuid" ]]; then
      continue
    fi
    if [[ -z "${VM_BY_NAME[$name]:-}" ]]; then
      VM_BY_NAME["$name"]="$uuid"
    fi
  done <<< "$rows"
  return 0
}

load_vm_index() {
  VM_BY_NAME=()
  NTNX_PAGE_VISITOR=load_vm_index_page
  ntnx_foreach_page "/vmm/v4.0/ahv/config/vms" || \
    die "Failed to list VMs on Prism Central."
}

# ---------------------------------------------------------------------------
# Power state check. Also refreshes API_LAST_ETAG.
# Sets VM_POWER_STATE. Must run in the current shell so the ETag is kept.
# ---------------------------------------------------------------------------
vm_power_state() {
  local uuid="$1"
  api_call GET "/vmm/v4.0/ahv/config/vms/${uuid}" >/dev/null || return 1
  VM_POWER_STATE=$(printf '%s\n' "$API_LAST_BODY" | jq -r '.data.powerState // empty')
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  echo "============================================================"
  echo "  Nutanix AHV Kubernetes Cluster Deletion"
  echo "============================================================"
  echo "Prism Central: ${PC_IP}:${PC_PORT}"
  echo "VMs to delete : ${NODE_NAMES[*]}"
  echo "============================================================"
  if [[ "$SCALED_LOADED" -eq 1 ]]; then
    info "Including 1 worker from ${SCALED_WORKERS_FILE}."
  elif [[ "$SCALED_LOADED" -gt 1 ]]; then
    info "Including ${SCALED_LOADED} workers from ${SCALED_WORKERS_FILE}."
  fi

  # Stage 1
  stage 1 4 "Loading config & authenticating"
  api_auth

  # If auth returned 403/404, permissions are missing — cannot proceed
  if [[ "$AUTH_HTTP_CODE" == "403" || "$AUTH_HTTP_CODE" == "404" ]]; then
    die "Cannot proceed: service account $PC_SERVICE_ACCOUNT lacks required AHV permissions. Create an IAM Authorization Policy linking it to a role (e.g., Super Admin) and re-run."
  fi

  # Stage 2
  stage 2 4 "Finding VMs by name"
  declare -A VM_BY_NAME=()
  declare -A VM_UUIDS
  load_vm_index
  FOUND=0
  for name in "${NODE_NAMES[@]}"; do
    uuid="${VM_BY_NAME[$name]:-}"
    if [[ -n "$uuid" && "$uuid" != "null" ]]; then
      VM_UUIDS["$name"]="$uuid"
      ok "Found VM '$name' ($uuid)"
      FOUND=1
    else
      warn "VM '$name' not found — skipping."
    fi
  done

  if [[ $FOUND -eq 0 ]]; then
    info "No matching VMs found. Nothing to delete."
    if [[ -f "$SCALED_WORKERS_FILE" ]]; then
      warn "Left ${SCALED_WORKERS_FILE} in place. Remove it if those workers were already deleted."
    fi
    if [[ -f "${CONTROL_PLANES_FILE:-}" ]]; then
      warn "Left ${CONTROL_PLANES_FILE} in place. Remove it if those control planes were already deleted."
    fi
    exit 0
  fi

  # Confirmation
  echo ""
  read -r -p "Power off and delete the VMs listed above? [y/N]: " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || die "Aborted by user."

  # Stage 3
  stage 3 4 "Powering off & deleting VMs"
  for name in "${NODE_NAMES[@]}"; do
    uuid="${VM_UUIDS[$name]:-}"
    [[ -z "$uuid" ]] && continue

    step "Processing VM '$name' ($uuid)..."

    vm_power_state "$uuid" || die "Failed to read VM '$name'."
    state="$VM_POWER_STATE"
    if [[ "$state" == "ON" ]]; then
      info "Powering off '$name'..."
      [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for '$name'."
      local off_task
      NTNX_IF_MATCH="$API_LAST_ETAG"
      # Run in this shell so If-Match is consumed here, not only in a subshell.
      api_call POST "/vmm/v4.0/ahv/config/vms/${uuid}/\$actions/power-off" >/dev/null || \
        die "Failed to power off '$name'."
      off_task=$(printf '%s\n' "$API_LAST_BODY" | task_id_from)
      wait_for_task "$off_task" "Power off ${name}" 600 || die "Failed to power off '$name'."
      local waited=0
      while (( waited < 120 )); do
        vm_power_state "$uuid" || die "Failed to read VM '$name'."
        state="$VM_POWER_STATE"
        [[ "$state" == "OFF" ]] && break
        sleep 5
        waited=$((waited + 5))
      done
      [[ "$state" == "OFF" ]] || die "VM '$name' did not power off."
    fi

    info "Deleting '$name'..."
    vm_power_state "$uuid" || die "Failed to read VM '$name' before delete."
    [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for '$name'."
    local del_task
    NTNX_IF_MATCH="$API_LAST_ETAG"
    api_call DELETE "/vmm/v4.0/ahv/config/vms/${uuid}" >/dev/null || \
      die "Failed to delete VM '$name' ($uuid)."
    del_task=$(printf '%s\n' "$API_LAST_BODY" | task_id_from)
    if [[ -n "$del_task" ]]; then
      wait_for_task "$del_task" "Delete ${name}" 600 || die "Failed to delete VM '$name' ($uuid)."
    fi
    ok "VM '$name' ($uuid) deleted."
  done

  # Stage 4
  stage 4 4 "Cleaning up jump VM"
  KUBECONFIG_PATH="${HOME}/.kube/config"
  if [[ -f "$KUBECONFIG_PATH" ]]; then
    info "Removing $KUBECONFIG_PATH ..."
    rm -f "$KUBECONFIG_PATH"
    ok "Kubeconfig removed."
  fi

  if [[ -f "$SCALED_WORKERS_FILE" ]]; then
    info "Removing $SCALED_WORKERS_FILE ..."
    rm -f "$SCALED_WORKERS_FILE"
    ok "Scaled worker inventory removed."
  fi

  if [[ -f "${CONTROL_PLANES_FILE:-}" ]]; then
    info "Removing $CONTROL_PLANES_FILE ..."
    rm -f "$CONTROL_PLANES_FILE"
    ok "Control-plane inventory removed."
  fi

  if [[ "${CONTROL_PLANE_COUNT:-1}" -gt 1 && -n "${CONTROL_PLANE_VIP:-}" && -f "${HOME}/.ssh/known_hosts" ]]; then
    ssh-keygen -R "$CONTROL_PLANE_VIP" -f "${HOME}/.ssh/known_hosts" >/dev/null 2>&1 || true
  fi

  # Clear known_hosts entries for node IPs
  KNOWN_HOSTS="$HOME/.ssh/known_hosts"
  if [[ -f "$KNOWN_HOSTS" ]]; then
    for ip in "${NODE_IPS[@]}"; do
      [[ -n "$ip" ]] && ssh-keygen -R "$ip" -f "$KNOWN_HOSTS" 2>/dev/null || true
    done
    ok "known_hosts cleaned for node IPs."
  fi

  echo ""
  echo "============================================================"
  echo "  CLUSTER DELETION COMPLETE"
  echo "============================================================"
}

main "$@"