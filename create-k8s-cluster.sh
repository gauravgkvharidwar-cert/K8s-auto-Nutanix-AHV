#!/usr/bin/env bash
###############################################################################
# create-k8s-cluster.sh
#
# Creates a Kubernetes cluster on Nutanix AHV using the Prism Central v4 REST
# API (curl + jq only). The default is 1 control plane and 2 workers.
# CONTROL_PLANE_COUNT=3 or 5 builds a stacked-etcd control plane behind
# CONTROL_PLANE_VIP, announced by kube-vip.
#
# To add more workers later, run scale-k8s-workers.sh --count N.
#
# Prerequisites:
#   - setup-jump-vm.sh has been run on this Ubuntu VM
#   - config.env is filled in and sourced
#   - SSH public key exists at $SSH_PUB_KEY_PATH
#
# Stages:
#   0/9 Load configuration
#   1/9 Authenticate to Prism Central v4 API
#   2/9 Discover AHV cluster, subnet, and Ubuntu image
#   3/9 Provision control-plane and worker VMs
#   4/9 Bootstrap the first control plane (kubeadm init, kube-vip when HA)
#   5/9 Join additional control planes
#   6/9 Join worker nodes to the cluster
#   7/9 Install CNI (Cilium) via Helm
#   8/9 Install Metrics Server & verify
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

# ---------------------------------------------------------------------------
# Polling helper: print a dot every $2 seconds while condition is true
# ---------------------------------------------------------------------------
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

if [[ ! -f "$CONFIG_FILE" ]]; then
  die "config.env not found at $CONFIG_FILE. Copy config.env.sample and edit it first."
fi

# shellcheck source=./config.env
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# ---------------------------------------------------------------------------
# Validate required variables
# ---------------------------------------------------------------------------
REQUIRED_VARS=(
  PC_IP PC_USERNAME SUBNET_NAME UBUNTU_IMAGE_NAME SSH_PUB_KEY_PATH
  NODE_MASTER_NAME NODE_MASTER_IP MASTER_VCPU MASTER_MEM_MB MASTER_DISK_GB
  NODE_WORKER1_NAME NODE_WORKER1_IP WORKER1_VCPU WORKER1_MEM_MB WORKER1_DISK_GB
  NODE_WORKER2_NAME NODE_WORKER2_IP WORKER2_VCPU WORKER2_MEM_MB WORKER2_DISK_GB
)
missing=0
for v in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    err "Missing required variable: $v"
    missing=1
  fi
done
[[ $missing -eq 0 ]] || die "Please fill in all required variables in $CONFIG_FILE"

# Defaults
K8S_VERSION="${K8S_VERSION:-1.37.4}"
OS_USER="${OS_USER:-ubuntu}"
CLUSTER_NAME="${CLUSTER_NAME:-nutanix-k8s}"
POD_CIDR="${POD_CIDR:-172.20.0.0/16}"
SERVICE_CIDR="${SERVICE_CIDR:-172.16.0.0/16}"
CNI_MODE="${CNI_MODE:-cilium-kube-proxy}"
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
AUTH_HTTP_CODE=""

# API key defaults
PC_AUTH_METHOD="${PC_AUTH_METHOD:-basic}"
PC_API_KEY_NAME="${PC_API_KEY_NAME:-}"
PC_API_KEY_VALUE="${PC_API_KEY_VALUE:-}"
PC_API_KEY_TYPE="${PC_API_KEY_TYPE:-API key}"
PC_SERVICE_ACCOUNT="${PC_SERVICE_ACCOUNT:-}"

SSH_PUB_KEY_PATH="${SSH_PUB_KEY_PATH/#\~/$HOME}"
SSH_PRIV_KEY_PATH="${SSH_PUB_KEY_PATH%.pub}"
KUBECONFIG_PATH="${HOME}/.kube/config"

# Pod and service ranges must be disjoint. A /16 is aligned on the second octet,
# so 172.16.20.0/16 and 172.16.30.0/16 are both 172.16.0.0/16 and leave no PodCIDR.
validate_cluster_cidrs() {
  local result
  result=$(python3 - "$POD_CIDR" "$SERVICE_CIDR" <<'PY'
import ipaddress, sys
pod = ipaddress.ip_network(sys.argv[1], strict=False)
svc = ipaddress.ip_network(sys.argv[2], strict=False)
if pod.overlaps(svc):
    print(f"overlap {pod} {svc}")
    sys.exit(0)
print(f"ok {pod} {svc}")
PY
) || die "Could not parse POD_CIDR or SERVICE_CIDR."
  if [[ "$result" == overlap* ]]; then
    err "POD_CIDR (${POD_CIDR}) and SERVICE_CIDR (${SERVICE_CIDR}) are the same network (${result#overlap })."
    err "A /16 ignores the third octet: 172.16.20.0/16 and 172.16.30.0/16 are both 172.16.0.0/16."
    die "Use disjoint ranges, for example POD_CIDR=172.20.0.0/16 and SERVICE_CIDR=172.16.0.0/16."
  fi
  local pod_net svc_net
  pod_net=$(awk '{print $2}' <<< "$result")
  svc_net=$(awk '{print $3}' <<< "$result")
  if [[ "$pod_net" != "$POD_CIDR" ]]; then
    warn "POD_CIDR ${POD_CIDR} is ${pod_net}. Using ${pod_net}."
    POD_CIDR="$pod_net"
  fi
  if [[ "$svc_net" != "$SERVICE_CIDR" ]]; then
    warn "SERVICE_CIDR ${SERVICE_CIDR} is ${svc_net}. Using ${svc_net}."
    SERVICE_CIDR="$svc_net"
  fi
}
validate_cluster_cidrs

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
  # Basic Auth
  if [[ -z "${PC_PASSWORD:-}" ]]; then
    read -r -s -p "Enter Prism Central password for ${PC_USERNAME}: " PC_PASSWORD
    echo ""
  fi
  [[ -n "$PC_PASSWORD" ]] || die "PC_PASSWORD is required when PC_AUTH_METHOD=basic"
  info "Using Basic Auth authentication (user: $PC_USERNAME)"
