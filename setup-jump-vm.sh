#!/usr/bin/env bash
###############################################################################
# setup-jump-vm.sh
#
# Prepares the Ubuntu jump VM with all tools needed to run the Nutanix AHV
# Kubernetes cluster automation and to access the cluster via kubectl.
#
# Idempotent: safe to re-run.
#
# Stages:
#   1/5 System packages
#   2/5 kubectl, k9s, and Helm
#   3/5 SSH key
#   4/5 Config & known_hosts cleanup
#   5/5 Connectivity check
###############################################################################
set -euo pipefail

# ---------------------------------------------------------------------------
# Colours & helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Colour

info()  { printf '%b[INFO] %b%s%b\n' "$BLUE" "$NC" "$*" ; }
ok()    { printf '%b[OK]   %b%s%b\n' "$GREEN" "$NC" "$*" ; }
warn()  { printf '%b[WARN] %b%s%b\n' "$YELLOW" "$NC" "$*" ; }
err()   { printf '%b[ERR]  %b%s%b\n' "$RED" "$NC" "$*" >&2 ; }
die()   { err "$*"; exit 1; }

stage() {
  printf '\n%b=== STAGE %s/%s: %s ===%b\n' "$BLUE" "$1" "$2" "$3" "$NC"
}

require_root_or_sudo() {
  if [[ "$EUID" -ne 0 ]] && ! command -v sudo &>/dev/null; then
    die "This script must be run as root or with sudo available."
  fi
}

