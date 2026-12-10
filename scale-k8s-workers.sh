#!/usr/bin/env bash
###############################################################################
# scale-k8s-workers.sh
#
# Adds worker nodes to a cluster already built by create-k8s-cluster.sh.
# The number of workers is --count N, or SCALE_WORKER_COUNT in config.env.
# Each run joins that many workers that are not already in the cluster.
# Unfinished workers from an earlier run are finished first and count toward N.
#
# Prerequisites:
#   - setup-jump-vm.sh has been run on this Ubuntu VM
#   - create-k8s-cluster.sh has initialised the control plane
#   - config.env is filled in
#
# Stages:
#   0/7 Load configuration and the worker count
#   1/7 Authenticate to Prism Central v4 API
#   2/7 Check the existing control plane
#   3/7 Plan worker names and static IPs
#   4/7 Discover AHV resources and create the VMs
#   5/7 Install Kubernetes and kubeadm join
#   6/7 Wait until the new nodes are Ready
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

step() { printf '  --> %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage: ./scale-k8s-workers.sh --count N [options]

Add N worker nodes to a cluster already created by create-k8s-cluster.sh.
N is how many workers to join that are not already in the cluster.
Unfinished workers from an earlier run are finished first and count toward N.
A later run with the same N adds N more workers.

Options:
  -n, --count N   Number of workers to add (overrides SCALE_WORKER_COUNT)
  -y, --yes       Do not prompt for confirmation
      --dry-run   Show the workers that would be added and exit
  -h, --help      Show this help

Names continue SCALE_WORKER_NAME_PREFIX. When that is empty, the prefix is
taken from NODE_WORKER1_NAME, so k8s-worker-1 is followed by k8s-worker-3.
Addresses start at SCALE_WORKER_START_IP. When that is empty, the first
address is the one after the highest worker IP already recorded. An address
already used by a node, the gateway, DNS, or the virtual IP is skipped.
The script takes the next free address and reports each conflict.
Sizing defaults to worker 1 (WORKER1_VCPU, WORKER1_MEM_MB, WORKER1_DISK_GB).

Examples:
  ./scale-k8s-workers.sh --count 2
  ./scale-k8s-workers.sh --count 1 --dry-run
  ./scale-k8s-workers.sh 3 --yes
EOF
}

for arg in "$@"; do
  if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
    usage
    exit 0
  fi
done

poll_until() {
  local desc="$1" max_wait="$2" interval="${3:-5}" elapsed=0
  shift 3
  info "$desc (timeout ${max_wait}s)..."
  while ! "$@"; do
    if [[ $elapsed -ge $max_wait ]]; then
      err "Timed out waiting: $desc"
      return 1
    fi
    printf '.'
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
  printf '\n'
  ok "$desc completed."
}

# ---------------------------------------------------------------------------
# Locate config.env
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.env"
SCALED_WORKERS_FILE="${HOME}/.nutanix-k8s/scaled-workers"

if [[ ! -f "$CONFIG_FILE" ]]; then
  die "config.env not found at $CONFIG_FILE. Copy config.env.sample and edit it first."
fi

# shellcheck source=./config.env
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
K8S_VERSION="${K8S_VERSION:-1.37.4}"
OS_USER="${OS_USER:-ubuntu}"
CLUSTER_NAME="${CLUSTER_NAME:-nutanix-k8s}"
CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-containerd}"
CONTAINER_RUNTIME="${CONTAINER_RUNTIME,,}"
case "$CONTAINER_RUNTIME" in
  containerd)
    CRI_SOCKET="unix:///var/run/containerd/containerd.sock"
    ;;
  crio|cri-o)
    CONTAINER_RUNTIME="crio"
    CRI_SOCKET="unix:///var/run/crio/crio.sock"
    ;;
  *)
    die "CONTAINER_RUNTIME must be 'containerd' or 'crio' (got '${CONTAINER_RUNTIME}')."
    ;;
esac
CRIO_REPO_URL="https://download.opensuse.org/repositories/isv:/cri-o:/stable:/v$(echo "$K8S_VERSION" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')/deb"
GATEWAY="${GATEWAY:-10.0.1.1}"
DNS_SERVERS="${DNS_SERVERS:-8.8.8.8 1.1.1.1}"
STORAGE_CONTAINER_NAME="${STORAGE_CONTAINER_NAME:-default-container-36350049423717}"
NET_PREFIX="${NET_PREFIX:-24}"
PC_PORT="9440"
API_BASE="https://${PC_IP}:${PC_PORT}/api"

PC_AUTH_METHOD="${PC_AUTH_METHOD:-basic}"
PC_API_KEY_NAME="${PC_API_KEY_NAME:-}"
PC_API_KEY_VALUE="${PC_API_KEY_VALUE:-}"
PC_API_KEY_TYPE="${PC_API_KEY_TYPE:-API key}"
PC_SERVICE_ACCOUNT="${PC_SERVICE_ACCOUNT:-}"

SSH_PUB_KEY_PATH="${SSH_PUB_KEY_PATH/#\~/$HOME}"
SSH_PRIV_KEY_PATH="${SSH_PUB_KEY_PATH%.pub}"
KUBECONFIG_PATH="${HOME}/.kube/config"

SCALE_VCPU="${SCALE_WORKER_VCPU:-${WORKER1_VCPU:-2}}"
SCALE_MEM_MB="${SCALE_WORKER_MEM_MB:-${WORKER1_MEM_MB:-4096}}"
SCALE_DISK_GB="${SCALE_WORKER_DISK_GB:-${WORKER1_DISK_GB:-50}}"
SCALE_WORKER_START_IP="${SCALE_WORKER_START_IP:-}"
SCALE_WORKER_NAME_PREFIX="${SCALE_WORKER_NAME_PREFIX:-}"

REQUIRED_VARS=(
  PC_IP SUBNET_NAME UBUNTU_IMAGE_NAME SSH_PUB_KEY_PATH
  NODE_MASTER_NAME NODE_MASTER_IP
  NODE_WORKER1_NAME NODE_WORKER1_IP
  NODE_WORKER2_NAME NODE_WORKER2_IP
  GATEWAY
)
missing=0
for v in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    err "Missing required variable: $v"
    missing=1
  fi
done
[[ $missing -eq 0 ]] || die "Please fill in all required variables in $CONFIG_FILE"
[[ -f "$SSH_PUB_KEY_PATH" ]] || die "SSH public key not found at $SSH_PUB_KEY_PATH. Run ./setup-jump-vm.sh first."

for cmd in curl jq python3 ssh; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing '$cmd'. Run ./setup-jump-vm.sh first."
done

# ---------------------------------------------------------------------------
# Worker count
# ---------------------------------------------------------------------------
COUNT=""
ASSUME_YES=0
DRY_RUN=0

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--count)
        [[ $# -ge 2 ]] || die "--count requires a number."
        [[ "$2" == -* ]] && die "--count requires a number."
        [[ -z "$COUNT" ]] || die "Worker count was given more than once."
        COUNT="$2"
        shift 2
        ;;
      --count=*)
        [[ -z "$COUNT" ]] || die "Worker count was given more than once."
        COUNT="${1#*=}"
        [[ -n "$COUNT" ]] || die "--count requires a number."
        shift
        ;;
      -y|--yes)
        ASSUME_YES=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        if [[ "$1" =~ ^[0-9]+$ ]]; then
          [[ -z "$COUNT" ]] || die "Worker count was given more than once."
          COUNT="$1"
          shift
        else
          die "Unknown argument: $1 (see --help)."
        fi
        ;;
    esac
  done
}

parse_args "$@"
COUNT="${COUNT:-${SCALE_WORKER_COUNT:-}}"
[[ -n "$COUNT" ]] || die "Set the number of workers to add: ./scale-k8s-workers.sh --count N"
[[ "$COUNT" =~ ^[0-9]+$ ]] || die "Worker count must be a positive integer (got '${COUNT}')."
[[ "$COUNT" -ge 1 ]] || die "Worker count must be at least 1."
[[ "$COUNT" -le 64 ]] || die "Refusing to add more than 64 workers in one run (got ${COUNT})."

for size_var in SCALE_VCPU SCALE_MEM_MB SCALE_DISK_GB; do
  [[ "${!size_var}" =~ ^[0-9]+$ && "${!size_var}" -ge 1 ]] || \
    die "${size_var} must be a positive integer (got '${!size_var}')."
done
[[ "$NET_PREFIX" =~ ^[0-9]+$ && "$NET_PREFIX" -ge 1 && "$NET_PREFIX" -le 32 ]] || \
  die "NET_PREFIX must be an IPv4 prefix length from 1 to 32 (got '${NET_PREFIX}')."