fi

# Debug: confirm password is loaded (length only, never the value)
if [[ "$PC_AUTH_METHOD" == "basic" ]]; then
  info "PC_PASSWORD loaded: ${#PC_PASSWORD} characters"
fi

# ---------------------------------------------------------------------------
# API helpers — Prism Central v4 (Basic Auth or API key)
# ---------------------------------------------------------------------------
# Mutating calls return HTTP 202 plus a task extId. API_LAST_CODE and
# API_LAST_ETAG are set for the most recent call. NTNX_IF_MATCH, when set,
# is sent once as the If-Match header and then cleared.
# Credentials are never written to the log.

API_LAST_CODE=""
API_LAST_ETAG=""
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
  API_LAST_ETAG=$(awk 'BEGIN{IGNORECASE=1} /^etag:/ {gsub(/\r/,""); sub(/^[^:]+:[ \t]*/,""); print; exit}' "$hdr_file")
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

api_call_raw() { api_call "$@"; }
api_call_debug() { api_call "$@"; }

task_id_from() {
  jq -r '.data.extId // .extId // empty'
}

# Poll a v4 task until it succeeds or fails. Progress is written to stderr.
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

# Return the image extId for an exact name, or empty if it does not exist.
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

# Resolve STORAGE_CONTAINER_NAME to containerExtId on the selected AHV cluster.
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

# ---------------------------------------------------------------------------
# Discover AHV resources
# ---------------------------------------------------------------------------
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
  else
    warn "Ubuntu image '$UBUNTU_IMAGE_NAME' not found in PC Image Service."
    [[ -n "${UBUNTU_IMAGE_URL:-}" ]] || die "Set UBUNTU_IMAGE_URL. Prism Central downloads that URL itself."
    allow_insecure=false
    [[ "$UBUNTU_IMAGE_URL" == http://* ]] && allow_insecure=true
    step "Registering image from ${UBUNTU_IMAGE_URL}"
    info "Prism Central downloads this URL onto cluster ${CLUSTER_NAME_AHV}."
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
    task_id=$(printf '%s\n' "$img_resp" | task_id_from)
    wait_for_task "$task_id" "Ubuntu image registration" 1800 || \
      die "Ubuntu image registration failed. Prism Central must be able to download ${UBUNTU_IMAGE_URL}."
    image_uuid=$(image_ext_id_by_name "$UBUNTU_IMAGE_NAME") || die "Failed to query Prism Central images."
    [[ -n "$image_uuid" ]] || die "Image task succeeded but '${UBUNTU_IMAGE_NAME}' was not found."
    IMAGE_UUID="$image_uuid"
    ok "Ubuntu image registered ($IMAGE_UUID)."
  fi
}

# ---------------------------------------------------------------------------
# Cloud-init user-data generator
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

# ---------------------------------------------------------------------------
# VM creation payload generator
# ---------------------------------------------------------------------------
generate_vm_payload() {
  local vm_name="$1" vcpu="$2" mem_mb="$3" disk_gb="$4" static_ip="$5" image_uuid="$6"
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
    --arg desc "Kubernetes node - ${vm_name}" \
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

# Check if VM exists by name. Prints the extId, or nothing when absent.
vm_exists() {
  local name="$1" filter
  filter=$(printf "name eq '%s'" "$name" | jq -sRr @uri)
  VM_EXISTS_NAME="$name"
  VM_EXISTS_UUID=""
  NTNX_PAGE_VISITOR=vm_exists_page
  ntnx_foreach_page "/vmm/v4.0/ahv/config/vms" "\$filter=${filter}" || return 1
  printf '%s\n' "$VM_EXISTS_UUID"
}

# Power on a VM that was created in the OFF state. Requires a fresh ETag.
power_on_vm() {
  local vm_uuid="$1" vm_name="$2" resp task_id
  NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}" >/dev/null || \
    die "Failed to read VM '$vm_name' before power on."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  # v4 power-on rejects a request body.
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/\$actions/power-on") || \
    die "Failed to power on VM '$vm_name'."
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
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Power off ${vm_name}" 600 || die "Failed to power off VM '$vm_name'."
}

# Stage cloud-init while the VM is powered off. Prism applies it on the next power-on.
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
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Cloud-init for ${vm_name}" 300 || \
    die "Failed to stage cloud-init on '$vm_name'."
}

