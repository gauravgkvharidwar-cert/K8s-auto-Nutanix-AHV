
# Nutanix AHV Kubernetes Cluster Automation

These scripts create a Kubernetes cluster on Nutanix AHV and talk to Prism Central with the v4 REST API (`curl` and `jq` only). The default cluster is one control plane and two workers. You can add more workers later, or build a 3- or 5-node control plane before the first create.

Run every command from this directory, on an Ubuntu jump VM that can reach Prism Central on port 9440 and the node IP addresses.

## Do this in order

1. Create the Prism Central service account and API key (section below), or decide to use a username and password.
2. Copy `config.env.sample` to `config.env` and fill in every value you will use.
3. Run `./setup-jump-vm.sh` only after `config.env` is filled in.
4. Run `./create-k8s-cluster.sh`.
5. Optionally run `./scale-k8s-workers.sh --count N`.
6. Run `./delete-k8s-cluster.sh` when the VMs should be removed.

`./setup-jump-vm.sh` reads `config.env` immediately. If that file is missing or still has empty required fields, setup stops. Fill in `config.env` first.

## What you need

- An Ubuntu jump VM with `sudo`, able to reach Prism Central (`PC_IP` port 9440) and every node IP.
- A Prism Central account that can register images and create VMs. Use an API key (`PC_AUTH_METHOD=apikey`) or basic authentication (`PC_AUTH_METHOD=basic`).
- An AHV cluster registered to that Prism Central.
- The storage container named in `STORAGE_CONTAINER_NAME` on that cluster.
- An AHV subnet for the nodes. Place every node IP, and the virtual IP when you use one, outside that subnet's DHCP pool. Cloud-init sets the addresses from `config.env`.
- `GATEWAY` on that subnet, and `DNS_SERVERS`.

## Files

| File | Purpose |
|------|---------|
| `config.env.sample` | Template. Copy to `config.env` and fill in your values. |
| `config.env` | Local settings. Keep real passwords and API keys out of version control. |
| `setup-jump-vm.sh` | Install jump-VM tools. Run only after `config.env` is complete. Safe to re-run. |
| `create-k8s-cluster.sh` | Create the VMs and install Kubernetes. One control plane by default, or 3 or 5 behind a virtual IP. |
| `scale-k8s-workers.sh` | Add a chosen number of workers to that cluster. |
| `delete-k8s-cluster.sh` | Power off and delete the control-plane VMs, the original workers, and any workers the scale script recorded. |

## Create the Prism Central service account and API key

Complete this in Prism Central before you fill `config.env`, and before you run `./setup-jump-vm.sh`.

Replace the steps in this section with the procedure for your Prism Central: create the service account, attach a role that can manage images and AHV VMs, then create an API key for that account.

**Steps**

Create a Service account in Prism Central for API authentication

Access Prism Central UI → https://<PC-IP>:9440 

Login using local admin credentials

Go to Admin Center → IAM → Identities → Service Accounts → Add Service Account

![alt text](image.png)

Give it a name → “Save and Create Keys” → Add Key

Select Key Type as ‘API Key’ → Key Name → Select ‘Key never expires’

Click ‘Generate Key’

![alt text](image-1.png)

Copy the API Key and Download Key Details for future reference → Done

Important: You cannot retrieve the key details after closing the dialog box. Ensure that you copy or download the key details before exiting.

Authorization Policies tab → Create Authorization Policy

Change the name of the Authorisation Policy
Assign ‘Super Admin’ Role under Select Role → Next
In ‘Define Scope’ → Full Access → Check box Future Access → Next
In ‘Identities’ → Select 'Service Account’ → type the name/select the identity created in the above step → Save


When the above steps are done, copy the results into `config.env`:

| Variable | Value |
|----------|--------|
| `PC_AUTH_METHOD` | `apikey` |
| `PC_API_KEY_NAME` | Name of the key in Prism Central |
| `PC_API_KEY_VALUE` | The key value. Leave this out of git. |
| `PC_API_KEY_TYPE` | `API key` |
| `PC_SERVICE_ACCOUNT` | Service account that owns the key |
| `PC_USERNAME` | A Prism Central username. `setup-jump-vm.sh` requires this field even when you authenticate with an API key. |