if [[ -n "$SCALE_WORKER_START_IP" && ! "$SCALE_WORKER_START_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  die "SCALE_WORKER_START_IP must be an IPv4 address (got '${SCALE_WORKER_START_IP}')."
fi

if [[ -n "$SCALE_WORKER_NAME_PREFIX" ]]; then
  WORKER_PREFIX="$SCALE_WORKER_NAME_PREFIX"
elif [[ "$NODE_WORKER1_NAME" =~ ^(.+)-[0-9]+$ ]]; then
  WORKER_PREFIX="${BASH_REMATCH[1]}"
else
  WORKER_PREFIX="k8s-worker"
fi
[[ "$WORKER_PREFIX" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || \
  die "Worker name prefix '${WORKER_PREFIX}' cannot be used in a VM hostname."

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR)
if [[ -f "$SSH_PRIV_KEY_PATH" ]]; then
  SSH_OPTS+=(-o IdentitiesOnly=yes -i "$SSH_PRIV_KEY_PATH")
fi

# Plan results. build_plan fills these; nothing is created until after confirm.
PLAN_NAME=()
PLAN_IP=()
PLAN_MODE=()
STALE_PENDING_NAMES=()
JOINED_REFRESH_NAME=()
JOINED_REFRESH_IP=()
EXISTING_VM_NAMES=()

# shellcheck source=lib/control-planes.sh
source "${SCRIPT_DIR}/lib/control-planes.sh"
# shellcheck source=lib/ntnx-pages.sh
source "${SCRIPT_DIR}/lib/ntnx-pages.sh"
plan_control_planes

# ---------------------------------------------------------------------------
# Authentication setup — supports Basic Auth or API Key
# ---------------------------------------------------------------------------
if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
  [[ -n "$PC_API_KEY_VALUE" ]] || die "PC_API_KEY_VALUE is required when PC_AUTH_METHOD=apikey"
  info "Using API Key authentication (key: $PC_API_KEY_NAME, service account: $PC_SERVICE_ACCOUNT)"
else
  if [[ -z "${PC_USERNAME:-}" ]]; then
    die "PC_USERNAME is required when PC_AUTH_METHOD=basic"
  fi
  if [[ -z "${PC_PASSWORD:-}" ]]; then
    read -r -s -p "Enter Prism Central password for ${PC_USERNAME}: " PC_PASSWORD
    echo ""
  fi
  [[ -n "$PC_PASSWORD" ]] || die "PC_PASSWORD is required when PC_AUTH_METHOD=basic"
  info "Using Basic Auth authentication (user: $PC_USERNAME)"
fi

# ---------------------------------------------------------------------------
# API helpers — Prism Central v4 (Basic Auth or API key)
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
  local request_id hdr_file resp http_code body if_match
  request_id=$(ntnx_request_id)
  hdr_file=$(mktemp)
  if_match="${NTNX_IF_MATCH:-}"
  NTNX_IF_MATCH=""

  local curl_args=(-sk --max-time 120 -D "$hdr_file")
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

  if [[ "${NTNX_API_QUIET:-}" != "1" ]]; then
    printf '%b[INFO] %b%s %s%b\n' "$BLUE" "$NC" "$method" "$path" "$NC" >&2
  fi

  resp=$(curl "${curl_args[@]}" "${API_BASE}${path}" 2>/dev/null) || {
    rm -f "$hdr_file"
    err "Failed to contact Prism Central for ${method} ${path}"
    return 1
  }
  http_code=$(printf '%s\n' "$resp" | awk -F'__HTTP_CODE__:' '/__HTTP_CODE__:/ {print $2}')
  body=$(printf '%s\n' "$resp" | sed '/^__HTTP_CODE__:/d')
  API_LAST_CODE="$http_code"
  API_LAST_BODY="$body"
  # mawk ignores IGNORECASE. Prism sends "ETag" on HTTP/1.1 and "etag" on HTTP/2.
  API_LAST_ETAG=$(awk '{
    line = $0
    gsub(/\r/, "", line)
    if (tolower(line) ~ /^etag:/) {
      sub(/^[^:]+:[ \t]*/, "", line)
      print line
      exit
    }
  }' "$hdr_file")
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
}

task_id_from() {
  jq -r '.data.extId // .extId // empty'
}

wait_for_task() {
  local task_id="$1" desc="$2" timeout="${3:-1800}"
  local encoded elapsed=0 interval=10 status pct task errors
  [[ -n "$task_id" && "$task_id" != "null" ]] || die "No task id returned for ${desc}."
  encoded=$(jq -nr --arg t "$task_id" '$t | @uri')
  info "Waiting for ${desc} (timeout ${timeout}s)..."
  while (( elapsed < timeout )); do
    task=$(NTNX_API_QUIET=1 api_call GET "/prism/v4.0/config/tasks/${encoded}") || return 1
    status=$(printf '%s\n' "$task" | jq -r '.data.status // empty')
    pct=$(printf '%s\n' "$task" | jq -r '.data.progressPercentage // 0')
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
        info "${desc}: ${status:-UNKNOWN} ${pct}%"
        sleep "$interval"
        elapsed=$((elapsed + interval))
        ;;
    esac
  done
  err "Timed out waiting for ${desc}."
  return 1
}

api_auth() {
  if [[ "$PC_AUTH_METHOD" == "apikey" ]]; then
    step "Validating Prism Central credentials (API Key: $PC_API_KEY_NAME)..."
  else
    step "Validating Prism Central credentials (HTTP Basic Auth)..."
  fi
  local resp http_code body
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
}

image_page() {
  local uuid
  uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg name "$IMAGE_LOOKUP_NAME" '
    first((.data // [])[] | select(.name == $name) | .extId) // empty
  ') || return 1
  if [[ -n "$uuid" && "$uuid" != "null" ]]; then
    IMAGE_LOOKUP_UUID="$uuid"
    NTNX_PAGE_STOP=1
  fi
  return 0
}

image_ext_id_by_name() {
  local name="$1" filter
  filter=$(printf "name eq '%s'" "$name" | jq -sRr @uri)
  IMAGE_LOOKUP_NAME="$name"
  IMAGE_LOOKUP_UUID=""
  NTNX_PAGE_VISITOR=image_page
  ntnx_foreach_page "/vmm/v4.0/content/images" "\$filter=${filter}" || return 1
  printf '%s\n' "$IMAGE_LOOKUP_UUID"
}

storage_container_page() {
  local uuid
  uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg cluster "$CLUSTER_UUID" --arg name "$STORAGE_CONTAINER_NAME" '
    first(
      (.data // [])[]
      | select((.clusterExtId // "") == $cluster)
      | select(.name == $name)
      | .containerExtId
      | select(type == "string" and test("^[0-9a-fA-F-]{36}$"))
    ) // empty
  ') || return 1
  if [[ -n "$uuid" ]]; then
    STORAGE_CONTAINER_UUID="$uuid"
    NTNX_PAGE_STOP=1
  fi
  return 0
}

discover_storage_container() {
  STORAGE_CONTAINER_UUID=""
  NTNX_PAGE_VISITOR=storage_container_page
  ntnx_foreach_page "/clustermgmt/v4.0/config/storage-containers" || return 1
  [[ -n "$STORAGE_CONTAINER_UUID" ]]
}

cluster_page() {
  local uuid name
  if [[ -n "${AHV_CLUSTER_NAME:-}" ]]; then
    uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg name "$AHV_CLUSTER_NAME" '
      first((.data // [])[] | select(.name == $name) | .extId) // empty
    ') || return 1
    if [[ -n "$uuid" ]]; then
      CLUSTER_MATCH_UUID="$uuid"
      CLUSTER_MATCH_NAME="$AHV_CLUSTER_NAME"
      NTNX_PAGE_STOP=1
    fi
  elif [[ -z "${CLUSTER_MATCH_UUID:-}" ]]; then
    uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r 'first((.data // [])[] | .extId) // empty') || return 1
    name=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r 'first((.data // [])[] | .name) // "unknown"') || return 1
    if [[ -n "$uuid" ]]; then
      CLUSTER_MATCH_UUID="$uuid"
      CLUSTER_MATCH_NAME="$name"
      NTNX_PAGE_STOP=1
    fi
  fi
  return 0
}

subnet_page() {
  local uuid
  uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg name "$SUBNET_NAME" '
    first((.data // [])[] | select(.name == $name) | .extId) // empty
  ') || return 1
  if [[ -n "$uuid" ]]; then
    SUBNET_MATCH_UUID="$uuid"
    NTNX_PAGE_STOP=1
  fi
  return 0
}

discover_resources() {
  step "Discovering AHV cluster..."
  CLUSTER_MATCH_UUID=""
  CLUSTER_MATCH_NAME=""
  NTNX_PAGE_VISITOR=cluster_page
  ntnx_foreach_page "/clustermgmt/v4.0/config/clusters" || die "Failed to retrieve clusters from Prism Central."
  [[ -n "$CLUSTER_MATCH_UUID" ]] || die "No AHV cluster found on Prism Central."
  CLUSTER_UUID="$CLUSTER_MATCH_UUID"
  CLUSTER_NAME_AHV="$CLUSTER_MATCH_NAME"
  ok "AHV cluster: $CLUSTER_NAME_AHV ($CLUSTER_UUID)"

  step "Discovering storage container '$STORAGE_CONTAINER_NAME' on $CLUSTER_NAME_AHV..."
  if discover_storage_container; then
    ok "Storage container: $STORAGE_CONTAINER_NAME ($STORAGE_CONTAINER_UUID)"
  else
    die "Storage container '$STORAGE_CONTAINER_NAME' was not found on $CLUSTER_NAME_AHV. Set STORAGE_CONTAINER_NAME in $CONFIG_FILE."
  fi

  step "Discovering subnet '$SUBNET_NAME'..."
  SUBNET_MATCH_UUID=""
  NTNX_PAGE_VISITOR=subnet_page
  ntnx_foreach_page "/networking/v4.0/config/subnets" || die "Failed to list subnets on Prism Central."
  [[ -n "$SUBNET_MATCH_UUID" ]] || die "Subnet '$SUBNET_NAME' not found."
  SUBNET_UUID="$SUBNET_MATCH_UUID"
  ok "Subnet: $SUBNET_NAME ($SUBNET_UUID)"

  step "Checking Ubuntu image '$UBUNTU_IMAGE_NAME'..."
  local image_uuid img_payload img_resp task_id allow_insecure
  image_uuid=$(image_ext_id_by_name "$UBUNTU_IMAGE_NAME") || die "Failed to query Prism Central images."
  if [[ -n "$image_uuid" ]]; then
    IMAGE_UUID="$image_uuid"
    ok "Ubuntu image found in PC Image Service ($IMAGE_UUID)."
    return 0
  fi

  warn "Ubuntu image '$UBUNTU_IMAGE_NAME' not found in PC Image Service."
  [[ -n "${UBUNTU_IMAGE_URL:-}" ]] || die "Set UBUNTU_IMAGE_URL. Prism Central downloads that URL itself."
  allow_insecure=false
  [[ "$UBUNTU_IMAGE_URL" == http://* ]] && allow_insecure=true
  step "Registering image from ${UBUNTU_IMAGE_URL}"
  img_payload=$(mktemp)
  jq -n \
    --arg name "$UBUNTU_IMAGE_NAME" \
    --arg desc "Ubuntu cloud image for Kubernetes nodes" \
    --arg url "$UBUNTU_IMAGE_URL" \
    --arg cluster "$CLUSTER_UUID" \
    --argjson insecure "$allow_insecure" \
    '{
      name: $name,
      description: $desc,
      type: "DISK_IMAGE",
      source: {
        "$objectType": "vmm.v4.content.UrlSource",
        url: $url,
        shouldAllowInsecureUrl: $insecure
      },
      clusterLocationExtIds: [$cluster]
    }' >"$img_payload"
  img_resp=$(api_call POST "/vmm/v4.0/content/images" "$img_payload") || \
    die "Failed to register Ubuntu image in PC."
  rm -f "$img_payload"
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$img_resp" | task_id_from)
  wait_for_task "$task_id" "Ubuntu image registration" 1800 || \
    die "Ubuntu image registration failed. Prism Central must be able to download ${UBUNTU_IMAGE_URL}."
  image_uuid=$(image_ext_id_by_name "$UBUNTU_IMAGE_NAME") || die "Failed to query Prism Central images."
  [[ -n "$image_uuid" ]] || die "Image task succeeded but '${UBUNTU_IMAGE_NAME}' was not found."
  IMAGE_UUID="$image_uuid"
  ok "Ubuntu image registered ($IMAGE_UUID)."
}

# ---------------------------------------------------------------------------
# Cloud-init and VM create
# ---------------------------------------------------------------------------
generate_cloud_init() {
  local hostname="$1" static_ip="$2"
  local gateway="$GATEWAY"
  local pubkey dns_list
  pubkey=$(cat "$SSH_PUB_KEY_PATH")
  dns_list=$(printf '"%s",' $DNS_SERVERS | sed 's/,$//')

  cat <<EOF
#cloud-config
hostname: ${hostname}
fqdn: ${hostname}.cluster.local
manage_etc_hosts: true
preserve_hostname: false
ssh_pwauth: false
users:
  - name: ${OS_USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [sudo]
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - ${pubkey}
write_files:
  - path: /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    permissions: '0644'
    content: |
      network: {config: disabled}
  - path: /etc/netplan/99-static-ip.yaml
    permissions: '0644'
    content: |
      network:
        version: 2
        ethernets:
          primary:
            match:
              name: "e*"
            dhcp4: false
            dhcp6: false
            addresses:
              - ${static_ip}/${NET_PREFIX}
            routes:
              - to: default
                via: ${gateway}
            nameservers:
              addresses: [${dns_list}]
runcmd:
  - rm -f /etc/netplan/50-cloud-init.yaml
  - netplan apply
  - install -d -m 700 -o ${OS_USER} -g ${OS_USER} /home/${OS_USER}/.ssh
  - touch /home/${OS_USER}/.ssh/authorized_keys
  - grep -qxF '${pubkey}' /home/${OS_USER}/.ssh/authorized_keys || echo '${pubkey}' >> /home/${OS_USER}/.ssh/authorized_keys
  - chown ${OS_USER}:${OS_USER} /home/${OS_USER}/.ssh/authorized_keys
  - chmod 600 /home/${OS_USER}/.ssh/authorized_keys
  - systemctl enable ssh
  - systemctl start ssh
EOF
}

generate_vm_payload() {
  local vm_name="$1" vcpu="$2" mem_mb="$3" disk_gb="$4" image_uuid="$5"
  local mem_bytes disk_bytes container_json
  mem_bytes=$((mem_mb * 1024 * 1024))
  disk_bytes=$((disk_gb * 1024 * 1024 * 1024))
  if [[ "${STORAGE_CONTAINER_UUID:-}" =~ ^[0-9a-fA-F-]{36}$ ]]; then
    container_json=$(jq -nc --arg id "$STORAGE_CONTAINER_UUID" '{extId: $id}')
  else
    container_json='null'
  fi

  jq -n \
    --arg name "$vm_name" \
    --arg desc "Kubernetes worker - ${vm_name}" \
    --argjson sockets "$vcpu" \
    --argjson memory "$mem_bytes" \
    --argjson disk "$disk_bytes" \
    --arg cluster "$CLUSTER_UUID" \
    --arg image "$image_uuid" \
    --arg subnet "$SUBNET_UUID" \
    --argjson container "$container_json" \
    '{
      name: $name,
      description: $desc,
      numSockets: $sockets,
      numCoresPerSocket: 1,
      numThreadsPerCore: 1,
      memorySizeBytes: $memory,
      cluster: {extId: $cluster},
      disks: [
        {
          diskAddress: {busType: "SCSI", index: 0},
          backingInfo: (
            {
              "$objectType": "vmm.v4.ahv.config.VmDisk",
              diskSizeBytes: $disk,
              dataSource: {
                reference: {
                  "$objectType": "vmm.v4.ahv.config.ImageReference",
                  imageExtId: $image
                }
              }
            } + (if $container == null then {} else {storageContainer: $container} end)
          )
        }
      ],
      nics: [
        {
          nicBackingInfo: {
            "$objectType": "vmm.v4.ahv.config.VirtualEthernetNic",
            model: "VIRTIO",
            isConnected: true
          },
          nicNetworkInfo: {
            "$objectType": "vmm.v4.ahv.config.VirtualEthernetNicNetworkInfo",
            nicType: "NORMAL_NIC",
            vlanMode: "ACCESS",
            subnet: {extId: $subnet},
            ipv4Config: {
              "$objectType": "vmm.v4.ahv.config.Ipv4Config",
              shouldAssignIp: false
            }
          }
        }
      ],
      bootConfig: {
        "$objectType": "vmm.v4.ahv.config.LegacyBoot",
        bootOrder: ["DISK", "CDROM", "NETWORK"]
      }
    }'
}

vm_exists_page() {
  local uuid
  uuid=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg name "$VM_EXISTS_NAME" '
    first((.data // [])[] | select(.name == $name) | .extId) // empty
  ') || return 1
  if [[ -n "$uuid" && "$uuid" != "null" ]]; then
    VM_EXISTS_UUID="$uuid"
    NTNX_PAGE_STOP=1
  fi
  return 0
}

vm_exists() {
  local name="$1" filter
  filter=$(printf "name eq '%s'" "$name" | jq -sRr @uri)
  VM_EXISTS_NAME="$name"
  VM_EXISTS_UUID=""
  NTNX_PAGE_VISITOR=vm_exists_page
  ntnx_foreach_page "/vmm/v4.0/ahv/config/vms" "\$filter=${filter}" || return 1
  printf '%s\n' "$VM_EXISTS_UUID"
}

power_on_vm() {
  local vm_uuid="$1" vm_name="$2" resp task_id
  NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}" >/dev/null || \
    die "Failed to read VM '$vm_name' before power on."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/\$actions/power-on") || \
    die "Failed to power on VM '$vm_name'."
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Power on ${vm_name}" 600 || die "Failed to power on VM '$vm_name'."
}

power_off_vm() {
  local vm_uuid="$1" vm_name="$2" resp task_id
  NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}" >/dev/null || \
    die "Failed to read VM '$vm_name' before power off."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/\$actions/power-off") || \
    die "Failed to power off VM '$vm_name'."
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Power off ${vm_name}" 600 || die "Failed to power off VM '$vm_name'."
}

stage_cloud_init() {
  local vm_uuid="$1" vm_name="$2" static_ip="$3"
  local payload resp task_id userdata
  step "Staging cloud-init on '$vm_name' (IP ${static_ip}/${NET_PREFIX}, SSH key)..."
  userdata=$(generate_cloud_init "$vm_name" "$static_ip" | base64 -w0)
  payload=$(mktemp)
  jq -n --arg userdata "$userdata" '{
    config: {
      "$objectType": "vmm.v4.ahv.config.CloudInit",
      datasourceType: "CONFIG_DRIVE_V2",
      cloudInitScript: {
        "$objectType": "vmm.v4.ahv.config.Userdata",
        value: $userdata
      }
    }
  }' >"$payload"
  NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}" >/dev/null || \
    die "Failed to read VM '$vm_name' before cloud-init."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/\$actions/customize-guest" "$payload") || \
    die "Failed to stage cloud-init on '$vm_name'."
  rm -f "$payload"
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Cloud-init for ${vm_name}" 300 || \
    die "Failed to stage cloud-init on '$vm_name'."
}

release_assigned_ip() {
  local vm_uuid="$1" vm_name="$2"
  local nic_id current_ip resp task_id
  # Stay in this shell so the ETag is still available for If-Match.
  NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}" >/dev/null || return 1
  nic_id=$(printf '%s\n' "$API_LAST_BODY" | jq -r '.data.nics[0].extId // empty')
  current_ip=$(printf '%s\n' "$API_LAST_BODY" | jq -r '.data.nics[0].nicNetworkInfo.ipv4Config.ipAddress.value // empty')
  if [[ -z "$nic_id" || -z "$current_ip" || "$current_ip" == "null" ]]; then
    return 0
  fi
  info "Releasing AHV address ${current_ip} on ${vm_name}..."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/nics/${nic_id}/\$actions/release-ip") || \
    die "Failed to release ${current_ip} on '$vm_name'."
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Release IP on ${vm_name}" 300 || \
    die "Failed to release ${current_ip} on '$vm_name'."
}

wait_vm_power_state() {
  local vm_uuid="$1" want="$2" timeout="${3:-300}"
  local elapsed=0 body state=""
  while (( elapsed < timeout )); do
    body=$(NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}") || return 1
    state=$(printf '%s\n' "$body" | jq -r '.data.powerState // empty')
    [[ "$state" == "$want" ]] && return 0
    sleep 10
    elapsed=$((elapsed + 10))
  done
  err "VM ${vm_uuid} power state is '${state:-unknown}', wanted ${want}."
  return 1
}

apply_cloud_init() {
  local vm_uuid="$1" vm_name="$2" static_ip="$3"
  local body power current_ip
  body=$(NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}") || \
    die "Failed to read VM '$vm_name'."
  power=$(printf '%s\n' "$body" | jq -r '.data.powerState // empty')
  current_ip=$(printf '%s\n' "$body" | jq -r '.data.nics[0].nicNetworkInfo.ipv4Config.ipAddress.value // empty')

  if [[ "$current_ip" == "$static_ip" ]]; then
    ok "VM '$vm_name' already has ${static_ip}."
    if [[ "$power" != "ON" ]]; then
      power_on_vm "$vm_uuid" "$vm_name"
      wait_vm_power_state "$vm_uuid" "ON" 300 || die "VM '$vm_name' did not power on."
    fi
    return 0
  fi

  if [[ ( -z "$current_ip" || "$current_ip" == "null" ) && "$power" == "ON" ]]; then
    ok "VM '$vm_name' is using guest-configured networking."
    return 0
  fi

  info "VM '$vm_name' address is '${current_ip:-unassigned}'; applying cloud-init for ${static_ip}."
  if [[ "$power" == "ON" ]]; then
    step "Powering off '$vm_name' to stage cloud-init..."
    power_off_vm "$vm_uuid" "$vm_name"
    wait_vm_power_state "$vm_uuid" "OFF" 300 || die "VM '$vm_name' did not power off."
  fi
  release_assigned_ip "$vm_uuid" "$vm_name"
  stage_cloud_init "$vm_uuid" "$vm_name" "$static_ip"
  step "Powering on VM '$vm_name'..."
  power_on_vm "$vm_uuid" "$vm_name"
  wait_vm_power_state "$vm_uuid" "ON" 300 || die "VM '$vm_name' did not power on."
}

# ---------------------------------------------------------------------------
# SSH, runtime, and kubeadm
# ---------------------------------------------------------------------------
ssh_node() {
  local ip="$1"
  shift
  ssh "${SSH_OPTS[@]}" -n "${OS_USER}@${ip}" "$@"
}

ssh_node_script() {
  local ip="$1" script="$2"
  printf '%s\n' "$script" | ssh "${SSH_OPTS[@]}" "${OS_USER}@${ip}" "sudo bash -s"
}

node_join_state() {
  local ip="$1"
  if ! ssh_node "$ip" true; then
    printf 'unreachable\n'
    return 0
  fi
  if ssh_node "$ip" sudo test -f /etc/kubernetes/kubelet.conf; then
    printf 'joined\n'
  else
    printf 'pending\n'
  fi
}

assert_node_runtime() {
  local target_ip="$1" target_role="$2" joined endpoint
  joined=$(ssh_node "$target_ip" "if sudo test -f /etc/kubernetes/kubelet.conf || sudo test -f /etc/kubernetes/admin.conf; then echo yes; fi" || true)
  [[ "$joined" == "yes" ]] || return 0

  endpoint=$(ssh_node_script "$target_ip" "$(cat <<'EOF'
endpoint=""
if [[ -f /var/lib/kubelet/kubeadm-flags.env ]]; then
  endpoint=$(grep -oE 'container-runtime-endpoint=[^[:space:]"]+' /var/lib/kubelet/kubeadm-flags.env | head -1 || true)
fi
if [[ -z "$endpoint" && -f /var/lib/kubelet/config.yaml ]]; then
  endpoint=$(awk '/^containerRuntimeEndpoint:/ {print $2; exit}' /var/lib/kubelet/config.yaml || true)
fi
if [[ -z "$endpoint" ]]; then
  if systemctl is-active --quiet crio && ! systemctl is-active --quiet containerd; then
    endpoint="crio"
  elif systemctl is-active --quiet containerd && ! systemctl is-active --quiet crio; then
    endpoint="containerd"
  fi
fi
printf '%s' "$endpoint"
EOF
)" | tr -d '[:space:]')
  [[ -n "$endpoint" ]] || return 1
  case "$CONTAINER_RUNTIME" in
    crio) [[ "$endpoint" == *crio* ]] || \
      die "$target_role is already using ${endpoint}. Set CONTAINER_RUNTIME to the runtime the cluster already uses." ;;
    containerd) [[ "$endpoint" == *containerd* ]] || \
      die "$target_role is already using ${endpoint}. Set CONTAINER_RUNTIME to the runtime the cluster already uses." ;;
  esac
}

install_k8s_components() {
  local target_ip="$1" target_role="$2"
  step "Installing ${CONTAINER_RUNTIME} and Kubernetes components on $target_role ($target_ip)..."
  assert_node_runtime "$target_ip" "$target_role" || \
    die "Could not detect the container runtime on $target_role ($target_ip)."

  local K8S_MAJOR_MINOR
  K8S_MAJOR_MINOR=$(echo "$K8S_VERSION" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
  local K8S_REPO_URL="https://pkgs.k8s.io/core:/stable:/v${K8S_MAJOR_MINOR}/deb"
  local runtime_block
  if [[ "$CONTAINER_RUNTIME" == "crio" ]]; then
    runtime_block=$(cat <<EOF
# 1. CRI-O (unused containerd must not own the CRI socket on a fresh node)
if systemctl list-unit-files containerd.service >/dev/null 2>&1; then
  if [[ ! -f /etc/kubernetes/kubelet.conf && ! -f /etc/kubernetes/admin.conf ]]; then
    systemctl disable --now containerd || true
  fi
fi
apt-get update -y
apt-get install -y curl gnupg ca-certificates
mkdir -p /etc/apt/keyrings
curl -fsSL "${CRIO_REPO_URL}/Release.key" -o /tmp/crio-release.key
gpg --batch --yes --dearmor -o /etc/apt/keyrings/cri-o-apt-keyring.gpg /tmp/crio-release.key
rm -f /tmp/crio-release.key
echo "deb [signed-by=/etc/apt/keyrings/cri-o-apt-keyring.gpg] ${CRIO_REPO_URL}/ /" > /etc/apt/sources.list.d/cri-o.list
apt-get update -y
apt-get install -y cri-o
mkdir -p /etc/crio/crio.conf.d
cat > /etc/crio/crio.conf.d/02-cgroup-manager.conf <<'CRIO'
[crio.runtime]
cgroup_manager = "systemd"
CRIO
rm -f /etc/cni/net.d/10-crio-bridge.conflist
systemctl enable crio
systemctl restart crio
EOF
)
  else
    runtime_block=$(cat <<'EOF'
# 1. containerd (unused CRI-O must not own the CRI socket on a fresh node)
if systemctl list-unit-files crio.service >/dev/null 2>&1; then
  if [[ ! -f /etc/kubernetes/kubelet.conf && ! -f /etc/kubernetes/admin.conf ]]; then
    systemctl disable --now crio || true
  fi
fi
if ! command -v containerd >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y containerd
fi
mkdir -p /etc/containerd
if [[ ! -s /etc/containerd/config.toml ]]; then
  containerd config default > /etc/containerd/config.toml
fi
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl enable containerd
systemctl restart containerd
EOF
)
  fi

  local script
  script=$(cat <<EOF
set -e
export DEBIAN_FRONTEND=noninteractive

${runtime_block}

# 2. Disable swap
swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

# 3. Kernel modules & sysctl
modprobe overlay
modprobe br_netfilter
cat > /etc/modules-load.d/containerd.conf <<'MOD'
overlay
br_netfilter
MOD
cat > /etc/sysctl.d/99-k8s.conf <<'SYS'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
SYS
sysctl --system

# 4. kubeadm, kubelet, kubectl (version ${K8S_VERSION})
if ! command -v kubeadm &>/dev/null; then
  mkdir -p /etc/apt/keyrings
  if ! curl -fsSL --max-time 30 "${K8S_REPO_URL}/Release.key" -o /tmp/k8s-release.key 2>/dev/null; then
    echo "ERROR: Kubernetes apt repository not reachable: ${K8S_REPO_URL}" >&2
    echo "Kubernetes v${K8S_VERSION} may not be released yet." >&2
    exit 1
  fi
  gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-release.key
  rm -f /tmp/k8s-release.key
  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] ${K8S_REPO_URL} /" > /etc/apt/sources.list.d/kubernetes.list
  apt-get update -y
  apt-get install -y kubelet=${K8S_VERSION}-1.1 kubeadm=${K8S_VERSION}-1.1 kubectl=${K8S_VERSION}-1.1 || \
    apt-get install -y kubelet kubeadm kubectl
  apt-mark hold kubelet kubeadm kubectl
fi

systemctl enable --now kubelet
EOF
)

  ssh_node_script "$target_ip" "$script" || \
    die "Failed to install Kubernetes components on $target_role ($target_ip)."
  ok "Kubernetes components installed on $target_role."
}

check_k8s_version_availability() {
  local K8S_MAJOR_MINOR
  K8S_MAJOR_MINOR=$(echo "$K8S_VERSION" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
  local K8S_REPO_URL="https://pkgs.k8s.io/core:/stable:/v${K8S_MAJOR_MINOR}/deb"

  step "Preflight: checking Kubernetes v${K8S_VERSION} availability..."
  info "Repository: ${K8S_REPO_URL}"
  if ! curl -fsSL --max-time 30 "${K8S_REPO_URL}/Release.key" -o /tmp/k8s-release.key 2>/dev/null; then
    rm -f /tmp/k8s-release.key
    die "Kubernetes apt repository not reachable: ${K8S_REPO_URL}. Edit K8S_VERSION in config.env and re-run."
  fi
  rm -f /tmp/k8s-release.key

  if [[ "$CONTAINER_RUNTIME" == "crio" ]]; then
    info "Preflight: checking CRI-O repository ${CRIO_REPO_URL}"
    if ! curl -fsSL --max-time 30 "${CRIO_REPO_URL}/Release.key" -o /tmp/crio-release.key 2>/dev/null; then
      rm -f /tmp/crio-release.key
      die "CRI-O apt repository not reachable: ${CRIO_REPO_URL}. Set CONTAINER_RUNTIME=containerd or choose a K8S_VERSION that has a matching CRI-O stream."
    fi
    rm -f /tmp/crio-release.key
    ok "CRI-O repository for v${K8S_MAJOR_MINOR} is reachable."
  fi
  ok "Kubernetes v${K8S_VERSION} repository is reachable."
}

verify_existing_cluster() {
  select_control_plane
  step "Checking SSH to control plane ${ACTIVE_CP_NAME} (${ACTIVE_CP_IP})..."
  ssh_node "$ACTIVE_CP_IP" true || \
    die "Cannot SSH to ${OS_USER}@${ACTIVE_CP_IP}. Run ./create-k8s-cluster.sh before adding workers."
  ssh_node "$ACTIVE_CP_IP" sudo test -f /etc/kubernetes/admin.conf || \
    die "Control plane is not initialised on ${ACTIVE_CP_NAME}. Run ./create-k8s-cluster.sh before adding workers."

  local remote_ver
  remote_ver=$(ssh_node "$ACTIVE_CP_IP" "kubelet --version 2>/dev/null || sudo kubelet --version" | awk 'NR==1 {print $2}' | sed 's/^v//')
  [[ -n "$remote_ver" ]] || die "Could not read the kubelet version on ${ACTIVE_CP_NAME}."
  if [[ "$remote_ver" != "$K8S_VERSION" ]]; then
    die "Control plane kubelet is v${remote_ver} but K8S_VERSION is ${K8S_VERSION}. Set K8S_VERSION=${remote_ver} in config.env and re-run."
  fi
  ok "Control plane kubelet is v${remote_ver}."

  assert_node_runtime "$ACTIVE_CP_IP" "$ACTIVE_CP_NAME" || \
    die "Could not detect the container runtime on ${ACTIVE_CP_NAME}."
  ok "Control plane runtime matches CONTAINER_RUNTIME=${CONTAINER_RUNTIME}."

  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi

  step "Refreshing kubeconfig from ${ACTIVE_CP_NAME}..."
  mkdir -p "${HOME}/.kube"
  ssh_node "$ACTIVE_CP_IP" sudo cat /etc/kubernetes/admin.conf > "$KUBECONFIG_PATH"
  chmod 600 "$KUBECONFIG_PATH"
  export KUBECONFIG="$KUBECONFIG_PATH"
  command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed. Run ./setup-jump-vm.sh first."
  kubectl get nodes >/dev/null || \
    die "kubectl cannot reach the API with ${KUBECONFIG_PATH}. admin.conf must list https://${CONTROL_PLANE_ENDPOINT}:6443."
  ok "Cluster API is reachable."
}

select_control_plane() {
  local i
  for i in "${!CP_NAMES[@]}"; do
    if ssh_node "${CP_IPS[$i]}" true && ssh_node "${CP_IPS[$i]}" sudo test -f /etc/kubernetes/admin.conf; then
      ACTIVE_CP_NAME="${CP_NAMES[$i]}"
      ACTIVE_CP_IP="${CP_IPS[$i]}"
      ok "Using control plane ${ACTIVE_CP_NAME} (${ACTIVE_CP_IP})."
      return 0
    fi
    warn "Control plane ${CP_NAMES[$i]} (${CP_IPS[$i]}) is not usable. Trying the next one."
  done
  die "No control plane with admin.conf is reachable. Run ./create-k8s-cluster.sh before adding workers."
}

fetch_join_command() {
  local join_cmd
  join_cmd=$(ssh_node "$ACTIVE_CP_IP" sudo kubeadm token create --print-join-command | tr -d '\r' | tail -n 1)
  [[ -n "$join_cmd" && "$join_cmd" == kubeadm\ join* ]] || \
    die "Could not create a kubeadm join command on ${ACTIVE_CP_NAME}."
  printf '%s\n' "$join_cmd"
}

join_worker() {
  local worker_name="$1" worker_ip="$2" join_cmd="$3"
  step "Joining worker $worker_name ($worker_ip) to cluster..."
  if ssh_node "$worker_ip" sudo test -f /etc/kubernetes/kubelet.conf; then
    ok "Worker $worker_name ($worker_ip) is already joined — skipping."
    return 0
  fi
  local join_script
  join_script=$(cat <<EOF
set -e
sudo ${join_cmd} --cri-socket ${CRI_SOCKET} --ignore-preflight-errors=all
EOF
)
  ssh_node_script "$worker_ip" "$join_script" || \
    die "Failed to join worker $worker_name ($worker_ip)."
  ok "Worker $worker_name ($worker_ip) joined the cluster."
}

node_is_ready() {
  local name="$1"
  kubectl get node "$name" -o json 2>/dev/null | jq -e --arg name "$name" '
    .metadata.name == $name and
    ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 1
  ' >/dev/null
}

# ---------------------------------------------------------------------------
# Worker inventory and address plan
# ---------------------------------------------------------------------------
is_initial_node() {
  local name="$1" cp
  [[ "$name" == "$NODE_WORKER1_NAME" || "$name" == "$NODE_WORKER2_NAME" ]] && return 0
  for cp in "${CP_NAMES[@]}"; do
    [[ "$name" == "$cp" ]] && return 0
  done
  return 1
}

index_of() {
  local name="$1" rest
  rest="${name#"${WORKER_PREFIX}-"}"
  if [[ "$rest" == "$name" || ! "$rest" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  printf '%d\n' "$((10#$rest))"
}

raise_max_index() {
  local idx="$1"
  if [[ "$idx" -gt "$MAX_INDEX" ]]; then
    MAX_INDEX="$idx"
  fi
}

list_prefix_vms_page() {
  local names name
  names=$(printf '%s\n' "$NTNX_PAGE_BODY" | jq -r --arg p "$WORKER_PREFIX" '
    (.data // [])[]
    | .name
    | select(type == "string")
    | select(startswith($p + "-"))
    | select(.[($p | length) + 1:] | test("^[0-9]+$"))
  ') || return 1
  while IFS= read -r name || [[ -n "${name:-}" ]]; do
    if [[ -n "$name" ]]; then
      EXISTING_VM_NAMES+=("$name")
    fi
  done <<< "$names"
  return 0
}

list_prefix_vms() {
  EXISTING_VM_NAMES=()
  NTNX_PAGE_VISITOR=list_prefix_vms_page
  ntnx_foreach_page "/vmm/v4.0/ahv/config/vms" || \
    die "Failed to list VMs on Prism Central."
}

declare -A STATE_IP=()
declare -A STATE_STATUS=()
declare -A USED_IP_OWNER=()
declare -A USED_IP_KIND=()
USED_IPS=()
IP_SKIP_IP=()
IP_SKIP_REASON=()

load_state() {
  local line name ip status
  STATE_IP=()
  STATE_STATUS=()
  [[ -f "$SCALED_WORKERS_FILE" ]] || return 0
  [[ -r "$SCALED_WORKERS_FILE" ]] || die "Cannot read ${SCALED_WORKERS_FILE}."
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS='|' read -r name ip status <<< "$line"
    [[ -z "$name" ]] && continue
    STATE_IP["$name"]="$ip"
    STATE_STATUS["$name"]="${status:-pending}"
  done < "$SCALED_WORKERS_FILE"
}

ensure_state_file() {
  mkdir -p "${HOME}/.nutanix-k8s"
  if [[ ! -f "$SCALED_WORKERS_FILE" ]]; then
    cat > "$SCALED_WORKERS_FILE" <<EOF
# Workers added by scale-k8s-workers.sh for ${CLUSTER_NAME}
# name|ip|status
# status is pending or joined
# delete-k8s-cluster.sh deletes these VMs along with the original three nodes
EOF
    chmod 600 "$SCALED_WORKERS_FILE"
  fi
}

state_upsert() {
  local name="$1" ip="$2" status="$3" tmp found=0 line
  ensure_state_file
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    if [[ -z "$line" || "$line" == \#* ]]; then
      printf '%s\n' "$line" >> "$tmp"
      continue
    fi
    if [[ "${line%%|*}" == "$name" ]]; then
      printf '%s|%s|%s\n' "$name" "$ip" "$status" >> "$tmp"
      found=1
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  done < "$SCALED_WORKERS_FILE"
  if [[ "$found" -eq 0 ]]; then
    printf '%s|%s|%s\n' "$name" "$ip" "$status" >> "$tmp"
  fi
  mv "$tmp" "$SCALED_WORKERS_FILE"
  chmod 600 "$SCALED_WORKERS_FILE"
}

state_remove() {
  local name="$1" tmp line
  [[ -f "$SCALED_WORKERS_FILE" ]] || return 0
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    if [[ "$line" != \#* && "${line%%|*}" == "$name" ]]; then
      continue
    fi
    printf '%s\n' "$line" >> "$tmp"
  done < "$SCALED_WORKERS_FILE"
  mv "$tmp" "$SCALED_WORKERS_FILE"
  chmod 600 "$SCALED_WORKERS_FILE"
}

remember_ip() {
  local ip="$1" owner="$2" kind="${3:-reserved}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 0
  if [[ -z "${USED_IP_OWNER[$ip]:-}" ]]; then
    USED_IPS+=("$ip")
    USED_IP_OWNER["$ip"]="$owner"
    USED_IP_KIND["$ip"]="$kind"
  elif [[ "$kind" == "worker" && "${USED_IP_KIND[$ip]}" != "worker" ]]; then
    USED_IP_KIND["$ip"]="worker"
  fi
}

allocate_ips() {
  local needed="$1"
  local ip_file py_err ip
  local -a used_args=()
  [[ "$needed" -ge 1 ]] || return 0
  IP_SKIP_IP=()
  IP_SKIP_REASON=()
  NEW_IPS=()
  for ip in "${USED_IPS[@]}"; do
    used_args+=("${USED_IP_KIND[$ip]:-reserved}|${ip}|${USED_IP_OWNER[$ip]:-another host}")
  done
  ip_file=$(mktemp)
  py_err=$(mktemp)
  if ! python3 - "$NET_PREFIX" "$NODE_WORKER1_IP" "$GATEWAY" "$SCALE_WORKER_START_IP" "$needed" "${used_args[@]}" >"$ip_file" 2>"$py_err" <<'PY'
import ipaddress
import sys

def fail(msg):
    print(msg, file=sys.stderr)
    raise SystemExit(1)

prefix = int(sys.argv[1])
anchor = sys.argv[2]
gateway = sys.argv[3]
start_arg = sys.argv[4]
count = int(sys.argv[5])
used_raw = sys.argv[6:]
try:
    net = ipaddress.ip_network(f"{anchor}/{prefix}", strict=False)
    gateway_ip = ipaddress.ip_address(gateway)
except ValueError as exc:
    fail(f"Could not parse the worker subnet: {exc}")
if gateway_ip not in net:
    fail(f"GATEWAY {gateway} is not in {net}. Check GATEWAY and NET_PREFIX.")

used = {}
worker_ips = []
for item in used_raw:
    if not item:
        continue
    parts = item.split("|", 2)
    if len(parts) != 3:
        fail(f"Invalid IP reservation: {item}")
    kind, ip_s, owner = parts
    try:
        ip = ipaddress.ip_address(ip_s)
    except ValueError as exc:
        fail(f"Invalid IP in the worker plan: {ip_s} ({exc})")
    if ip not in used:
        used[ip] = owner or "another host"
    if kind == "worker" and ip in net and ip != gateway_ip and ip not in (net.network_address, net.broadcast_address):
        worker_ips.append(ip)

if start_arg:
    try:
        cursor = ipaddress.ip_address(start_arg)
    except ValueError as exc:
        fail(f"SCALE_WORKER_START_IP is not an IPv4 address: {exc}")
    if cursor not in net:
        fail(f"SCALE_WORKER_START_IP {cursor} is not in {net}.")
else:
    # One past the highest worker. Conflicts above that are skipped one by one.
    cursor = (max(worker_ips) + 1) if worker_ips else (net.network_address + 1)

found = []
skipped = []
addr = cursor
last = net.broadcast_address
while addr < last and len(found) < count:
    if addr == net.network_address:
        skipped.append((str(addr), "the subnet network address"))
    elif addr == gateway_ip:
        skipped.append((str(addr), used.get(addr, "the gateway")))
    elif addr in used:
        skipped.append((str(addr), used[addr]))
    else:
        found.append(str(addr))
    addr += 1
if len(found) < count:
    fail(f"Only {len(found)} free addresses left in {net} from {cursor}, need {count}. Set SCALE_WORKER_START_IP or free addresses in this subnet.")
for ip_s, reason in skipped:
    print(f"SKIP\t{ip_s}\t{reason}", file=sys.stderr)
print("\n".join(found))
PY
  then
    cat "$py_err" >&2
    rm -f "$ip_file" "$py_err"
    die "Could not allocate static IPs for the new workers."
  fi
  local tag reason
  while IFS=$'\t' read -r tag ip reason || [[ -n "${tag:-}" ]]; do
    [[ "$tag" == "SKIP" && -n "$ip" ]] || continue
    IP_SKIP_IP+=("$ip")
    IP_SKIP_REASON+=("$reason")
    warn "${ip} conflicts with ${reason}. Checking the next address."
  done < "$py_err"
  rm -f "$py_err"
  mapfile -t NEW_IPS < "$ip_file"
  rm -f "$ip_file"
  [[ "${#NEW_IPS[@]}" -eq "$needed" ]] || \
    die "IP allocator returned ${#NEW_IPS[@]} addresses, expected ${needed}."
  if [[ "${#IP_SKIP_IP[@]}" -gt 0 ]]; then
    info "New workers start at ${NEW_IPS[0]}."
  fi
}

build_plan() {
  local name ip status idx join_state sort_idx
  local -a unfinished_lines=() unfinished_sorted=()
  local -A vm_present=()
  PLAN_NAME=()
  PLAN_IP=()
  PLAN_MODE=()
  STALE_PENDING_NAMES=()
  JOINED_REFRESH_NAME=()
  JOINED_REFRESH_IP=()
  USED_IPS=()
  USED_IP_OWNER=()
  USED_IP_KIND=()
  IP_SKIP_IP=()
  IP_SKIP_REASON=()
  MAX_INDEX=0

  list_prefix_vms
  load_state
  info "Prism Central has ${#EXISTING_VM_NAMES[@]} VMs named ${WORKER_PREFIX}-<number>."

  for name in "${EXISTING_VM_NAMES[@]}"; do
    vm_present["$name"]=1
  done

  for name in "$NODE_WORKER1_NAME" "$NODE_WORKER2_NAME"; do
    if idx=$(index_of "$name"); then
      raise_max_index "$idx"
    fi
  done
  remember_ip "$NODE_MASTER_IP" "control plane ${NODE_MASTER_NAME}"
  remember_ip "$NODE_WORKER1_IP" "$NODE_WORKER1_NAME" worker
  remember_ip "$NODE_WORKER2_IP" "$NODE_WORKER2_NAME" worker
  remember_ip "$GATEWAY" "the gateway"
  local cp_i
  for cp_i in "${!CP_IPS[@]}"; do
    remember_ip "${CP_IPS[$cp_i]}" "control plane ${CP_NAMES[$cp_i]}"
  done
  [[ "${CONTROL_PLANE_COUNT:-1}" -gt 1 ]] && remember_ip "$CONTROL_PLANE_VIP" "the control-plane virtual IP"
  # shellcheck disable=SC2086
  for ip in $DNS_SERVERS; do
    remember_ip "$ip" "DNS"
  done

  for name in "${!STATE_IP[@]}"; do
    is_initial_node "$name" && continue
    ip="${STATE_IP[$name]}"
    status="${STATE_STATUS[$name]}"
    if [[ -n "${vm_present[$name]:-}" ]]; then
      [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || \
        die "Worker '$name' is recorded in ${SCALED_WORKERS_FILE} without an IPv4 address."
      remember_ip "$ip" "$name" worker
      sort_idx=0
      if idx=$(index_of "$name"); then
        raise_max_index "$idx"
        sort_idx="$idx"
      fi
      join_state=$(node_join_state "$ip")
      case "$join_state" in
        joined)
          JOINED_REFRESH_NAME+=("$name")
          JOINED_REFRESH_IP+=("$ip")
          ;;
        pending)
          unfinished_lines+=("${sort_idx}|${name}|${ip}")
          ;;
        unreachable)
          if [[ "$status" == "joined" ]]; then
            warn "Cannot SSH to ${name} (${ip}). It is recorded as joined, so this run will leave it alone."
          else
            warn "Cannot SSH to ${name} (${ip}). This run will finish bringing it into the cluster."
            unfinished_lines+=("${sort_idx}|${name}|${ip}")
          fi
          ;;
        *)
          die "Unexpected join check result '${join_state}' for ${name}."
          ;;
      esac
    elif [[ "$status" == "joined" ]]; then
      warn "${name} is recorded as joined but the VM is gone. Its name will not be reused. Delete the Node if it is still in the cluster, then remove its line from ${SCALED_WORKERS_FILE} to reuse the name."
      remember_ip "$ip" "$name" worker
      if idx=$(index_of "$name"); then
        raise_max_index "$idx"
      fi
    else
      info "Pending record for ${name} has no VM. The name and address can be reused."
      STALE_PENDING_NAMES+=("$name")
    fi
  done

  # Drop stale names from the in-memory map so this run can reuse them.
  # Unset after the iteration above; unsetting a key mid-loop skips entries.
  if [[ "${#STALE_PENDING_NAMES[@]}" -gt 0 ]]; then
    for name in "${STALE_PENDING_NAMES[@]}"; do
      unset "STATE_IP[$name]"
      unset "STATE_STATUS[$name]"
    done
  fi

  for name in "${EXISTING_VM_NAMES[@]}"; do
    is_initial_node "$name" && continue
    if [[ -z "${STATE_IP[$name]:-}" ]]; then
      die "VM '${name}' is on AHV but is not recorded in ${SCALED_WORKERS_FILE}. Add a line '${name}|<ip>|pending' if it should be joined, or delete the VM in Prism, then re-run."
    fi
  done

  if [[ "${#unfinished_lines[@]}" -gt 0 ]]; then
    mapfile -t unfinished_sorted < <(printf '%s\n' "${unfinished_lines[@]}" | sort -t'|' -k1,1n)
  fi

  local take need_new line
  if [[ "${#unfinished_sorted[@]}" -gt "$COUNT" ]]; then
    take="$COUNT"
    warn "Found ${#unfinished_sorted[@]} unfinished workers. This run will finish ${take}. Re-run to continue the rest."
  else
    take="${#unfinished_sorted[@]}"
  fi
  need_new=$((COUNT - take))

  local i=0
  while [[ "$i" -lt "$take" ]]; do
    line="${unfinished_sorted[$i]}"
    IFS='|' read -r _ name ip <<< "$line"
    PLAN_NAME+=("$name")
    PLAN_IP+=("$ip")
    PLAN_MODE+=("finish")
    i=$((i + 1))
  done

  if [[ "$need_new" -gt 0 ]]; then
    allocate_ips "$need_new"
    local next=$((MAX_INDEX + 1)) created=0 hops=0
    while [[ "$created" -lt "$need_new" ]]; do
      hops=$((hops + 1))
      [[ "$hops" -le $((need_new + 1000)) ]] || \
        die "Ran out of free names under prefix ${WORKER_PREFIX}."
      name="${WORKER_PREFIX}-${next}"
      if [[ "${#name}" -gt 63 ]]; then
        die "Generated hostname '${name}' is longer than 63 characters. Use a shorter SCALE_WORKER_NAME_PREFIX."
      fi
      if [[ -n "${vm_present[$name]:-}" || -n "${STATE_IP[$name]:-}" ]]; then
        next=$((next + 1))
        continue
      fi
      ip="${NEW_IPS[$created]}"
      PLAN_NAME+=("$name")
      PLAN_IP+=("$ip")
      PLAN_MODE+=("create")
      created=$((created + 1))
      next=$((next + 1))
    done
  fi

  [[ "${#PLAN_NAME[@]}" -eq "$COUNT" ]] || \
    die "Internal error: planned ${#PLAN_NAME[@]} workers, expected ${COUNT}."

  local -A seen_name=() seen_ip=()
  for i in "${!PLAN_NAME[@]}"; do
    [[ -z "${seen_name[${PLAN_NAME[$i]}]:-}" ]] || \
      die "Internal error: ${PLAN_NAME[$i]} was planned twice."
    [[ -z "${seen_ip[${PLAN_IP[$i]}]:-}" ]] || \
      die "Internal error: ${PLAN_IP[$i]} was planned twice."
    seen_name["${PLAN_NAME[$i]}"]=1
    seen_ip["${PLAN_IP[$i]}"]=1
  done
}

print_plan() {
  local i mode
  echo ""
  echo "Cluster          : ${CLUSTER_NAME}"
  echo "Workers to join  : ${COUNT}"
  echo "Runtime          : ${CONTAINER_RUNTIME}"
  echo "Size             : ${SCALE_VCPU} vCPU, ${SCALE_MEM_MB} MiB, ${SCALE_DISK_GB} GiB"
  echo ""
  if [[ "${#IP_SKIP_IP[@]}" -gt 0 ]]; then
    echo "Skipped addresses already in use:"
    for i in "${!IP_SKIP_IP[@]}"; do
      printf '  %-16s conflicts with %s\n' "${IP_SKIP_IP[$i]}" "${IP_SKIP_REASON[$i]}"
    done
    echo "Allocation continued at the next free address."
    echo ""
  fi
  printf '  %-24s %-16s %-8s %s\n' "NAME" "IP" "ACTION" "DETAIL"
  for i in "${!PLAN_NAME[@]}"; do
    mode="${PLAN_MODE[$i]}"
    if [[ "$mode" == "create" ]]; then
      printf '  %-24s %-16s %-8s %s\n' "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}" "create" "new VM"
    else
      printf '  %-24s %-16s %-8s %s\n' "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}" "finish" "VM exists, not joined"
    fi
  done
  echo ""
  echo "Already joined workers are not listed. A later run adds however many you pass to --count."
  echo "delete-k8s-cluster.sh removes these workers by reading ${SCALED_WORKERS_FILE}."
  echo ""
}

confirm_plan() {
  local answer
  if [[ "$ASSUME_YES" -eq 1 ]]; then
    info "Continuing without a prompt (--yes)."
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "No terminal for confirmation. Re-run with --yes to add ${COUNT} workers."
  fi
  read -r -p "Add these ${COUNT} worker node(s) to the cluster? [y/N]: " answer
  [[ "$answer" =~ ^[Yy]$ ]] || die "Aborted by user."
}

commit_plan_state() {
  local i name
  for name in "${STALE_PENDING_NAMES[@]}"; do
    info "Removing stale inventory line for ${name}."
    state_remove "$name"
  done
  for i in "${!JOINED_REFRESH_NAME[@]}"; do
    state_upsert "${JOINED_REFRESH_NAME[$i]}" "${JOINED_REFRESH_IP[$i]}" "joined"
  done
  for i in "${!PLAN_NAME[@]}"; do
    state_upsert "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}" "pending"
  done
}

create_vm() {
  local vm_name="$1" static_ip="$2"
  local existing_uuid payload_file create_resp task_id vm_uuid
  existing_uuid=$(vm_exists "$vm_name") || die "Failed to query existing VMs."
  if [[ -n "$existing_uuid" ]]; then
    ok "VM '$vm_name' already exists ($existing_uuid)."
    apply_cloud_init "$existing_uuid" "$vm_name" "$static_ip"
    return 0
  fi

  step "Creating VM '$vm_name' (vCPU=${SCALE_VCPU}, RAM=${SCALE_MEM_MB}MB, Disk=${SCALE_DISK_GB}GB, IP=${static_ip})..."
  payload_file=$(mktemp /tmp/vm-payload.XXXXXX.json)
  generate_vm_payload "$vm_name" "$SCALE_VCPU" "$SCALE_MEM_MB" "$SCALE_DISK_GB" "$IMAGE_UUID" > "$payload_file"
  create_resp=$(api_call POST "/vmm/v4.0/ahv/config/vms" "$payload_file") || \
    die "Failed to create VM '$vm_name'."
  rm -f "$payload_file"
  NTNX_IF_MATCH=""
  task_id=$(printf '%s\n' "$create_resp" | task_id_from)
  wait_for_task "$task_id" "Create VM ${vm_name}" 900 || die "Failed to create VM '$vm_name'."
  vm_uuid=$(vm_exists "$vm_name") || die "Failed to query VM '$vm_name' after create."
  [[ -n "$vm_uuid" ]] || die "Could not determine UUID for VM '$vm_name'."
  apply_cloud_init "$vm_uuid" "$vm_name" "$static_ip"
  ok "VM '$vm_name' ($vm_uuid) is ON."
}

prepare_existing_vm() {
  local vm_name="$1" static_ip="$2" existing_uuid
  existing_uuid=$(vm_exists "$vm_name") || die "Failed to query VM '$vm_name'."
  [[ -n "$existing_uuid" ]] || die "VM '$vm_name' disappeared before it could be joined."
  apply_cloud_init "$existing_uuid" "$vm_name" "$static_ip"
}

wait_for_ssh() {
  local vm_name="$1" static_ip="$2"
  if [[ -f "${HOME}/.ssh/known_hosts" ]]; then
    ssh-keygen -R "$static_ip" -f "${HOME}/.ssh/known_hosts" >/dev/null 2>&1 || true
  fi
  poll_until "SSH on ${static_ip}:22" 300 5 ssh_node "$static_ip" true || \
    die "SSH to ${OS_USER}@${static_ip} (${vm_name}) timed out. The address must be free, routed from this VM, and outside the subnet DHCP pool."
  ok "$vm_name ($static_ip) is reachable via SSH."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  echo "============================================================"
  echo "  Nutanix AHV Kubernetes Worker Scale-out"
  echo "============================================================"
  echo "Cluster name : $CLUSTER_NAME"
  echo "K8s version  : $K8S_VERSION"
  echo "Runtime      : $CONTAINER_RUNTIME"
  echo "Add workers  : $COUNT"
  echo "Name prefix  : $WORKER_PREFIX"
  if [[ -n "$SCALE_WORKER_START_IP" ]]; then
    echo "Start IP     : $SCALE_WORKER_START_IP"
  else
    echo "Start IP     : next free address after the current workers"
  fi
  echo "Size         : ${SCALE_VCPU} vCPU, ${SCALE_MEM_MB} MiB, ${SCALE_DISK_GB} GiB"
  echo "============================================================"

  stage 0 7 "Loading configuration and the worker count"
  ok "Adding ${COUNT} worker node(s). Configuration loaded from ${CONFIG_FILE}."

  stage 1 7 "Authenticating to Prism Central v4 API"
  api_auth

  stage 2 7 "Checking the existing control plane"
  verify_existing_cluster

  stage 3 7 "Planning worker names and static IPs"
  build_plan
  print_plan
  if [[ "$DRY_RUN" -eq 1 ]]; then
    ok "Dry run only. No VMs were created."
    exit 0
  fi
  confirm_plan

  stage 4 7 "Discovering AHV resources and creating VMs"
  check_k8s_version_availability
  discover_resources
  commit_plan_state

  local i
  for i in "${!PLAN_NAME[@]}"; do
    if [[ "${PLAN_MODE[$i]}" == "create" ]]; then
      create_vm "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}"
    else
      prepare_existing_vm "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}"
    fi
  done
  for i in "${!PLAN_NAME[@]}"; do
    wait_for_ssh "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}"
  done

  stage 5 7 "Installing Kubernetes and joining workers"
  local join_cmd
  join_cmd=$(fetch_join_command)
  for i in "${!PLAN_NAME[@]}"; do
    install_k8s_components "${PLAN_IP[$i]}" "${PLAN_NAME[$i]}"
    join_worker "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}" "$join_cmd"
    state_upsert "${PLAN_NAME[$i]}" "${PLAN_IP[$i]}" "joined"
  done

  stage 6 7 "Waiting until the new nodes are Ready"
  export KUBECONFIG="$KUBECONFIG_PATH"
  for i in "${!PLAN_NAME[@]}"; do
    poll_until "node ${PLAN_NAME[$i]} Ready" 600 10 node_is_ready "${PLAN_NAME[$i]}" || \
      die "Node ${PLAN_NAME[$i]} did not become Ready. Check Cilium on the cluster: kubectl -n kube-system get pods -o wide"
  done

  echo ""
  echo "============================================================"
  echo "  WORKER SCALE-OUT COMPLETE"
  echo "============================================================"
  kubectl get nodes -o wide || true
  echo ""
  echo "Joined ${COUNT} worker node(s)."
  echo "Inventory : ${SCALED_WORKERS_FILE}"
  echo "Kubeconfig: ${KUBECONFIG_PATH}"
  echo "============================================================"
}

main