# Drop an AHV DHCP lease so the guest address comes from cloud-init.
release_assigned_ip() {
  local vm_uuid="$1" vm_name="$2"
  local body nic_id current_ip resp task_id
  body=$(NTNX_API_QUIET=1 api_call GET "/vmm/v4.0/ahv/config/vms/${vm_uuid}") || return 1
  nic_id=$(printf '%s\n' "$body" | jq -r '.data.nics[0].extId // empty')
  current_ip=$(printf '%s\n' "$body" | jq -r '.data.nics[0].nicNetworkInfo.ipv4Config.ipAddress.value // empty')
  if [[ -z "$nic_id" || -z "$current_ip" || "$current_ip" == "null" ]]; then
    return 0
  fi
  info "Releasing AHV address ${current_ip} on ${vm_name}..."
  [[ -n "${API_LAST_ETAG:-}" ]] || die "Prism Central did not return an ETag for VM '$vm_name'."
  NTNX_IF_MATCH="$API_LAST_ETAG"
  resp=$(api_call POST "/vmm/v4.0/ahv/config/vms/${vm_uuid}/nics/${nic_id}/\$actions/release-ip") || \
    die "Failed to release ${current_ip} on '$vm_name'."
  task_id=$(printf '%s\n' "$resp" | task_id_from)
  wait_for_task "$task_id" "Release IP on ${vm_name}" 300 || \
    die "Failed to release ${current_ip} on '$vm_name'."
}

# Apply static IP and SSH key before the guest boots. Existing VMs that
# received an AHV DHCP address are powered off, released, and customized.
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

  # No AHV address and already on: cloud-init was staged before this boot.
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

# An existing cluster has its API address fixed in the certificates.
# Stop before creating extra control-plane VMs when that address is not the VIP.
refuse_ha_on_existing_endpoint() {
  local existing server
  [[ "$CONTROL_PLANE_COUNT" -gt 1 ]] || return 0
  existing=$(vm_exists "$NODE_MASTER_NAME") || die "Failed to query existing VMs."
  [[ -n "$existing" ]] || return 0
  if ! ssh_node "$NODE_MASTER_IP" "sudo test -f /etc/kubernetes/admin.conf"; then
    return 0
  fi
  server=$(api_server_endpoint "$NODE_MASTER_IP" | tr -d '\r')
  [[ "$server" == "https://${CONTROL_PLANE_ENDPOINT}:6443" ]] || \
    die "This cluster API is ${server:-unknown}. CONTROL_PLANE_COUNT=${CONTROL_PLANE_COUNT} needs https://${CONTROL_PLANE_ENDPOINT}:6443. Delete the cluster and create it again to enable HA."
}

# ---------------------------------------------------------------------------
# Provision VMs
# ---------------------------------------------------------------------------
provision_vms() {
  local vm_defs=() i
  refuse_ha_on_existing_endpoint
  for i in "${!CP_NAMES[@]}"; do
    vm_defs+=("${CP_NAMES[$i]}|${MASTER_VCPU}|${MASTER_MEM_MB}|${MASTER_DISK_GB}|${CP_IPS[$i]}")
  done
  vm_defs+=(
    "${NODE_WORKER1_NAME}|${WORKER1_VCPU}|${WORKER1_MEM_MB}|${WORKER1_DISK_GB}|${NODE_WORKER1_IP}"
    "${NODE_WORKER2_NAME}|${WORKER2_VCPU}|${WORKER2_MEM_MB}|${WORKER2_DISK_GB}|${NODE_WORKER2_IP}"
  )
  save_extra_control_planes pending

  for def in "${vm_defs[@]}"; do
    IFS='|' read -r vm_name vcpu mem_mb disk_gb static_ip <<< "$def"

    step "Checking if VM '$vm_name' already exists..."
    local existing_uuid
    existing_uuid=$(vm_exists "$vm_name") || die "Failed to query existing VMs."

    if [[ -n "$existing_uuid" ]]; then
      ok "VM '$vm_name' already exists ($existing_uuid) — skipping creation."
      apply_cloud_init "$existing_uuid" "$vm_name" "$static_ip"
      ok "VM '$vm_name' ($existing_uuid) is ON."
      continue
    fi

    step "Creating VM '$vm_name' (vCPU=$vcpu, RAM=${mem_mb}MB, Disk=${disk_gb}GB, IP=$static_ip)..."
    local payload_file create_resp task_id vm_uuid
    payload_file=$(mktemp /tmp/vm-payload.XXXXXX.json)
    generate_vm_payload "$vm_name" "$vcpu" "$mem_mb" "$disk_gb" "$static_ip" "$IMAGE_UUID" > "$payload_file"

    create_resp=$(api_call POST "/vmm/v4.0/ahv/config/vms" "$payload_file") || \
      die "Failed to create VM '$vm_name'."
    rm -f "$payload_file"

    task_id=$(printf '%s\n' "$create_resp" | task_id_from)
    wait_for_task "$task_id" "Create VM ${vm_name}" 900 || die "Failed to create VM '$vm_name'."

    vm_uuid=$(vm_exists "$vm_name") || die "Failed to query VM '$vm_name' after create."
    if [[ -z "$vm_uuid" ]]; then
      die "Could not determine UUID for VM '$vm_name'."
    fi

    echo "${vm_name}:${vm_uuid}" >> /tmp/created-vms.list
    apply_cloud_init "$vm_uuid" "$vm_name" "$static_ip"
    ok "VM '$vm_name' ($vm_uuid) is ON."
  done

  # Wait for SSH on each node IP
  step "Waiting for SSH to be reachable on each node..."
  for def in "${vm_defs[@]}"; do
    IFS='|' read -r vm_name _ _ _ static_ip <<< "$def"
    info "SSH reachability check for $vm_name ($static_ip)..."
    poll_until "SSH on $static_ip:22" 300 5 \
      bash -c 'ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 '"$OS_USER"'@'"$static_ip"' true 2>/dev/null'
    ok "$vm_name ($static_ip) is reachable via SSH."
  done
}