run_as_root() {
  if [[ "$EUID" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

# ---------------------------------------------------------------------------
# Detect config.env location
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.env"

if [[ ! -f "$CONFIG_FILE" ]]; then
  warn "config.env not found at $CONFIG_FILE"
  if [[ -f "${SCRIPT_DIR}/config.env.sample" ]]; then
    warn "Copy config.env.sample to config.env and fill in your values."
    die "Aborting: $CONFIG_FILE is required."
  else
    die "Aborting: neither config.env nor config.env.sample found."
  fi
fi

# shellcheck source=./config.env
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# ---------------------------------------------------------------------------
# Validate required variables
# ---------------------------------------------------------------------------
REQUIRED_VARS=(PC_IP PC_USERNAME SUBNET_NAME UBUNTU_IMAGE_NAME SSH_PUB_KEY_PATH)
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
PC_IP="${PC_IP:-}"

echo "============================================================"
echo "  Nutanix AHV K8s Automation - Jump VM Setup"
echo "============================================================"
echo "Config file : $CONFIG_FILE"
echo "Prism Central: $PC_IP"
echo "OS user     : $OS_USER"
echo "SSH pub key : $SSH_PUB_KEY_PATH"
echo "============================================================"

# ============================================================================
# STAGE 1/5 — System packages
# ============================================================================
stage 1 5 "Installing system packages"
require_root_or_sudo

PACKAGES=(curl wget git jq gnupg ca-certificates sshpass python3-pip \
          apt-transport-https software-properties-common bash-completion)

info "Updating package index..."
run_as_root apt-get update -y

info "Installing packages: ${PACKAGES[*]}"
run_as_root apt-get install -y "${PACKAGES[@]}"

ok "System packages installed."

# ============================================================================
# STAGE 2/5 — kubectl & Helm
# ============================================================================
stage 2 5 "Installing kubectl v${K8S_VERSION}, k9s, and Helm"

# --- kubectl ---
# Derive major.minor (e.g. 1.37) for the apt repo URL path.
# The repo URL uses major.minor only; package versions carry the full patch.
K8S_MAJOR_MINOR=$(echo "$K8S_VERSION" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
K8S_REPO_URL="https://pkgs.k8s.io/core:/stable:/v${K8S_MAJOR_MINOR}/deb"

if command -v kubectl &>/dev/null; then
  INSTALLED_KUBECTL=$(kubectl version --client --short 2>/dev/null | awk '{print $3}' | sed 's/v//' || true)
  info "kubectl already installed: v${INSTALLED_KUBECTL:-unknown}"
else
  info "Installing kubectl v${K8S_VERSION} from Kubernetes apt repository (${K8S_REPO_URL})..."
  run_as_root mkdir -p /etc/apt/keyrings

  # Verify the repo is reachable before adding it
  if ! curl -fsSL --max-time 30 "${K8S_REPO_URL}/Release.key" -o /tmp/k8s-release.key 2>/dev/null; then
    err "Kubernetes apt repository not reachable: ${K8S_REPO_URL}"
    err "Kubernetes v${K8S_VERSION} may not be released yet, or the version is incorrect."
    err "Available versions can be checked at: https://pkgs.k8s.io/"
    err "Edit K8S_VERSION in config.env to a released version (e.g. 1.36.x) and re-run."
    die "Aborting: cannot fetch Kubernetes repository key."
  fi

  run_as_root gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-release.key
  rm -f /tmp/k8s-release.key

  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] ${K8S_REPO_URL} /" \
    | run_as_root tee /etc/apt/sources.list.d/kubernetes.list > /dev/null

  run_as_root apt-get update -y

  # Install the exact patch version requested
  run_as_root apt-get install -y "kubectl=${K8S_VERSION}-1.1" || \
    run_as_root apt-get install -y kubectl

  ok "kubectl installed."
fi

kubectl version --client --short 2>/dev/null || ok "kubectl ready."

# --- kubectl bash completion ---
info "Enabling kubectl bash completion..."
run_as_root bash -c 'kubectl completion bash > /etc/bash_completion.d/kubectl'
KUBECTL_COMPLETION_MARKER="# kubectl completion (nutanix-k8s)"
BASHRC="${HOME}/.bashrc"
touch "$BASHRC"
if grep -qF "$KUBECTL_COMPLETION_MARKER" "$BASHRC"; then
  info "kubectl completion already configured in $BASHRC"
else
  cat >> "$BASHRC" <<'EOF'

# kubectl completion (nutanix-k8s)
if command -v kubectl >/dev/null 2>&1; then
  source <(kubectl completion bash)
  alias k=kubectl
  complete -o default -F __start_kubectl k
fi
EOF
  ok "kubectl completion added to $BASHRC"
fi

# --- k9s ---
if command -v k9s >/dev/null 2>&1; then
  info "k9s already installed: $(k9s version 2>/dev/null | awk '/Version/ {print $2; exit}')"
else
  case "$(uname -m)" in
    x86_64) K9S_ARCH="amd64" ;;
    aarch64|arm64) K9S_ARCH="arm64" ;;
    *) die "Unsupported architecture for k9s: $(uname -m)" ;;
  esac
  info "Installing k9s for Linux ${K9S_ARCH}..."
  K9S_TMP="$(mktemp -d)"
  curl -fL --max-time 120 -o "${K9S_TMP}/k9s.tar.gz" \
    "https://github.com/derailed/k9s/releases/latest/download/k9s_Linux_${K9S_ARCH}.tar.gz"
  tar -xzf "${K9S_TMP}/k9s.tar.gz" -C "$K9S_TMP" k9s
  run_as_root install -m 0755 "${K9S_TMP}/k9s" /usr/local/bin/k9s
  rm -rf "$K9S_TMP"
  ok "k9s installed."
fi
k9s version >/dev/null 2>&1 || ok "k9s ready."
if command -v k9s >/dev/null 2>&1; then
  run_as_root bash -c 'k9s completion bash > /etc/bash_completion.d/k9s'
fi

# --- Helm ---
if command -v helm &>/dev/null; then
  info "Helm already installed: $(helm version --short 2>/dev/null | head -1)"
else
  info "Installing Helm..."
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 \
    | run_as_root bash
  ok "Helm installed."
fi

helm version --short 2>/dev/null || ok "Helm ready."

# ============================================================================
# STAGE 3/5 — SSH key
# ============================================================================
stage 3 5 "SSH key setup"

SSH_PUB_KEY_PATH="${SSH_PUB_KEY_PATH/#\~/$HOME}"
SSH_PRIV_KEY_PATH="${SSH_PUB_KEY_PATH%.pub}"

if [[ -f "$SSH_PUB_KEY_PATH" ]]; then
  ok "SSH public key found: $SSH_PUB_KEY_PATH"
else
  warn "SSH public key not found at: $SSH_PUB_KEY_PATH"
  info "Creating a new Ed25519 SSH key pair..."
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  ssh-keygen -t ed25519 -f "$SSH_PRIV_KEY_PATH" -N "" -C "${OS_USER}@jump-vm"
  ok "SSH key created: $SSH_PUB_KEY_PATH"
