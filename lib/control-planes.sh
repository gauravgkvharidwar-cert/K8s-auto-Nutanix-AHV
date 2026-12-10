#!/usr/bin/env bash
# Shared control-plane layout for create, scale, delete, and setup.
# Source this after the script has defined die, err, and warn, and after
# config.env has been sourced. Call plan_control_planes once.
#
# Sets:
#   CONTROL_PLANE_COUNT, CONTROL_PLANE_ENDPOINT, CONTROL_PLANE_PREFIX
#   CONTROL_PLANES_FILE, KUBE_VIP_VERSION
#   CP_NAMES[@], CP_IPS[@]
# Index 0 is always the original NODE_MASTER_NAME / NODE_MASTER_IP.
# CONTROL_PLANE_COUNT=1 keeps that single master and does not use a VIP.

plan_fail() {
  if [[ "${CONTROL_PLANE_PLAN_STRICT:-1}" == "1" ]]; then
    die "$*"
  fi
  err "$*"
  return 1
}

control_plane_inventory_upsert() {
  local name="$1" ip="$2" status="$3" tmp found=0 line
  mkdir -p "${HOME}/.nutanix-k8s"
  if [[ ! -f "$CONTROL_PLANES_FILE" ]]; then
    cat > "$CONTROL_PLANES_FILE" <<EOF
# Extra control planes created by create-k8s-cluster.sh
# name|ip|status
# delete-k8s-cluster.sh deletes these VMs with the original master
EOF
  fi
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
  done < "$CONTROL_PLANES_FILE"
  if [[ "$found" -eq 0 ]]; then
    printf '%s|%s|%s\n' "$name" "$ip" "$status" >> "$tmp"
  fi
  mv "$tmp" "$CONTROL_PLANES_FILE"
  chmod 600 "$CONTROL_PLANES_FILE"
}

save_extra_control_planes() {
  local status="$1" i
  [[ "${CONTROL_PLANE_COUNT:-1}" -gt 1 ]] || return 0
  for i in "${!CP_NAMES[@]}"; do
    [[ "$i" -eq 0 ]] && continue
    control_plane_inventory_upsert "${CP_NAMES[$i]}" "${CP_IPS[$i]}" "$status"
  done
}