Username and password authentication does not use the key fields. Set `PC_AUTH_METHOD` to `basic`, set `PC_USERNAME`, and leave `PC_PASSWORD` empty so the create, scale, and delete scripts prompt for it. You can also `export PC_PASSWORD` in the shell before those scripts. The jump VM setup script still needs `PC_USERNAME` filled in first.

## 1. Fill in config.env

Do this before `./setup-jump-vm.sh`.

```bash
cp config.env.sample config.env
```

Edit `config.env`. The scripts load that file themselves.

Prism Central and the API key from the section above:

```bash
PC_IP="10.0.0.10"
PC_PORT="9440"
PC_AUTH_METHOD="apikey"
PC_USERNAME="admin"
PC_API_KEY_NAME="your-key-name"
PC_API_KEY_VALUE="your-key-value"
PC_API_KEY_TYPE="API key"
PC_SERVICE_ACCOUNT="your-service-account"
```

Where the VMs are created, and the image Prism Central will download if that name is not already in the Image Service:

```bash
AHV_CLUSTER_NAME=""          # empty = first AHV cluster on this PC
STORAGE_CONTAINER_NAME="default-container-36350049423717"
SUBNET_NAME="k8s-subnet"
UBUNTU_IMAGE_NAME="ubuntu-26.04"
UBUNTU_IMAGE_URL="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
SSH_PUB_KEY_PATH="$HOME/.ssh/id_ed25519.pub"
```

`UBUNTU_IMAGE_URL` must be an `http` or `https` URL Prism Central can download. A path on the jump VM is not accepted.

The first three nodes. Addresses are static. vCPU, memory (MiB), and disk (GiB) must fit the AHV cluster.

```bash
NODE_MASTER_NAME="k8s-master"
NODE_MASTER_IP="10.0.1.101"
MASTER_VCPU="2"
MASTER_MEM_MB="4096"
MASTER_DISK_GB="50"

NODE_WORKER1_NAME="k8s-worker-1"
NODE_WORKER1_IP="10.0.1.102"
WORKER1_VCPU="2"
WORKER1_MEM_MB="4096"
WORKER1_DISK_GB="50"

NODE_WORKER2_NAME="k8s-worker-2"
NODE_WORKER2_IP="10.0.1.103"
WORKER2_VCPU="2"
WORKER2_MEM_MB="4096"
WORKER2_DISK_GB="50"

GATEWAY="10.0.1.1"
DNS_SERVERS="8.8.8.8 1.1.1.1"
OS_USER="ubuntu"
NET_PREFIX="24"
```

One control plane is the default. Set the count to 3 or 5 only when you are creating a new cluster. An existing single-master cluster keeps the first master's IP as its API address.

```bash
CONTROL_PLANE_COUNT="1"          # 1, 3, or 5
CONTROL_PLANE_VIP=""             # required for 3 or 5, for example 10.0.1.200
CONTROL_PLANE_START_IP=""        # address of the second control plane
CONTROL_PLANE_NAME_PREFIX=""     # empty -> k8s-master-2, k8s-master-3
KUBE_VIP_VERSION="v1.3.1"
```

`CONTROL_PLANE_VIP` is the address in kubeconfig and in every join. kube-vip announces it with ARP from the control-plane nodes. It must be free, on the node subnet, outside the DHCP pool, and neither the gateway nor a node IP. The subnet has to let a guest answer for an address Prism did not assign. Every control plane uses `MASTER_VCPU`, `MASTER_MEM_MB`, and `MASTER_DISK_GB`. Use kube-vip `v1.3.1`.

To see which master currently owns that address, after the cluster is up:

```bash
kubectl -n kube-system get lease plndr-cp-lock -o jsonpath='{.spec.holderIdentity}{"\n"}'
```