# Refuse to swap the CRI under a kubelet that has already joined.
assert_node_runtime() {
  local target_ip="$1" target_role="$2" joined endpoint
  joined=$(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$OS_USER@$target_ip" \
    "if sudo test -f /etc/kubernetes/kubelet.conf || sudo test -f /etc/kubernetes/admin.conf; then echo yes; fi" \
    2>/dev/null || true)
  [[ "$joined" == "yes" ]] || return 0

  endpoint=$(ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$OS_USER@$target_ip" "sudo bash -s" 2>/dev/null <<'EOF'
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
)
  [[ -n "$endpoint" ]] || return 0
  case "$CONTAINER_RUNTIME" in
    crio) [[ "$endpoint" == *crio* ]] || \
      die "$target_role is already using ${endpoint}. Delete the cluster before setting CONTAINER_RUNTIME=crio." ;;
    containerd) [[ "$endpoint" == *containerd* ]] || \
      die "$target_role is already using ${endpoint}. Delete the cluster before setting CONTAINER_RUNTIME=containerd." ;;
  esac
}

# ---------------------------------------------------------------------------
# Install Kubernetes components on a node
# ---------------------------------------------------------------------------
install_k8s_components() {
  local target_ip="$1" target_role="$2"

  step "Installing ${CONTAINER_RUNTIME} and Kubernetes components on $target_role ($target_ip)..."
  assert_node_runtime "$target_ip" "$target_role"

  # Derive major.minor (e.g. 1.37) for the apt repo URL path.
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
  gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-release.key
  rm -f /tmp/k8s-release.key
  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] ${K8S_REPO_URL} /" > /etc/apt/sources.list.d/kubernetes.list
  apt-get update -y
  apt-get install -y kubelet=${K8S_VERSION}-1.1 kubeadm=${K8S_VERSION}-1.1 kubectl=${K8S_VERSION}-1.1 || \
    apt-get install -y kubelet kubeadm kubectl
  apt-mark hold kubelet kubeadm kubectl
fi

systemctl enable --now kubelet
ok_done=1
EOF
)

  printf '%s\n' "$script" | ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$OS_USER@$target_ip" "sudo bash -s" || \
    die "Failed to install Kubernetes components on $target_role ($target_ip)."
  ok "Kubernetes components installed on $target_role."
}