fi

# Ensure the private key has correct permissions
if [[ -f "$SSH_PRIV_KEY_PATH" ]]; then
  chmod 600 "$SSH_PRIV_KEY_PATH"
fi

# ============================================================================
# STAGE 4/5 — Config & known_hosts cleanup
# ============================================================================
stage 4 5 "Config file & known_hosts cleanup"

CONFIG_DIR="$HOME/.nutanix-k8s"
mkdir -p "$CONFIG_DIR"

# Copy config.env if not already present in config dir
if [[ ! -f "$CONFIG_DIR/config.env" ]]; then
  cp "$CONFIG_FILE" "$CONFIG_DIR/config.env"
  ok "Copied config.env to $CONFIG_DIR/config.env"
else
  info "config.env already present in $CONFIG_DIR (skipping copy)."
fi

# Clear known_hosts entries for the node IPs so first SSH isn't blocked
info "Clearing known_hosts entries for node IPs..."
KNOWN_HOSTS="$HOME/.ssh/known_hosts"
touch "$KNOWN_HOSTS"
chmod 600 "$KNOWN_HOSTS"

IPS_TO_CLEAR=("${NODE_MASTER_IP:-}" "${NODE_WORKER1_IP:-}" "${NODE_WORKER2_IP:-}")
# shellcheck source=lib/control-planes.sh
source "${SCRIPT_DIR}/lib/control-planes.sh"
if plan_control_planes; then
  for cp_ip in "${CP_IPS[@]}"; do
    IPS_TO_CLEAR+=("$cp_ip")
  done
  if [[ "${CONTROL_PLANE_COUNT:-1}" -gt 1 && -n "${CONTROL_PLANE_VIP:-}" ]]; then
    IPS_TO_CLEAR+=("$CONTROL_PLANE_VIP")
  fi
fi
SCALED_WORKERS_FILE="${HOME}/.nutanix-k8s/scaled-workers"
if [[ -f "$SCALED_WORKERS_FILE" ]]; then
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line//$'\r'/}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS='|' read -r _ scaled_ip _ <<< "$line"
    [[ -n "$scaled_ip" ]] && IPS_TO_CLEAR+=("$scaled_ip")
  done < "$SCALED_WORKERS_FILE"
fi
CLEARED=()
for ip in "${IPS_TO_CLEAR[@]}"; do
  if [[ -n "$ip" ]]; then
    if ssh-keygen -R "$ip" -f "$KNOWN_HOSTS" 2>/dev/null; then
      CLEARED+=("$ip")
    fi
  fi
done

if [[ ${#CLEARED[@]} -gt 0 ]]; then
  ok "Cleared known_hosts for: ${CLEARED[*]}"
else
  info "No known_hosts entries to clear."
fi

# ============================================================================
# STAGE 5/5 — Connectivity check
# ============================================================================
stage 5 5 "Prism Central connectivity check"

info "Testing Prism Central v4 API https://${PC_IP}:9440/api/iam/v4.0/ ..."
if curl -sk --connect-timeout 10 --max-time 15 \
     -o /dev/null -w "%{http_code}" \
     "https://${PC_IP}:9440/api/iam/v4.0/authn/users?limit=1" 2>/dev/null \
   | grep -qE '200|401|403'; then
  ok "Prism Central v4 API is reachable on port 9440."
else
  warn "Could not reach Prism Central v4 API at https://${PC_IP}:9440"
  warn "Verify the PC IP, network, and firewall before running create-k8s-cluster.sh"
fi

echo ""
echo "============================================================"
echo "  Jump VM setup complete."
echo "============================================================"
echo "Next steps:"
echo "  1. Review and fill in $CONFIG_FILE"
echo "  2. Ensure your SSH public key is registered on the Ubuntu cloud"
echo "     image (or it will be injected via cloud-init during VM creation)."
echo "  3. Run: ./create-k8s-cluster.sh"
echo "  4. Add workers later with: ./scale-k8s-workers.sh --count N"
echo ""
echo "Once the cluster is provisioned, access it with:"
echo "  export KUBECONFIG=~/.kube/config"
echo "  kubectl get nodes"
echo "  k9s"
echo "Open a new shell so kubectl and k9s tab completion are loaded."
echo "============================================================"