plan_control_planes() {
  local name next created need ip prefix
  local -a used_ips=() new_ips=()
  CONTROL_PLANE_COUNT="${CONTROL_PLANE_COUNT:-1}"
  CONTROL_PLANE_VIP="${CONTROL_PLANE_VIP:-}"
  CONTROL_PLANE_START_IP="${CONTROL_PLANE_START_IP:-}"
  CONTROL_PLANE_NAME_PREFIX="${CONTROL_PLANE_NAME_PREFIX:-}"
  NET_PREFIX="${NET_PREFIX:-24}"
  KUBE_VIP_VERSION="${KUBE_VIP_VERSION:-v1.3.1}"
  CONTROL_PLANES_FILE="${HOME}/.nutanix-k8s/control-planes"
  CP_NAMES=()
  CP_IPS=()
  CONTROL_PLANE_ENDPOINT=""
  CONTROL_PLANE_PREFIX=""

  [[ "$CONTROL_PLANE_COUNT" =~ ^[0-9]+$ ]] || { plan_fail "CONTROL_PLANE_COUNT must be 1, 3, or 5 (got '${CONTROL_PLANE_COUNT}')." || return 1; }
  case "$CONTROL_PLANE_COUNT" in
    1|3|5) ;;
    *) plan_fail "CONTROL_PLANE_COUNT must be 1, 3, or 5 (got '${CONTROL_PLANE_COUNT}')." || return 1 ;;
  esac
  [[ -n "${NODE_MASTER_NAME:-}" && -n "${NODE_MASTER_IP:-}" ]] || { plan_fail "NODE_MASTER_NAME and NODE_MASTER_IP are required." || return 1; }

  CP_NAMES=("$NODE_MASTER_NAME")
  CP_IPS=("$NODE_MASTER_IP")

  if [[ "$CONTROL_PLANE_COUNT" -eq 1 ]]; then
    CONTROL_PLANE_ENDPOINT="$NODE_MASTER_IP"
    if [[ -n "$CONTROL_PLANE_VIP" ]]; then
      warn "CONTROL_PLANE_VIP is set, but CONTROL_PLANE_COUNT is 1. The API stays on ${NODE_MASTER_IP}."
    fi
    return 0
  fi

  [[ -n "$CONTROL_PLANE_VIP" ]] || { plan_fail "CONTROL_PLANE_VIP is required when CONTROL_PLANE_COUNT is ${CONTROL_PLANE_COUNT}." || return 1; }
  [[ -n "$CONTROL_PLANE_START_IP" ]] || { plan_fail "CONTROL_PLANE_START_IP is required when CONTROL_PLANE_COUNT is ${CONTROL_PLANE_COUNT}." || return 1; }
  [[ -n "${GATEWAY:-}" ]] || { plan_fail "GATEWAY is required when CONTROL_PLANE_COUNT is ${CONTROL_PLANE_COUNT}." || return 1; }
  [[ "$CONTROL_PLANE_VIP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { plan_fail "CONTROL_PLANE_VIP must be an IPv4 address." || return 1; }
  [[ "$CONTROL_PLANE_START_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { plan_fail "CONTROL_PLANE_START_IP must be an IPv4 address." || return 1; }
  [[ "$NET_PREFIX" =~ ^[0-9]+$ && "$NET_PREFIX" -ge 1 && "$NET_PREFIX" -le 32 ]] || { plan_fail "NET_PREFIX must be 1-32." || return 1; }
  command -v python3 >/dev/null 2>&1 || { plan_fail "python3 is required to plan control-plane addresses. Run ./setup-jump-vm.sh first." || return 1; }

  if [[ -n "$CONTROL_PLANE_NAME_PREFIX" ]]; then
    prefix="$CONTROL_PLANE_NAME_PREFIX"
  elif [[ "$NODE_MASTER_NAME" =~ ^(.+)-[0-9]+$ ]]; then
    prefix="${BASH_REMATCH[1]}"
  else
    prefix="$NODE_MASTER_NAME"
  fi
  [[ "$prefix" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || { plan_fail "Control plane name prefix '${prefix}' cannot be used in a hostname." || return 1; }
  CONTROL_PLANE_PREFIX="$prefix"

  used_ips+=("$NODE_MASTER_IP" "$CONTROL_PLANE_VIP" "$GATEWAY")
  [[ -n "${NODE_WORKER1_IP:-}" ]] && used_ips+=("$NODE_WORKER1_IP")
  [[ -n "${NODE_WORKER2_IP:-}" ]] && used_ips+=("$NODE_WORKER2_IP")
  [[ -n "${SCALE_WORKER_START_IP:-}" ]] && used_ips+=("$SCALE_WORKER_START_IP")
  # shellcheck disable=SC2086
  for ip in ${DNS_SERVERS:-}; do
    used_ips+=("$ip")
  done
  if [[ -f "${HOME}/.nutanix-k8s/scaled-workers" ]]; then
    local line scaled_ip
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
      line="${line//$'\r'/}"
      [[ -z "$line" || "$line" == \#* ]] && continue
      IFS='|' read -r _ scaled_ip _ <<< "$line"
      [[ -n "$scaled_ip" ]] && used_ips+=("$scaled_ip")
    done < "${HOME}/.nutanix-k8s/scaled-workers"
  fi

  local ip_file py_err
  ip_file=$(mktemp)
  py_err=$(mktemp)
  if ! python3 - "$NET_PREFIX" "$NODE_MASTER_IP" "$GATEWAY" "$CONTROL_PLANE_START_IP" "$((CONTROL_PLANE_COUNT - 1))" "${used_ips[@]}" >"$ip_file" 2>"$py_err" <<'PY'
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
    vip = None
except ValueError as exc:
    fail(f"Could not parse the control-plane subnet: {exc}")
if gateway_ip not in net:
    fail(f"GATEWAY {gateway} is not in {net}. Check GATEWAY and NET_PREFIX.")

used = set()
for item in used_raw:
    if not item:
        continue
    try:
        used.add(ipaddress.ip_address(item))
    except ValueError as exc:
        fail(f"Invalid IP in the control-plane plan: {item} ({exc})")

try:
    cursor = ipaddress.ip_address(start_arg)
except ValueError as exc:
    fail(f"CONTROL_PLANE_START_IP is not an IPv4 address: {exc}")
if cursor not in net:
    fail(f"CONTROL_PLANE_START_IP {cursor} is not in {net}.")

found = []
addr = cursor
last = net.broadcast_address
while addr < last and len(found) < count:
    if addr != net.network_address and addr not in used and addr != gateway_ip:
        found.append(str(addr))
    addr += 1
if len(found) < count:
    fail(f"Only {len(found)} free addresses left in {net} from {cursor}, need {count} for the extra control planes.")
print("\n".join(found))
PY
  then
    cat "$py_err" >&2
    rm -f "$ip_file" "$py_err"
    plan_fail "Could not allocate addresses for the extra control planes." || return 1
  fi
  rm -f "$py_err"
  mapfile -t new_ips < "$ip_file"
  rm -f "$ip_file"
  [[ "${#new_ips[@]}" -eq $((CONTROL_PLANE_COUNT - 1)) ]] || { plan_fail "Internal error planning control-plane addresses." || return 1; }

  if [[ "${new_ips[0]}" != "$CONTROL_PLANE_START_IP" ]]; then
    warn "CONTROL_PLANE_START_IP ${CONTROL_PLANE_START_IP} is already in use. Extra control planes start at ${new_ips[0]}."
  fi

  # The VIP has to be inside the node subnet and not on a node.
  python3 - "$NET_PREFIX" "$NODE_MASTER_IP" "$CONTROL_PLANE_VIP" "$GATEWAY" \
    "${used_ips[@]}" "${new_ips[@]}" <<'PY' || { plan_fail "CONTROL_PLANE_VIP is not usable on the node subnet. Use a free address in the same subnet, and not the gateway or a node IP." || return 1; }
import ipaddress, sys
prefix = int(sys.argv[1])
net = ipaddress.ip_network(f"{sys.argv[2]}/{prefix}", strict=False)
vip = ipaddress.ip_address(sys.argv[3])
gateway = ipaddress.ip_address(sys.argv[4])
others = [ipaddress.ip_address(item) for item in sys.argv[5:] if item]
if vip not in net or vip in (net.network_address, net.broadcast_address, gateway):
    raise SystemExit(1)
# used_ips includes the VIP once. A second copy means it is also a node, gateway, or worker address.
if others.count(vip) > 1:
    raise SystemExit(1)
PY

  need=$((CONTROL_PLANE_COUNT - 1))
  next=2
  created=0
  while [[ "$created" -lt "$need" ]]; do
    [[ "$next" -le $((need + 100)) ]] || { plan_fail "Ran out of control-plane names under prefix ${prefix}." || return 1; }
    name="${prefix}-${next}"
    next=$((next + 1))
    [[ "$name" == "$NODE_MASTER_NAME" ]] && continue
    if [[ "$name" == "${NODE_WORKER1_NAME:-}" || "$name" == "${NODE_WORKER2_NAME:-}" ]]; then
      plan_fail "Control plane name ${name} is already used by a worker." || return 1
    fi
    [[ "${#name}" -le 63 ]] || { plan_fail "Control plane hostname ${name} is longer than 63 characters." || return 1; }
    CP_NAMES+=("$name")
    CP_IPS+=("${new_ips[$created]}")
    created=$((created + 1))
  done

  CONTROL_PLANE_ENDPOINT="$CONTROL_PLANE_VIP"
}