# ---------------------------------------------------------------------------
# Preflight: check Kubernetes version availability in apt repo
# ---------------------------------------------------------------------------
check_k8s_version_availability() {
  local K8S_MAJOR_MINOR
  K8S_MAJOR_MINOR=$(echo "$K8S_VERSION" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
  local K8S_REPO_URL="https://pkgs.k8s.io/core:/stable:/v${K8S_MAJOR_MINOR}/deb"

  step "Preflight: checking Kubernetes v${K8S_VERSION} availability..."
  info "Repository: ${K8S_REPO_URL}"

  if ! curl -fsSL --max-time 30 "${K8S_REPO_URL}/Release.key" -o /tmp/k8s-release.key 2>/dev/null; then
    err "Kubernetes apt repository not reachable: ${K8S_REPO_URL}"
    err "Kubernetes v${K8S_VERSION} may not be released yet, or the version is incorrect."
    err "Available versions: https://pkgs.k8s.io/"
    err "Edit K8S_VERSION in config.env to a released version (e.g. 1.36.x) and re-run."
    rm -f /tmp/k8s-release.key
    die "Preflight failed: Kubernetes version unavailable."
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

  # Also check that the exact patch version exists in the Packages list
  info "Verifying package v${K8S_VERSION}-1.1 exists in repository..."
  apt-get update -y >/dev/null 2>&1 || true
  if apt-cache policy kubectl 2>/dev/null | grep -q "${K8S_VERSION}-1.1"; then
    ok "Kubernetes v${K8S_VERSION} is available in the apt repository."
  else
    warn "Exact patch version v${K8S_VERSION}-1.1 not found in apt cache."
    warn "The script will attempt to install it and fall back to the latest available version."
  fi
}

# ---------------------------------------------------------------------------
# kube-vip and the first control plane
# ---------------------------------------------------------------------------
ssh_node() {
  local ip="$1"
  shift
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 -o LogLevel=ERROR -n "$OS_USER@$ip" "$@"
}

node_default_interface() {
  local ip="$1" iface
  iface=$(ssh_node "$ip" "ip -4 route show default | awk 'NR==1 {print \$5}'" || true)
  iface="${iface//$'\r'/}"
  [[ -n "$iface" ]] || die "Could not find the default network interface on ${ip}."
  printf '%s\n' "$iface"
}

pull_kube_vip_image() {
  local ip="$1"
  step "Pulling kube-vip ${KUBE_VIP_VERSION} on ${ip}..."
  if [[ "$CONTAINER_RUNTIME" == "crio" ]]; then
    ssh_node "$ip" "sudo crictl pull ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION}" || \
      die "Could not pull ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION} on ${ip}."
  else
    ssh_node "$ip" "sudo ctr -n k8s.io images pull ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION}" || \
      die "Could not pull ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION} on ${ip}."
  fi
}

install_kube_vip_manifest() {
  local ip="$1" name="$2" kubeconfig_path="$3" iface manifest
  [[ "$CONTROL_PLANE_COUNT" -gt 1 ]] || return 0
  if ssh_node "$ip" "sudo grep -q 'value: \"${CONTROL_PLANE_VIP}\"' /etc/kubernetes/manifests/kube-vip.yaml"; then
    ok "kube-vip on ${name} already announces ${CONTROL_PLANE_VIP}."
    return 0
  fi
  if ssh_node "$ip" "sudo test -f /etc/kubernetes/manifests/kube-vip.yaml"; then
    die "kube-vip on ${name} is configured for a different address than ${CONTROL_PLANE_VIP}."
  fi
  pull_kube_vip_image "$ip"
  iface=$(node_default_interface "$ip")
  manifest=$(cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: kube-vip
  namespace: kube-system
spec:
  containers:
  - name: kube-vip
    image: ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION}
    imagePullPolicy: IfNotPresent
    args:
    - manager
    env:
    - name: vip_arp
      value: "true"
    - name: port
      value: "6443"
    - name: vip_interface
      value: "${iface}"
    - name: vip_subnet
      value: "32"
    - name: cp_enable
      value: "true"
    - name: cp_namespace
      value: kube-system
    - name: vip_ddns
      value: "false"
    - name: svc_enable
      value: "false"
    - name: vip_leaderelection
      value: "true"
    - name: vip_leaseduration
      value: "5"
    - name: vip_renewdeadline
      value: "3"
    - name: vip_retryperiod
      value: "1"
    - name: address
      value: "${CONTROL_PLANE_VIP}"
    securityContext:
      capabilities:
        add:
        - NET_ADMIN
        - NET_RAW
        - SYS_TIME
    volumeMounts:
    - mountPath: /etc/kubernetes/admin.conf
      name: kubeconfig
  hostAliases:
  - hostnames:
    - kubernetes
    ip: 127.0.0.1
  hostNetwork: true
  volumes:
  - name: kubeconfig
    hostPath:
      path: ${kubeconfig_path}
      type: File
EOF
)
  printf '%s\n' "$manifest" | ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 -o LogLevel=ERROR "$OS_USER@$ip" \
    "sudo mkdir -p /etc/kubernetes/manifests && sudo tee /etc/kubernetes/manifests/kube-vip.yaml >/dev/null" || \
    die "Failed to install the kube-vip manifest on ${name}."
  ok "kube-vip manifest installed on ${name} (${iface}, ${CONTROL_PLANE_VIP})."
}

wait_for_api() {
  poll_until "Kubernetes API https://${CONTROL_PLANE_ENDPOINT}:6443/healthz" 300 5 \
    curl -kfsS --max-time 5 "https://${CONTROL_PLANE_ENDPOINT}:6443/healthz" || \
    die "The API did not answer on https://${CONTROL_PLANE_ENDPOINT}:6443. On AHV the subnet must allow the guest to announce ${CONTROL_PLANE_VIP} with ARP."
}

api_server_endpoint() {
  local ip="$1"
  ssh_node "$ip" "sudo awk '/^[[:space:]]*server:/ {print \$2; exit}' /etc/kubernetes/admin.conf"
}