`POD_CIDR` and `SERVICE_CIDR` must be different networks. Kubernetes masks a prefix from the left, so `172.16.20.0/16` and `172.16.30.0/16` are both `172.16.0.0/16` and overlap. Overlapping ranges leave every node without a PodCIDR, Cilium never becomes Ready, and CoreDNS stays Pending.

```bash
K8S_VERSION="1.37.4"
CLUSTER_NAME="nutanix-k8s"
POD_CIDR="172.20.0.0/16"
SERVICE_CIDR="172.16.0.0/16"
CNI_MODE="cilium-kube-proxy"       # or cilium-ebpf
CONTAINER_RUNTIME="containerd"     # or crio
```

Leave `SCALE_WORKER_COUNT` empty unless you want `./scale-k8s-workers.sh` to use that number when you omit `--count`.

## 2. Prepare the jump VM

Run this only after `config.env` is filled in. The script installs packages, `kubectl`, `k9s`, and Helm, creates an Ed25519 key when `SSH_PUB_KEY_PATH` is missing, and checks that Prism Central answers. It is safe to run again.

```bash
chmod +x setup-jump-vm.sh create-k8s-cluster.sh scale-k8s-workers.sh delete-k8s-cluster.sh
./setup-jump-vm.sh
```

| Stage | Work |
|-------|------|
| 1/5 | System packages (`curl`, `jq`, `sshpass`, `python3`, `bash-completion`, and others) |
| 2/5 | `kubectl` (from `K8S_VERSION`), `k9s`, Helm, and bash completion |
| 3/5 | SSH key at `SSH_PUB_KEY_PATH` |
| 4/5 | Copy of the config under `~/.nutanix-k8s`, and removal of stale `known_hosts` entries for the node IPs |
| 5/5 | Prism Central v4 reachability check |

Open a new shell afterwards so `kubectl` and `k9s` tab completion load. `kubectl` also gets the `k` alias.

## 3. Create the cluster

```bash
./create-k8s-cluster.sh
```

| Stage | Work |
|-------|------|
| 0/9 | Load `config.env` |
| 1/9 | Authenticate to Prism Central v4 |
| 2/9 | Find the AHV cluster, storage container, subnet, and Ubuntu image |
| 3/9 | Create the control-plane and worker VMs, apply cloud-init, power them on, wait for SSH |
| 4/9 | Install Kubernetes on the first control plane, install kube-vip when HA is enabled, `kubeadm init` |
| 5/9 | `kubeadm join --control-plane` for the extra masters. With one control plane, this stage reports that there are no additional masters |
| 6/9 | `kubeadm join` on both workers |
| 7/9 | Install Cilium with Helm and wait until the agents are Ready |
| 8/9 | Install Metrics Server and print node and pod status |

Kubeconfig is written to `~/.kube/config`.

A second run skips work that is already done: an existing VM is not created again, `kubeadm init` is skipped when `/etc/kubernetes/admin.conf` exists, and a worker join is skipped when `/etc/kubernetes/kubelet.conf` exists. A node that has already joined keeps its current container runtime. Delete the cluster before changing `CONTAINER_RUNTIME`. The API address is fixed at init. A cluster created with one master keeps that master's IP as its endpoint. Set `CONTROL_PLANE_COUNT` to 3 or 5 only for a new cluster.

## 4. Use the cluster

```bash
export KUBECONFIG=~/.kube/config
kubectl get nodes
kubectl get pods -A
kubectl top nodes
k9s
```

SSH uses `OS_USER` and the key from `SSH_PUB_KEY_PATH`:

```bash
ssh ubuntu@10.0.1.101
```

## 5. Add worker nodes

The cluster from step 3 stays as it is. This step creates more worker VMs and joins them with `kubeadm`. Cilium is already a DaemonSet, so the new nodes pick up the CNI without another Helm install.

```bash
./scale-k8s-workers.sh --count 5
```