bootstrap_master() {
  local endpoint="${CONTROL_PLANE_ENDPOINT}"
  step "Initialising Kubernetes control plane on ${NODE_MASTER_NAME} (${NODE_MASTER_IP}), endpoint ${endpoint}:6443..."

  if ssh_node "$NODE_MASTER_IP" "sudo test -f /etc/kubernetes/admin.conf"; then
    ok "Control plane already initialised — skipping kubeadm init."
    if [[ "$CONTROL_PLANE_COUNT" -gt 1 ]]; then
      local server
      server=$(api_server_endpoint "$NODE_MASTER_IP")
      [[ "$server" == "https://${endpoint}:6443" ]] || \
        die "This cluster API is ${server:-unknown}. CONTROL_PLANE_COUNT=${CONTROL_PLANE_COUNT} needs https://${endpoint}:6443. Delete the cluster and create it again to enable HA."
      install_kube_vip_manifest "$NODE_MASTER_IP" "$NODE_MASTER_NAME" "/etc/kubernetes/super-admin.conf"
      wait_for_api
    fi
  else
    if [[ "$CONTROL_PLANE_COUNT" -gt 1 ]]; then
      # super-admin.conf does not exist yet. hostPath type File waits until kubeadm creates it.
      # Kubernetes 1.29+ does not make admin.conf usable during init.
      install_kube_vip_manifest "$NODE_MASTER_IP" "$NODE_MASTER_NAME" "/etc/kubernetes/super-admin.conf"
    fi
    local init_script
    init_script=$(cat <<EOF
set -e
sudo kubeadm init \
  --pod-network-cidr=${POD_CIDR} \
  --service-cidr=${SERVICE_CIDR} \
  --control-plane-endpoint=${endpoint}:6443 \
  --cri-socket ${CRI_SOCKET} \
  --upload-certs \
  --ignore-preflight-errors=all
EOF
)
    printf '%s\n' "$init_script" | ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=10 -o LogLevel=ERROR "$OS_USER@$NODE_MASTER_IP" "sudo bash -s" || {
      if [[ "$CONTROL_PLANE_COUNT" -gt 1 ]]; then
        die "kubeadm init failed on ${NODE_MASTER_NAME}. kube-vip must announce ${CONTROL_PLANE_ENDPOINT} before init can finish."
      fi
      die "kubeadm init failed on ${NODE_MASTER_NAME}."
    }
    if [[ "$CONTROL_PLANE_COUNT" -gt 1 ]]; then
      wait_for_api
    fi
  fi

  step "Retrieving admin.conf from ${NODE_MASTER_NAME}..."
  mkdir -p "$HOME/.kube"
  ssh_node "$NODE_MASTER_IP" "sudo cat /etc/kubernetes/admin.conf" > "$KUBECONFIG_PATH"
  chmod 600 "$KUBECONFIG_PATH"
  ok "Kubeconfig saved to $KUBECONFIG_PATH"

  step "Extracting kubeadm join token and CA cert hash..."
  JOIN_CMD=$(ssh_node "$NODE_MASTER_IP" "sudo kubeadm token create --print-join-command" | tr -d '\r' | tail -n 1 || true)
  CA_HASH=$(ssh_node "$NODE_MASTER_IP" "openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl rsa -pubin -outform der 2>/dev/null | openssl dgst -sha256 -hex | sed 's/^.* //'" || true)

  if [[ -z "$JOIN_CMD" || -z "$CA_HASH" ]]; then
    die "Could not extract join credentials from ${NODE_MASTER_NAME}."
  fi
  [[ "$JOIN_CMD" == kubeadm\ join\ ${endpoint}:6443* ]] || \
    die "Join command does not target ${endpoint}:6443 (${JOIN_CMD})."
  ok "Control plane initialised. Join command captured."
}

fetch_certificate_key() {
  local key
  key=$(ssh_node "$NODE_MASTER_IP" "sudo kubeadm init phase upload-certs --upload-certs" | tr -d '\r' | grep -E '^[a-f0-9]{64}$' | tail -n 1 || true)
  [[ -n "$key" ]] || die "Could not upload control-plane certificates from ${NODE_MASTER_NAME}."
  printf '%s\n' "$key"
}

join_extra_control_planes() {
  local i name ip cert_key="" join_script
  if [[ "$CONTROL_PLANE_COUNT" -eq 1 ]]; then
    ok "Single control plane. No additional masters to join."
    return 0
  fi
  for i in "${!CP_NAMES[@]}"; do
    [[ "$i" -eq 0 ]] && continue
    name="${CP_NAMES[$i]}"
    ip="${CP_IPS[$i]}"
    if ssh_node "$ip" "sudo test -f /etc/kubernetes/admin.conf"; then
      ok "Control plane ${name} is already joined."
      install_kube_vip_manifest "$ip" "$name" "/etc/kubernetes/admin.conf"
      control_plane_inventory_upsert "$name" "$ip" joined
      continue
    fi
    if ssh_node "$ip" "sudo test -f /etc/kubernetes/kubelet.conf"; then
      die "${name} has joined as a worker. Delete that VM before using it as a control plane."
    fi
    if [[ -z "$cert_key" ]]; then
      step "Uploading control-plane certificates..."
      cert_key=$(fetch_certificate_key)
    fi
    step "Joining control plane ${name} (${ip})..."
    join_script=$(cat <<EOF
set -e
sudo ${JOIN_CMD} --control-plane --certificate-key ${cert_key} --cri-socket ${CRI_SOCKET} --ignore-preflight-errors=all
EOF
)
    printf '%s\n' "$join_script" | ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=10 -o LogLevel=ERROR "$OS_USER@$ip" "sudo bash -s" || \
      die "Failed to join control plane ${name} (${ip})."
    install_kube_vip_manifest "$ip" "$name" "/etc/kubernetes/admin.conf"
    control_plane_inventory_upsert "$name" "$ip" joined
    ok "Control plane ${name} (${ip}) joined."
  done
  wait_for_api
}