`--count` is how many workers to join that are not already in the cluster. Five here means five new workers in addition to `k8s-worker-1` and `k8s-worker-2`. `SCALE_WORKER_COUNT` in `config.env` is the same knob when you omit `--count`. The command-line value wins when both are set.

The script prints the names and addresses it will use and waits for `y`. `--yes` skips that prompt. `--dry-run` prints the plan and exits without creating VMs. It still SSHes to the control plane and reads Prism Central.

Names continue the worker prefix. With `NODE_WORKER1_NAME="k8s-worker-1"`, the next VM is `k8s-worker-3`, then `k8s-worker-4`. Set `SCALE_WORKER_NAME_PREFIX` to use a different prefix.

Addresses start at `SCALE_WORKER_START_IP`. When that is empty, the first address is the one after the highest worker IP already recorded. The script checks each next address before using it. An address already used by a node, the gateway, DNS, or the control-plane virtual IP is skipped, and the next free address in the subnet is used instead. Each skipped address is printed before the confirmation list. Further workers take the following free addresses in the same subnet (`NET_PREFIX`, default 24). Each address must be routed from the jump VM and outside the AHV DHCP pool.

Sizing defaults to worker 1. Override it with `SCALE_WORKER_VCPU`, `SCALE_WORKER_MEM_MB`, and `SCALE_WORKER_DISK_GB`.

`K8S_VERSION` and `CONTAINER_RUNTIME` must match the control plane. The script stops if they do not.

A later run with the same `--count` adds that many more workers. Workers that already joined are skipped and do not count. A worker VM that exists but has not joined is finished first and does count, so retrying a failed run completes that node instead of leaving it behind. The confirmation list is the exact set of VMs for that run. One run accepts at most 64 workers.

Added workers are recorded in `~/.nutanix-k8s/scaled-workers`. `delete-k8s-cluster.sh` reads that file so it can remove them. Leave the file in place while those VMs exist.

## 6. Delete the cluster

```bash
./delete-k8s-cluster.sh
```

The script lists the control-plane VMs, the original workers, every worker in `~/.nutanix-k8s/scaled-workers`, and every extra control plane in `~/.nutanix-k8s/control-planes`. Confirm with `y`. It powers each VM off, deletes it, and removes `~/.kube/config`, both inventory files, and the node entries in `~/.ssh/known_hosts`. The jump-VM tools stay installed. The virtual IP is only an address, so there is no VIP object to delete.

If Prism Central rate-limits the lookup, the script waits and retries. A VM is skipped only when the paged VM list does not contain that name.

## Choices

### CNI

| `CNI_MODE` | Result |
|------------|--------|
| `cilium-kube-proxy` | Cilium with kube-proxy (default). |
| `cilium-ebpf` | Cilium with kube-proxy replacement. kube-proxy is not used. |

Cilium is Helm chart `CILIUM_HELM_VERSION` (default `1.16.0`) from `https://helm.cilium.io`, with Hubble enabled. IPAM mode is `kubernetes`, so each node needs a PodCIDR from `POD_CIDR`.

### Container runtime

Set this before the first `kubeadm init`.

| `CONTAINER_RUNTIME` | Result |
|---------------------|--------|
| `containerd` | containerd with the systemd cgroup driver (default). |
| `crio` | CRI-O from the same minor stream as `K8S_VERSION` (1.37.x installs CRI-O 1.37). |

`crio` is also accepted as `cri-o`. kubeadm is passed the matching CRI socket. On a fresh node, the script stops the runtime you did not choose so only one CRI socket is active. Cilium remains the CNI. The CRI-O bridge config is not enabled.

### Metrics Server

Helm chart `metrics-server/metrics-server` (default `3.13.1`) from `https://kubernetes-sigs.github.io/metrics-server/`. The image is `registry.k8s.io/metrics-server/metrics-server`. The chart is installed with `--kubelet-insecure-tls` and `--kubelet-preferred-address-types=InternalIP`.

## What a re-run will not change