# ---------------------------------------------------------------------------
# Join workers
# ---------------------------------------------------------------------------
join_workers() {
  local worker_defs=(
    "${NODE_WORKER1_NAME}|${NODE_WORKER1_IP}"
    "${NODE_WORKER2_NAME}|${NODE_WORKER2_IP}"
  )

  for def in "${worker_defs[@]}"; do
    IFS='|' read -r worker_name worker_ip <<< "$def"
    step "Joining worker $worker_name ($worker_ip) to cluster..."
    if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        "$OS_USER@$worker_ip" "sudo test -f /etc/kubernetes/kubelet.conf"; then
      ok "Worker $worker_name ($worker_ip) is already joined — skipping."
      continue
    fi

    local join_script
    join_script=$(cat <<EOF
set -e
sudo ${JOIN_CMD} --cri-socket ${CRI_SOCKET} --ignore-preflight-errors=all
EOF
)

    printf '%s\n' "$join_script" | ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      "$OS_USER@$worker_ip" "sudo bash -s" || \
      die "Failed to join worker $worker_name ($worker_ip)."

    ok "Worker $worker_name ($worker_ip) joined the cluster."
  done
}

# ---------------------------------------------------------------------------
# Node PodCIDR
# kube-controller-manager refuses to allocate when the pod range is inside the
# service range. Cilium (ipam.mode=kubernetes) then stays unready and CoreDNS
# stays Pending. Repair the static pod if this cluster was initialised that way.
# ---------------------------------------------------------------------------
nodes_have_pod_cidrs() {
  local missing
  missing=$(kubectl get nodes -o json 2>/dev/null | jq -r '[.items[] | select((.spec.podCIDR // "") == "")] | length')
  [[ "${missing:-1}" == "0" ]]
}

ensure_node_pod_cidrs() {
  export KUBECONFIG="$KUBECONFIG_PATH"
  if nodes_have_pod_cidrs; then
    ok "Every node has a PodCIDR."
    return 0
  fi

  warn "Nodes have no PodCIDR. Updating kube-controller-manager --cluster-cidr to ${POD_CIDR}."
  local patch_script cp_ip cp_name i
  patch_script=$(cat <<EOF
set -euo pipefail
sudo python3 - <<'PY'
import re
path = "/etc/kubernetes/manifests/kube-controller-manager.yaml"
cidr = "${POD_CIDR}"
text = open(path).read()
new, n = re.subn(r"(--cluster-cidr=)\S+", r"\g<1>" + cidr, text)
if n != 1:
    raise SystemExit(f"expected one --cluster-cidr flag, found {n}")
if new != text:
    open(path, "w").write(new)
    print("updated")
else:
    print("unchanged")
PY
EOF
)
  for i in "${!CP_IPS[@]}"; do
    cp_ip="${CP_IPS[$i]}"
    cp_name="${CP_NAMES[$i]}"
    printf '%s\n' "$patch_script" | ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      "$OS_USER@${cp_ip}" "bash -s" || \
      die "Failed to update kube-controller-manager cluster CIDR on ${cp_name}."
  done

  poll_until "node PodCIDRs allocated" 180 5 nodes_have_pod_cidrs || \
    die "Nodes still have no PodCIDR. Check kube-controller-manager logs."
}

cilium_agents_ready() {
  kubectl -n kube-system get pods -l k8s-app=cilium --no-headers 2>/dev/null | awk '
    BEGIN { total=0; ok=0 }
    NF >= 3 {
      total++
      split($2, ready, "/")
      if ($3 == "Running" && ready[1] == ready[2] && ready[1]+0 > 0) ok++
    }
    END { exit !(total > 0 && ok == total) }
  '
}

# ---------------------------------------------------------------------------
# Install Cilium via Helm
# ---------------------------------------------------------------------------
install_cilium() {
  step "Installing Cilium CNI via Helm (mode: $CNI_MODE)..."

  export KUBECONFIG="$KUBECONFIG_PATH"
  ensure_node_pod_cidrs

  helm repo add cilium "$CILIUM_HELM_REPO" 2>/dev/null || true
  helm repo update >/dev/null 2>&1 || true

  # Cilium 1.16 stores Hubble metrics as an object. The old string form is rejected.
  local cilium_values=(
    --set ipam.mode=kubernetes
    --set hubble.enabled=true
    --set-json 'hubble.metrics.enabled=["dns:query","drop","tcp","flow","icmp","http"]'
  )

  if [[ "$CNI_MODE" == "cilium-ebpf" ]]; then
    info "Installing Cilium in eBPF mode (without kube-proxy)..."
    cilium_values+=(--set kubeProxyReplacement=true)
  else
    info "Installing Cilium with kube-proxy (standard mode)..."
    cilium_values+=(--set kubeProxyReplacement=false)
  fi

  helm upgrade --install cilium cilium/cilium \
    --namespace kube-system \
    --create-namespace \
    --version "$CILIUM_HELM_VERSION" \
    "${cilium_values[@]}" || \
    die "Helm install of Cilium failed."

  # Wait until every Cilium agent container is Ready, not merely phase=Running.
  step "Waiting for Cilium pods to be ready..."
  poll_until "Cilium pods running" 300 10 cilium_agents_ready || \
    die "Cilium agents did not become Ready."

  ok "Cilium installed ($CNI_MODE)."
}