- Pod and service CIDRs after `kubeadm init`. Those are on the control plane. Fix a bad pair in `config.env` only helps a new cluster. If nodes have no PodCIDR because the ranges overlap, the create script rewrites `--cluster-cidr` on the controller manager to `POD_CIDR` when that value does not overlap the service range.
- The container runtime on a node that already has `kubelet.conf` or `admin.conf`.
- An existing VM's disk, CPU, or memory. `scale-k8s-workers.sh` creates new VMs. It does not resize nodes that are already in the cluster.
- The Kubernetes API address after `kubeadm init`. High availability has to be selected with `CONTROL_PLANE_COUNT` before that first init.
- Cloud-init on a node that is already up with guest networking. Cloud-init is applied again only when the VM is still off or still has a different AHV-assigned address.

## Troubleshooting

| Problem | What to do |
|---------|------------|
| `config.env not found` | `cp config.env.sample config.env`, fill it in, then run `./setup-jump-vm.sh`. |
| Missing required variable during setup | Fill `PC_IP`, `PC_USERNAME`, `SUBNET_NAME`, `UBUNTU_IMAGE_NAME`, and `SSH_PUB_KEY_PATH` in `config.env`, then run setup again. |
| Authentication failed | Check `PC_AUTH_METHOD`. For `basic`, confirm `PC_USERNAME` and the password. For `apikey`, confirm `PC_API_KEY_VALUE` and `PC_SERVICE_ACCOUNT`. |
| Storage container not found | `STORAGE_CONTAINER_NAME` must match the container name on the AHV cluster exactly. |
| Subnet not found | `SUBNET_NAME` must match a subnet on Prism Central. |
| Image registration fails | `UBUNTU_IMAGE_URL` must be an `http` or `https` URL that Prism Central can download. |
| SSH timeout | The node IP must be routed from the jump VM, `GATEWAY` must be correct, and the address must be outside the DHCP pool. |
| Nodes Ready, CoreDNS Pending, Cilium `0/1` | `POD_CIDR` and `SERVICE_CIDR` overlap. Use disjoint networks such as `172.20.0.0/16` and `172.16.0.0/16`, then delete and recreate, or let the create script repair `--cluster-cidr`. |
| `CONTAINER_RUNTIME` change is refused | The node already joined with the other runtime. Run `./delete-k8s-cluster.sh`, set the new runtime, and create again. |
| CRI-O repository not reachable | That `K8S_VERSION` minor has no CRI-O package stream, or the jump VM cannot reach `download.opensuse.org`. Use `CONTAINER_RUNTIME=containerd` or another Kubernetes minor. |
| kubeadm init fails | On the node, the selected runtime must be active and swap must be off. The script does both before init. With HA, kube-vip must be announcing `CONTROL_PLANE_VIP` before init can finish. |
| Metrics Server `ImagePullBackOff` | Use the chart in `config.env.sample` (`metrics-server/metrics-server` on `registry.k8s.io`). |
| Scale script cannot see the cluster | The control plane must already be up. `./create-k8s-cluster.sh` has to finish before `./scale-k8s-workers.sh`. |
| Scale script refuses `K8S_VERSION` or `CONTAINER_RUNTIME` | Set both to the values the control plane is already running, then re-run. |
| New node stays NotReady | Cilium has to be installed already. On the jump VM, `kubectl -n kube-system get pods -o wide`. |
| `VM 'k8s-worker-N' is on AHV but is not recorded` | The VM is missing from `~/.nutanix-k8s/scaled-workers`. Add a line with its name, IP, and `pending`, or delete the VM in Prism, then re-run. |
| API never answers on the virtual IP | The address must be free and outside the DHCP pool. The AHV subnet must allow the guest to announce it with ARP. From the jump VM, `curl -k https://<vip>:6443/healthz`. |
| Create refuses HA on an existing cluster | That cluster was initialised with the first master's IP. Run `./delete-k8s-cluster.sh`, set `CONTROL_PLANE_COUNT` to 3 or 5, and create again. |
| Delete says a VM was not found | The paged Prism Central list did not include that name. A rate limit is retried and is not treated as a missing VM. |