# ---------------------------------------------------------------------------
# Install Metrics Server
# ---------------------------------------------------------------------------
install_metrics_server() {
  step "Installing Metrics Server via Helm..."

  export KUBECONFIG="$KUBECONFIG_PATH"

  helm repo add metrics-server "$METRICS_SERVER_HELM_REPO" 2>/dev/null || true
  helm repo update >/dev/null 2>&1 || true

  helm upgrade --install metrics-server "$METRICS_SERVER_HELM_CHART" \
    --namespace kube-system \
    --create-namespace \
    --version "$METRICS_SERVER_HELM_VERSION" \
    --set-json 'args=["--kubelet-insecure-tls","--kubelet-preferred-address-types=InternalIP"]' || \
    die "Helm install of Metrics Server failed."

  poll_until "Metrics Server deployment ready" 180 10 \
    kubectl -n kube-system rollout status deployment/metrics-server --timeout=15s

  ok "Metrics Server installed."
}

# ---------------------------------------------------------------------------
# Verify cluster
# ---------------------------------------------------------------------------
verify_cluster() {
  step "Verifying cluster..."
  export KUBECONFIG="$KUBECONFIG_PATH"

  echo ""
  echo "============================================================"
  echo "  KUBERNETES CLUSTER STATUS"
  echo "============================================================"
  kubectl get nodes -o wide || true
  echo ""
  kubectl top nodes 2>/dev/null || warn "metrics-server not yet reporting (wait ~60s)"
  echo ""
  kubectl get pods -n kube-system || true
  echo "============================================================"

  ok "Cluster verification complete."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  local i
  echo "============================================================"
  echo "  Nutanix AHV Kubernetes Cluster Creation"
  echo "============================================================"
  echo "Cluster name : $CLUSTER_NAME"
  echo "K8s version  : $K8S_VERSION"
  echo "Runtime      : $CONTAINER_RUNTIME"
  echo "CNI mode     : $CNI_MODE"
  echo "Pod CIDR     : $POD_CIDR"
  echo "Service CIDR : $SERVICE_CIDR"
  echo "Storage      : $STORAGE_CONTAINER_NAME"
  echo "API endpoint : https://${CONTROL_PLANE_ENDPOINT}:6443"
  echo "Control planes (${CONTROL_PLANE_COUNT}):"
  for i in "${!CP_NAMES[@]}"; do
    echo "  ${CP_NAMES[$i]} (${CP_IPS[$i]})"
  done
  echo "Worker 1     : $NODE_WORKER1_NAME ($NODE_WORKER1_IP)"
  echo "Worker 2     : $NODE_WORKER2_NAME ($NODE_WORKER2_IP)"
  echo "============================================================"

  stage 0 9 "Loading configuration"
  ok "Configuration loaded from $CONFIG_FILE"

  stage 1 9 "Authenticating to Prism Central v4 API"
  api_auth

  check_k8s_version_availability

  stage 2 9 "Discovering AHV cluster, subnet, and Ubuntu image"
  discover_resources

  stage 3 9 "Provisioning control-plane and worker VMs"
  : > /tmp/created-vms.list
  provision_vms

  stage 4 9 "Bootstrapping the first control plane"
  install_k8s_components "$NODE_MASTER_IP" "$NODE_MASTER_NAME"
  bootstrap_master

  stage 5 9 "Joining additional control planes"
  for i in "${!CP_NAMES[@]}"; do
    [[ "$i" -eq 0 ]] && continue
    install_k8s_components "${CP_IPS[$i]}" "${CP_NAMES[$i]}"
  done
  join_extra_control_planes

  stage 6 9 "Joining worker nodes to the cluster"
  install_k8s_components "$NODE_WORKER1_IP" "worker-1"
  install_k8s_components "$NODE_WORKER2_IP" "worker-2"
  join_workers

  stage 7 9 "Installing CNI (Cilium) via Helm"
  install_cilium

  stage 8 9 "Installing Metrics Server & verifying"
  install_metrics_server
  verify_cluster

  echo ""
  echo "============================================================"
  echo "  CLUSTER CREATION COMPLETE"
  echo "============================================================"
  echo "Kubeconfig : $KUBECONFIG_PATH"
  echo "API        : https://${CONTROL_PLANE_ENDPOINT}:6443"
  echo "To access  : export KUBECONFIG=$KUBECONFIG_PATH"
  echo "             kubectl get nodes"
  echo "============================================================"
}

main "$@"