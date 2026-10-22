# Managed Kubernetes on BYOH sites

Upstream Ubicloud's managed Kubernetes runs on BYOH sites that opt in. It includes clusters, node pools, a downloadable kubeconfig, a services load balancer, the `ubicloud-standard` storage class, upgrades and deletion, from the web UI, the API and the `ubi` CLI. Phase 1 covers KVM-tier hosts only. This page is the operator and customer guide (branch `k8s-byoh`).

**Status: the real-run script passed on AWS on 2026-10-22** (`scripts/byoh/test/real/k8s-e2e.sh`, run k8s1, VERIFY.md §9): create, kubeconfig, nodes Ready, a Deployment, a Service through the load balancer, a PVC, an upgrade v1.36 → v1.37, a scale-up, an etcd snapshot, billing and deletion on one nested-KVM host. That pass verifies only what its phases check; everything its report lists as never run stays UNVERIFIED after that pass, including the web UI, the hostname-suffix mode and `ubicloud-admin k8s dns`, the hourly etcd snapshot timer firing, the ULA return route, metrics-server, multi-host clusters and high availability.

| § | Section | For |
|---|---|---|
| 1 | What you get, compared with EKS | everyone |
| 2 | Before you start | operators |
| 3 | Turning it on | operators |
| 4 | Using it: UI, API, `ubi` CLI | customers |
| 5 | Endpoints and the kubeconfig | both |
| 6 | Node install and the pin table | operators |
| 7 | Placement and high availability | both |
| 8 | Networks, firewalls and Service ingress | operators |
| 9 | Persistent volumes and node disks | both |
| 10 | etcd snapshots and restore | operators |
| 11 | Billing and quotas | operators |
| 12 | Health checks, monitor and metrics | operators |
| 13 | Turning it off | operators |
| 14 | Limits, and what later milestones add | both |
| 15 | PVM and container tiers: design note | developers |
| 16 | Testing on real infrastructure | developers |

---

## 1. What you get, compared with EKS

| | EKS | Ubicloud on a BYOH site (phase 1) |
|---|---|---|
| Create a cluster | Console, API, CLI | Web UI, API, `ubi kc ... create` |
| Control plane | Managed, multi-AZ, hidden | One VM (`standard-2`) in the operator's service project, hidden from the customer. Three only on sites where nodes can span hosts (§7) |
| Worker nodes | Managed node groups | Node pools of `standard-2` to `standard-16` VMs; add, resize, retire a node, delete |
| API endpoint | A stable DNS name | The address of a current control-plane VM, port 443, or a name under the operator's suffix. **No stable VIP**: download the kubeconfig again after an upgrade or a control-plane replacement (§5) |
| `LoadBalancer` Services | An AWS load balancer | The services load balancer: the Service's ports on every worker VM's address (§8.3) |
| Persistent volumes | EBS, network-attached | `ubicloud-standard`: a file on one worker's own disk, **node-local** (§9) |
| Upgrades | One minor at a time | One minor at a time, between the minors the operator's release pins (§6) |
| etcd backups | Managed | Hourly local snapshots on the node, plus `ubicloud-admin k8s etcd-snapshot` to copy one off. Restore is manual (§10) |
| Metrics | CloudWatch, managed Prometheus | No metrics store on BYOH sites; `kubectl top` works (metrics-server is installed) (§12) |
| Billing | Per cluster-hour and per node | `KubernetesControlPlaneVCpu`, `KubernetesWorkerVCpu` and `KubernetesWorkerStorage`, at the site's rates (§11) |

---

## 2. Before you start

A site that offers Kubernetes needs all of the following:

- **A packaged control plane** (`scripts/byoh/install.sh`, [INSTALL.md](INSTALL.md)) with the API host `api.<host>` for the `ubi` CLI. A development control plane works too (§3.1).
- **A `kvm` host** at `accepting` ([QUICKSTART.md](QUICKSTART.md) §5). Nodes are `standard` VMs, which only `kvm` hosts run; `container`, `pvm` and `emulated` hosts cannot hold nodes (§15).
- **A `public` or `nat` IPv4 pool** with one free address per node, plus one for the extra node an upgrade creates. Every node is created with `ip4_exposure: internet`. A cluster of one control-plane node and two workers needs four addresses. On AWS, each one is a secondary private IP with its own EIP.
- **Room on the host**: the cores and memory of every node plus one node of headroom, and the disk of every node plus one (§9). The create form checks cores, memory and addresses on single-host sites (§7), not disk.
- **Egress from the node VMs** to `pkgs.k8s.io`, the Ubuntu archive, `registry.k8s.io`, Docker Hub (`docker.io`) and `github.com` (the node-exporter and Prometheus releases). The CSI mesh check also needs egress to `ipv4.google.com:443` unless you change it (§9). These are the entry hostnames: the downloads themselves are redirected elsewhere. `pkgs.k8s.io` redirects to `prod-cdn.packages.k8s.io`; `registry.k8s.io` redirects image layers to cloud-provider storage that changes over time, and its maintainers advise against allowlisting `registry.k8s.io` alone; Docker Hub uses `registry-1.docker.io`, `auth.docker.io` and `production.cloudflare.docker.com`; GitHub release assets come from `objects.githubusercontent.com` and `release-assets.githubusercontent.com`. So allow general outbound 443 (and 80 for the Ubuntu archive) from the node VMs, or give them an HTTP(S) proxy, rather than a hostname allowlist. A strict allowlist built from this list makes first-boot installs fail with `ByohK8sNodeInstall`. The exact set of hostnames is UNVERIFIED until `k8s-e2e.sh` runs on AWS.
- **Billing rates** for the Kubernetes resource types. A site created with `--rates-from hetzner-fsn1` already has them, because `--rates-from` copies every resource type.
- **A release whose Kubernetes pins are current** (§6). The signing key in this release expires on 2026-12-29.

---

## 3. Turning it on

### 3.1 Once per control plane: the service project and the monitor

```bash
sudo ubicloud-admin k8s enable
sudo ubicloud-admin k8s status
```

`k8s enable` runs `bin/byoh-k8s enable` and then:

- **Service project.** It creates the project `ubicloud-kubernetes-service`, or reuses the one `KUBERNETES_SERVICE_PROJECT_ID` names. The project is not billable and has no member accounts. It owns every cluster's node VMs, load balancers and internal firewalls, so a project with members is refused: those members could change any cluster's nodes.
- **Settings.** It writes three keys into `/etc/ubicloud/env`:
  - `KUBERNETES_SERVICE_PROJECT_ID`;
  - `KUBERNETES_BYOH_ONLY=true`, which hides upstream's `hetzner-fsn1` and `leaseweb-wdc02` from the Kubernetes location lists (an existing `false` is kept);
  - `MONITOR_RESOURCE_TYPES`, with `LoadBalancerVmPort,KubernetesCluster,KubernetesNode` added.
- **Monitor.** It enables `ubicloud-monitor`, restarts `ubicloud.target` and starts the monitor. The monitor is scoped to those types and leaves the host health checks off ([OPERATIONS.md](OPERATIONS.md) §9.1).

A run that changes nothing restarts nothing. If web does not come back, the old env file is put back. `--no-restart` leaves the services to their next start.

**At install time:** `install.sh --kubernetes` runs the same `k8s enable` after the backup step ([INSTALL.md](INSTALL.md) §2). It has no default, so a rerun without the flag changes none of these settings.

**Development layout:** `packaging/bin/ubicloud-admin --dev k8s enable` (or `bundle exec bin/byoh-k8s enable --format env-rb`) still creates the project. Then:
1. It prints the `.env.rb` lines and changes nothing else.
2. Add the lines to `.env.rb` yourself.
3. Restart `puma` and `respirate`, and start `bin/monitor` (`UBI_START_MONITOR=1`, [OPERATIONS.md](OPERATIONS.md) §9.1).

### 3.2 Once per site: rates and the opt-in

```bash
sudo ubicloud-admin site rates byoh-site1 --rates-from hetzner-fsn1   # only when the site lacks them; restarts the services
sudo ubicloud-admin site set byoh-site1 --kubernetes --k8s-endpoint public
sudo ubicloud-admin site grant byoh-site1 --project pj...             # while the site is hidden
sudo ubicloud-admin run m2-checks k8s-site --location byoh-site1
```

The Kubernetes settings of `site set` (`bin/byoh-location set`) are stored in `location.byoh_kubernetes`:

| Flag | Meaning |
|---|---|
| `--kubernetes`, `--no-kubernetes` | Offer clusters in the site, or stop offering them. Existing clusters keep running after `--no-kubernetes` |
| `--k8s-endpoint public\|pool` | Which node address goes into kubeconfigs and Service ingress: the node's public address (`public`, the default; on AWS the EIP), or its pool address (`pool`, reachable only from networks that reach the pool, such as the site LAN, the VPC or the control plane) |
| `--k8s-hostname-suffix NAME` | A DNS suffix you serve (§5.3). `""` clears it, which means IP endpoints. It cannot change while the site has clusters |
| `--k8s-service-cidr CIDR` | The Service network of new clusters, an RFC 1918 /12 to /24 (§8.1). `""` restores the default |
| `--strict` | Refuse `--kubernetes`, rather than warn, while `CONTROL_PLANE_OUTBOUND_CIDRS` is open (§3.3) |

`site set --kubernetes` refuses, and changes nothing, when any of these holds:
- `KUBERNETES_SERVICE_PROJECT_ID` is unset or names no project (run §3.1 first);
- a Kubernetes rate is missing;
- the site's tiers lack `kvm`;
- no host has a free `public` or `nat` pool address;
- the Service network overlaps the site's underlay, overlay, `cp_source` or a pool.

`bin/byoh-location show` prints the profile on its `Kubernetes` line. `site set` restarts nothing, and nothing needs a restart for the opt-in itself.

### 3.3 Narrow `CONTROL_PLANE_OUTBOUND_CIDRS`

Each node's internal firewall allows SSH (port 22) from `CONTROL_PLANE_OUTBOUND_CIDRS`. Its default is `0.0.0.0/0,::/0`, and BYOH hosts have no `host_guard` before M7. `site set --kubernetes` warns while the list is open, and refuses it with `--strict`. Set the list to the addresses the control plane reaches the sites from, which is every site's `cp_source` plus the control plane's public egress address for `cp_reach: public` sites ([NETWORKING.md](NETWORKING.md) §6.6):

```bash
printf '10.98.1.10/32' | sudo ubicloud-admin env set CONTROL_PLANE_OUTBOUND_CIDRS
```

The firewalls are written when a cluster is created, so a change applies to new clusters only.

### 3.4 Many Services: sshd `MaxStartups` on the host

Each Service port has its own health check (`LoadBalancerVmPort`), and each check opens its own SSH session to the host. Many ports connecting at once can exceed sshd's `MaxStartups`. On a registered host it is `50:1:150`, set by `/etc/ssh/sshd_config.d/10-clover.conf`, which `bootstrap_rhizome` writes. sshd keeps the first value it reads for a keyword and reads the drop-ins in lexical order, so a drop-in that sorts after `10-clover.conf` is ignored. On a host that will carry many Service ports, raise it with a drop-in that sorts before it:

```bash
echo 'MaxStartups 100:30:200' | sudo tee /etc/ssh/sshd_config.d/05-ubicloud-maxstartups.conf
sudo sshd -T | grep -i maxstartups    # must print: maxstartups 100:30:200
sudo systemctl reload ssh
```

Editing the `MaxStartups` line in `10-clover.conf` works too, but a later `bootstrap_rhizome` of the host (a re-registration) rewrites that file; the `05-` drop-in survives it. The value `100:30:200` is a suggestion, not a measured limit (UNVERIFIED).

### 3.5 Check

| Command | Shows |
|---|---|
| `sudo ubicloud-admin k8s status` | The service project, `KUBERNETES_BYOH_ONLY`, the monitor scope, every site that offers Kubernetes with its warnings (rates, pools, overlaps, pins), and the cluster count. Exits 1 on a fail |
| `sudo ubicloud-admin status` | The same warnings through `bin/byoh-config-check`, plus whether the scoped monitor runs |
| `sudo ubicloud-admin run m2-checks k8s-site --location NAME` | One `key=value` line per fact: the profile, the offered versions, rates, free pool addresses, the single-host rule, pin warnings |
| `sudo ubicloud-admin run m2-checks k8s-cluster --cluster kc...` | A cluster's nodes, load balancers, endpoints and billing records |

---

## 4. Using it: UI, API, `ubi` CLI

The site appears as a Kubernetes location once it offers Kubernetes, has its rates loaded, and has at least one pinned version, and once your project can see it (a hidden site needs `grant`). The location lists name only the sites your project can see.

**Web UI.** Go to Kubernetes, then Create. Choose:
- the location: the site's display name;
- a version: only the pinned minors are offered (§6);
- the control-plane node count: only 1 on single-host sites (§7);
- the worker size: `standard-2` to `standard-16`;
- 1 to 10 workers.

The cluster page shows "API Endpoint" and "Service Endpoints" (§5, §8.3), the kubeconfig download, the node pools (add, resize, retire a node, upgrade) and the cluster upgrade.

**`ubi` CLI**, with `UBI_URL=https://api.<host>/cli` and a personal access token ([OPERATIONS.md](OPERATIONS.md) §2.1):

```bash
export UBI_TOKEN=pat-... UBI_URL=https://api.cloud.example.com/cli
bin/ubi kc byoh-site1/demo create -v v1.36 -c 1 -w 2 -z standard-2
bin/ubi kc list
bin/ubi kc byoh-site1/demo show                     # display-state, api-server-endpoint, services-endpoints
bin/ubi kc byoh-site1/demo kubeconfig > demo.yaml   # once display-state is running
KUBECONFIG=demo.yaml kubectl get nodes
bin/ubi kc byoh-site1/demo resize-nodepool demo-np 3
bin/ubi kc byoh-site1/demo create-nodepool big standard-8 1
bin/ubi kc byoh-site1/demo upgrade                  # the control plane, to the next pinned minor
bin/ubi kc byoh-site1/demo upgrade-nodepool demo-np # then each node pool
bin/ubi kc byoh-site1/demo kubeconfig > demo.yaml   # again after the upgrade (§5)
bin/ubi kc byoh-site1/demo destroy -f
```

`ubi kc show` prints `api-server-endpoint` and `services-endpoints` only for clusters on BYOH sites. The first node pool is named `<cluster>-np`.

**API.** The routes are upstream's `/project/{project_id}/location/{location}/kubernetes-cluster/...` (`openapi/openapi.yml`). On BYOH sites the detailed cluster object has two extra fields: `api_server_endpoint` (`https://<host>:443`, or null while no control-plane address exists) and `services_endpoints` (a list).

**Creation time.** Each node boots `ubuntu-noble` and installs its pinned packages on first boot, then restarts once into the pinned kernel (§6). The node prog allows 45 minutes for this; it is expected to take minutes (UNVERIFIED). A cluster is `running` when its control-plane node and workers have joined.

**Refusals at create time** (HTTP 400, with the field):

| Message | Why |
|---|---|
| "Kubernetes clusters are not supported in this location. Available locations: ..." | The site does not offer Kubernetes, its rates are not loaded, or your project cannot see it |
| "Kubernetes version ... is not supported. Available versions: ..." | Not a pinned minor on this site |
| "This location keeps every node of a cluster on one host, so 3 control-plane nodes give no high availability; use 1" | A single-host site (§7) |
| "This location keeps every node of a cluster on one host, and any host of this location lacks room for ..." | The host lacks cores, memory or public/nat addresses for the nodes plus one (§7) |

---

## 5. Endpoints and the kubeconfig

BYOH operators run no Ubicloud DNS (`dns_zone`), so a cluster on a BYOH site never depends on it.

### 5.1 Inside the cluster

The apiserver endpoint the nodes use is a name, not a load balancer:
- `<cluster ubid>.k8s.internal` by default;
- with a hostname suffix, `<name>-apiserver-<last 5 of the ubid>.<suffix>`.

The endpoint is on port 6443 and is set as kubeadm's `controlPlaneEndpoint`, so every apiserver certificate carries the name. Every node maps the name to the control-plane nodes' private IPv4 addresses in a marked `/etc/hosts` block (`kubernetes/bin/sync-hosts-entry`). The control plane rewrites the block on every control-plane change: a node joining, a node leaving, and each step of an upgrade. It then restarts the `kube-proxy` DaemonSet, because kubelet copies `/etc/hosts` into a host-network pod only when the pod starts.

### 5.2 For customers

The downloaded kubeconfig has:
- `server: https://<address>:443`. The address is a current control-plane VM's public address (`--k8s-endpoint public`) or pool address (`pool`). A VM whose apiserver load-balancer port is up is preferred. Port 443 is the apiserver load balancer on that VM, which forwards to 6443.
- `tls-server-name: <internal name>`. The client checks the certificate against the internal name, so the file needs no IP SAN and works whichever control-plane VM answers.
- The cluster-admin token of upstream's `k8s-access` service account. **It never expires.** Treat the file as a root credential, and delete and recreate the cluster to revoke it until rotation exists (§14).

**There is no stable VIP.** The stored kubeconfig is regenerated on every control-plane change, but a copy downloaded earlier keeps the old address. After an upgrade or a control-plane replacement, download it again (`ubi kc ... kubeconfig`, or the UI). A load-balancer-owned address that survives these changes is ROADMAP M7.

### 5.3 Operator DNS: the hostname suffix (optional)

With `--k8s-hostname-suffix k8s.example.com`, set before the site's first cluster, each new cluster gets two names. They are stored on its load balancers without a DNS zone, so nothing tries to write records:

| Name | Points at |
|---|---|
| `<name>-apiserver-<ubid5>.k8s.example.com` | the control-plane VMs' addresses (per `--k8s-endpoint`) |
| `<name>-services-<ubid5>.k8s.example.com` and `*.<that name>` | the worker VMs' addresses |

The kubeconfig then says `server: https://<apiserver name>:443`, still with `tls-server-name`. Service ingress becomes the services name. **You publish the records.** `ubicloud-admin k8s dns` prints them as zone-file lines, or as JSON for automation:

```bash
sudo ubicloud-admin k8s dns --cluster kc... --ttl 300
sudo ubicloud-admin k8s dns --cluster kc... --format json
```

Run it again after every node change (scale, retire, upgrade). Without the records, the kubeconfig's server name and the Service name do not resolve, but the node addresses still answer: a client can put one in `server` and keep `tls-server-name`. A cluster keeps the suffix it was created with, so the suffix cannot change while the site has clusters.

---

## 6. Node install and the pin table

`kubernetes-<version>` boot images exist only in Ubicloud's blob storage, and `BuildNodeImage` needs a machine-image store (ROADMAP M12). A BYOH node therefore boots `ubuntu-noble`, which every host already holds with a checked sha256. Before its first `kubeadm init` or `join`, the node runs `kubernetes/bin/build-node-image --first-boot`:
- daemonized, with the pin set on stdin, at the `install_node_packages` label of `ProvisionKubernetesNode`;
- following upstream's own recipe, `KubernetesBuildNodeImage`, with every package pinned.

If `MACHINE_IMAGES_SERVICE_PROJECT_ID` is set and holds a ready machine image named `kubernetes-vX_Y` for the site, the node boots it instead and skips the install. BYOH sites have no machine-image store before M12, so in practice every node takes the first-boot path.

What the install does, in order:
1. It checks the architecture, and that the running kernel is not newer than the pinned one.
2. It applies the sysctls and holds the installed kernel packages, so `apt-get upgrade -y` upgrades userspace only.
3. It checks the shipped pkgs.k8s.io key file (`rhizome/kubernetes/keys/<minor>.asc`) against its sha256, fingerprint and expiry. It never fetches a key.
4. It downloads the pinned `.deb`s with `--download-only`, checks each against its sha256, installs them as exact `name=version`, and holds them.
5. It sets up containerd with `SystemdCgroup = true`, pulls kubeadm's images for the pinned patch, and installs node-exporter and Prometheus (both sha256-checked, from upstream's recipe).
6. It disables `unattended-upgrades`.
7. The node restarts once into the pinned kernel. It needs that kernel's `linux-modules-extra`, which the archive no longer has for the boot image's kernel.

The first control-plane node's `kubeadm init` gets the pinned patch as `kubernetesVersion`, so kubeadm never resolves its `stable-1` label on dl.k8s.io and cannot start a newer, unpinned patch. An upgrade runs `kubeadm upgrade apply` with the installed kubeadm's own version, which is the pinned one.

Transitive dependencies (runc, conntrack, ...) come unpinned from the signed Ubuntu archive. A failed install pages `ByohK8sNodeInstall` and is retried with the pins as they are then.

**Pin table** (`lib/byoh_k8s_pins.rb`; every value fetched on 2026-10-22 and checked against the signed repository indexes):

| Minor | Kubernetes | kubelet, kubeadm, kubectl | cri-tools | kubernetes-cni |
|---|---|---|---|---|
| `v1.37` | `v1.37.1` | `1.37.1-1.1` | `1.37.0-1.1` | `1.9.1-1.1` |
| `v1.36` | `v1.36.5` | `1.36.5-1.1` | `1.36.0-1.1` | `1.9.1-1.1` |

From noble-updates, for every minor: containerd `2.2.1-0ubuntu1~24.04.3` and the kernel `6.8.0-147-generic` (`linux-image`, `linux-modules` and `linux-modules-extra` at `6.8.0-147.147`).

A site offers only the minors that are both in upstream's selectable list and complete in this table.

**When pins go stale.** Neither limit shows until a node install fails, so `k8s status`, `ubicloud-admin status` and `m2-checks k8s-site` warn ahead:
- **The signing key** (fingerprint `DE15B14486CD377B9E876E1A234654DA9A296436`) expires on **2026-12-29**. The warnings start 30 days before. From that day no minor is offered, and node creates, scale-ups and upgrades fail. The fix is a release that ships the refreshed key file and its sha256.
- **noble-updates** drops a superseded kernel or containerd, and the install then fails with apt finding no such version. A warning appears once the pins are more than 21 days old. The fix is a release with a refreshed `NOBLE` row.

**Images pulled by tag only** (no digest pinned):
- kubeadm's own images for the pinned patch: kube-apiserver, kube-controller-manager, kube-scheduler, kube-proxy, etcd, CoreDNS and pause;
- the pause image named by containerd's default configuration;
- `registry.k8s.io/metrics-server/metrics-server:v0.8.1`.

The CSI images are applied as tag plus digest on BYOH sites (`ByohK8sPins::IMAGE_DIGESTS`):
- `ubicloud/ubicsi:v0.16.0` (Docker Hub, so anonymous pull limits apply; that it was built from `kubernetes/csi` here is UNVERIFIED);
- `registry.k8s.io/sig-storage/csi-provisioner:v5.3.0`;
- `registry.k8s.io/sig-storage/csi-attacher:v4.9.0`;
- `registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.13.0`.

---

## 7. Placement and high availability

**The single-host rule.** VMs on two hosts with ULA IPv6 reach each other only over routes the operator runs between the hosts. Cross-host private networking is ROADMAP M10. So on a site where both of these hold:
- the site's `ula_underlay` is not `operator`;
- at least one host has a ULA `net6` (`fc00::/7`)

every node of a cluster goes on the host of its first control-plane node (`ByohKubernetesPlacement`). Then:
- the create form and the API refuse more than one control-plane node, because on one host it gives no real HA;
- the decision is recorded per cluster (`kubernetes_cluster.byoh_single_host`), so later nodes follow it whatever the site's hosts become;
- when that host stops accepting VMs, new nodes wait and page `ByohK8sClusterHost`. The page clears once the host accepts VMs again.

A site whose operator routes the ULA /64s between hosts (`site set NAME --ula-underlay operator`, before the cluster is created) or whose hosts have GUA IPv6 spreads nodes like upstream, and 3 control-plane nodes are allowed there. Multi-host clusters are UNVERIFIED.

**Headroom.** On single-host sites, cluster and node pool creation, and node pool resize, check the cores, memory (1G hugepages) and free public/nat addresses of the nodes plus one node of the largest size. An upgrade creates that extra node before it retires an old one. The check is advisory: the allocator still decides, and it does not count disk (§9).

**What a host failure means.** With every node on one host, losing that host loses the whole cluster until the host comes back, and loses every persistent volume if its disk is lost (§9). Keep application-level backups off the site.

---

## 8. Networks, firewalls and Service ingress

### 8.1 Service and pod networks

**The Service network** of a cluster is the site's `service_cidr4`, recorded per cluster when the cluster is created. kubeadm's default is `10.96.0.0/12`. When that overlaps the site's networks, `site set --kubernetes` stores the first free /16 instead. For example, the AWS underlay `10.98.0.0/16` lies inside `10.96.0.0/12`. The search order is `10.96.0.0/12`, `172.16.0.0/12`, `10.0.0.0/8`, `192.168.0.0/16`. The cluster DNS address is the tenth address of the Service network. A later `--k8s-service-cidr` applies to new clusters only. `site set` refuses any change to the underlay, overlay, `cp_source` or pools that would overlap an existing cluster's Service network.

**The pod network** is the cluster's private subnet, a /16:
- taken from the site's overlay (`--overlay`, for example `172.20.0.0/14`), else from upstream's private ranges;
- never overlapping the Service network, the underlay, `cp_source`, the pools or the project's other subnets in the site.

A /14 overlay holds four cluster /16s per project per site.

### 8.2 Firewalls and the service project

All node VMs live in the one service project, but each cluster has its own private subnet and firewalls:

| Firewall | Allows |
|---|---|
| Control-plane nodes (service project) | 22 from `CONTROL_PLANE_OUTBOUND_CIDRS`; 443 (the apiserver load balancer) from anywhere; everything within the cluster's subnet |
| Workers (service project) | 22 from `CONTROL_PLANE_OUTBOUND_CIDRS`; everything within the cluster's subnet; the ports of the cluster's `LoadBalancer` Services |
| The cluster's subnet (customer project) | upstream's customer firewall |

Nodes of different clusters do not reach each other's private addresses. On BYOH ULA hosts, VMs also answer on their ephemeral ULA to same-host VMs, and only firewalls govern that ([NETWORKING.md](NETWORKING.md) §7.4).

**Data-plane ingress.** BYOH has no data-plane ingress before `host_guard` (M7). With `--k8s-endpoint public`, the platform in front of the host (the AWS security group, a router, a firewall) must let 443 and the Service ports through to the node addresses. Opening those is the operator's decision. `--k8s-endpoint pool` keeps both on the site network.

### 8.3 `LoadBalancer` Services

A Service of `type: LoadBalancer` gets the services load balancer, which upstream builds into the member VMs' namespaces: each worker VM's address forwards the Service's ports to the healthy workers. On BYOH sites the Service's `status.loadBalancer.ingress` lists:
- an `ip` entry for every worker VM's address (per `--k8s-endpoint`);
- or, with a hostname suffix, the services name.

The ingress is written by the cluster's health check (§12), and it is rewritten when a worker's address changes. kube-proxy then also captures that worker address and port inside the cluster, which is intended.

Customer load balancers have no rates (§11).

---

## 9. Persistent volumes and node disks

### 9.1 What a persistent volume is here

Every cluster gets the `ubicsi` CSI driver (source in `kubernetes/csi`, manifests in `rhizome/kubernetes/manifests/ubicsi`). On BYOH sites its images are applied by tag and pinned digest (`ByohK8sPins::IMAGE_DIGESTS`).

| Property | Value |
|---|---|
| Storage class | `ubicloud-standard`, the cluster default |
| Provisioner | `csi.ubicloud.com` |
| Binding | `WaitForFirstConsumer`: the volume is created on the node where its first pod is scheduled |
| Access mode | `ReadWriteOnce` (CSI `SINGLE_NODE_WRITER`), mounted filesystems only; raw block volumes are refused |
| Filesystem | ext4 (default) or xfs |
| Expansion | not supported (`allowVolumeExpansion: false`) |
| Snapshots and clones | not supported |
| Reclaim policy | `Delete` |
| Volumes per node | at most 8 |
| Where the data is | a sparse file `/var/lib/ubicsi/<volume id>.img` on the worker node VM's own disk, attached as a loop device |
| Nodes that hold volumes | workers only; control-plane nodes never get a volume |

**A volume is node-local storage, not a network disk like EBS.** The data lives on one worker VM's disk, and that disk is a file on one BYOH host's storage device. A pod that uses the volume can only run on that worker.

### 9.2 What happens to the data

| Event | Result |
|---|---|
| The pod restarts or is deleted and recreated | It comes back on the same worker, with the data |
| The worker reboots | The data stays |
| A planned node replacement: a version upgrade, a node pool scale-down, or any other retire | Before the drain, the node marks each of its bound volumes `Retain`, so they are kept and not deleted (`KubernetesNodeNexus#retain_volumes`). When the pod is scheduled on another worker, that worker copies the volume file from the old node with rsync over SSH. The old node is deleted only after every copy has finished (`KubernetesNodeNexus#wait_for_copy`, within the 6-hour retire deadline) |
| The worker VM is destroyed outside a retire, or its host loses its disk | **The data is lost** |
| The cluster is deleted | Every volume is deleted with it |

A planned replacement needs room for the copies. If no other worker has a free volume slot and enough capacity (below), the pod stays Pending, the old node waits at `wait_for_copy`, and the retire deadline pages after 6 hours. For a scale-down, make sure the remaining workers can hold the volumes of the nodes that leave.

On sites where a cluster's nodes all stay on one host (the single-host placement rule), every volume of the cluster is on that one host. Losing the host loses every volume. Keep your own backups (application dumps, or a backup tool that copies to storage outside the site) for any data that matters.

### 9.3 How much a node can hold

Node pools created in the UI, the API or the `ubi` CLI cannot choose a disk size. Each node gets the default disk of its VM size, which is the smaller of the size's two disk options:

| Node size | Node disk |
|---|---|
| `standard-2` | 40 GiB |
| `standard-4` | 80 GiB |
| `standard-8` | 160 GiB |
| `standard-16` | 320 GiB |
| `standard-30` | 600 GiB |
| `standard-60` | 1200 GiB |

That one disk holds Ubuntu, the Kubernetes packages, the container images, the pods' ephemeral storage and logs, and the volume files. The driver offers a worker's capacity to the scheduler as:

```
free space of /var/lib/ubicsi
  - space promised to volumes but not yet written (the holes of the sparse files)
  - volumes being created that are not staged yet
  - RESERVE_PERCENT of the disk
```

Two per-cluster settings bound it:

| Setting | Default | Allowed | Meaning |
|---|---|---|---|
| `DISK_LIMIT_GB` | 10 | 10-300 | Largest single volume, in GiB (the driver counts 1 GB as 1024³ bytes). A claim for more fails with "exceeds maximum allowed size" |
| `RESERVE_PERCENT` | 20 | 10-50 | Share of the node disk kept free for the system, images and ephemeral storage, so full volumes do not push the node into DiskPressure |

Rough guide, an estimate that has not been measured on a BYOH node (UNVERIFIED): Ubuntu, the Kubernetes packages and the system images take about 6-10 GiB. A `standard-2` worker then offers about 40 - 8 - 8 (20% reserve) = roughly 24 GiB to volumes, and with the default limit that is two full 10 GB volumes plus room for images. For databases or other stateful workloads, choose `standard-8` or larger, and raise `DISK_LIMIT_GB` to match.

Customers cannot change these settings. The operator sets them per cluster from the console (`sudo ubicloud-admin console`):

```ruby
kc = KubernetesCluster["kc..."]
kc.set_csi_disk_limit_gb(100)    # largest volume, GiB (10-300)
kc.set_csi_reserve_percent(15)   # nil restores the default
```

The cluster then rewrites the `ubicsi-config` ConfigMap and restarts the CSI workload that reads the setting (the provisioner for these two, the node plugin for `EXTERNAL_ENDPOINTS`). Existing volumes keep their size.

### 9.4 Host storage

Every node's disk is a volume on the host's storage devices at its full size: the allocator subtracts it from `available_storage_gib`. Control-plane nodes take the cluster's node size and workers their node pool's, so the two can differ. Plan for the sum of every node's default disk (the table above), plus the default disk of the largest node size in the cluster for the extra node an upgrade adds while it replaces each node. For example, a cluster of one `standard-2` control-plane node and two `standard-2` workers needs 3 × 40 GiB plus 40 GiB. With a `standard-8` control plane and the same workers it needs 160 + 2 × 40 GiB, plus 160 GiB for the extra node: 400 GiB.

The headroom check that runs when a cluster or node pool is created on a single-host site counts cores, memory and IPv4 addresses, **not disk**. When the host lacks disk, the cluster is accepted, and its nodes then wait with "no space left on any eligible host" ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) §3). Check free disk first: `SELECT name, available_storage_gib FROM storage_device WHERE vm_host_id = '<host uuid>' AND enabled;`. One node's disk must fit on one device.

### 9.5 The CSI mesh check

Each node's CSI plugin also checks that it reaches the other nodes' CSI pods and the endpoints in the `EXTERNAL_ENDPOINTS` setting (default `ipv4.google.com:443`). With the scoped monitor running (`MONITOR_RESOURCE_TYPES` includes `KubernetesNode`), a node that fails the check moves to `unavailable` and pages after 15 minutes. On a site whose egress cannot reach the default endpoint, set one it can reach:

```ruby
KubernetesCluster["kc..."].set_csi_external_endpoints("deb.debian.org:443")
```

---

## 10. etcd snapshots and restore

Upstream backs etcd up to blob storage (`EtcdBackupNexus`), which BYOH sites lack. There it naps at `setup_blob_storage` without paging, which is harmless. BYOH clusters get local snapshots instead.

**On the node.** Every BYOH node gets `ubicloud-etcd-snapshot.timer` (`kubernetes/bin/etcd-snapshot install-timer`). The timer runs only where kubeadm's etcd static pod runs, which means control-plane nodes.
- **What it saves.** Hourly, it saves `etcdctl snapshot save` into `/var/lib/ubicloud-etcd-snapshots`, and keeps the newest 24.
- **Which etcdctl.** It is the one in the running etcd container, run through `crictl exec`, so its version matches the pinned Kubernetes.
- **Limit.** These snapshots live on the node VM's own disk, so they go when the node goes.

**Off the node.** Copy a fresh snapshot to the control plane:

```bash
sudo ubicloud-admin k8s etcd-snapshot --cluster kc... [--keep 24] [--max-bytes N]
```

What the command does:
1. It takes a new snapshot on the cluster's first active control-plane node.
2. It streams the snapshot over SSH and checks the size and sha256 the node reported. The node is the tenant's, so nothing it prints is trusted. A snapshot above 8 GiB is refused (raise it with `--max-bytes N`), and so is one the directory has no room for.
3. It writes `/var/lib/ubicloud/etcd-snapshots/<cluster ubid>/etcd-snapshot-<UTC time>-<vm ubid>.db` with a `.sha256` file, mode 0600, and keeps the newest N.
4. The next `ubicloud-admin backup now` (or the backup timer) encrypts the directory into `<timestamp>/etcd-snapshots.tar.age` ([OPERATIONS.md](OPERATIONS.md) §6.1).

**The file holds every Secret of the cluster.** Treat it as you treat the backups.

Run it on a schedule, for example from a root cron entry, for clusters that matter. **A single-control-plane cluster whose node VM is lost loses everything after the last snapshot that was copied off the node.**

**Restore (manual runbook, UNVERIFIED).** No restore has been run on a BYOH cluster. The outline follows the upstream Kubernetes procedure ("Operating etcd clusters for Kubernetes", restoring from a snapshot) for a kubeadm control plane whose node is intact but whose etcd data is lost or bad:
1. Pick a snapshot:
   - one of the node's own, in `/var/lib/ubicloud-etcd-snapshots`;
   - or a copy from the control plane, sent to the node from `ubicloud-admin console` (the node is `KubernetesCluster["kc..."].sshable`). Check it against its `.sha256`.
2. On the node, move `/etc/kubernetes/manifests/kube-apiserver.yaml` and `etcd.yaml` out of the directory, and wait until `crictl ps` shows neither container.
3. Move `/var/lib/etcd` aside. Run `etcdutl snapshot restore <file> --data-dir /var/lib/etcd` with the `etcdutl` of the same etcd image version, for example through `ctr -n k8s.io run` of that image with `/var/lib` mounted.
4. Move both manifests back, then check `kubectl get nodes` and the workloads.

A cluster whose only control-plane VM is gone cannot be restored in place. Create a new cluster and restore the workloads from your own backups.

---

## 11. Billing and quotas

| Resource type | Family | Billed for |
|---|---|---|
| `KubernetesControlPlaneVCpu` | `standard` (`burstable` for burstable sizes) | each control-plane node's vCPUs |
| `KubernetesWorkerVCpu` | `standard` (`burstable`) | each worker's vCPUs |
| `KubernetesWorkerStorage` | `standard` | each worker's disk, in GiB |

- **Who pays.** The records belong to the customer's project, under the cluster's name, at the site's rates (`bin/byoh-location rates`, the `BILLING_RATES_EXTRA_DIR` overlay). A retiring node is billed until it is deleted, after its drain and any volume copies (§9.2; a copy that cannot finish keeps it billed past the 6-hour retire deadline, which only pages): the records are rewritten only when a node finishes provisioning or is destroyed, so nothing changes them when a retire starts.
- **What is not billed.** The node VMs themselves, their IPv4 addresses and their disks are in the non-billable service project, so they produce no VM or IPv4 records. Customer load balancers have no rates.
- **Rates must be loaded.** `site set --kubernetes` refuses while a Kubernetes rate is missing. Web, respirate and monitor load the rates at start, which `site rates` handles by restarting them; a development control plane restarts them by hand. Until web has loaded them, the site is left out of the location lists.
- **Quota.** `KubernetesVCpu` counts 2 vCPUs per control-plane node plus every worker's vCPUs. The default limits are upstream's: 16, 32 for a new project, 256 for a verified one.

---

## 12. Health checks, monitor and metrics

These checks run in `bin/monitor` (`ubicloud-monitor`), which BYOH keeps off by default because of the host health checks (M9). `k8s enable` scopes it to `LoadBalancerVmPort,KubernetesCluster,KubernetesNode` ([OPERATIONS.md](OPERATIONS.md) §9.1).

| Type | What it does | Without it |
|---|---|---|
| `LoadBalancerVmPort` | Health of each load-balancer port on each VM: the apiserver port on control-plane VMs, each Service port on workers | Ports stay down: no Service traffic, and the kubeconfig cannot prefer a control-plane VM that answers |
| `KubernetesCluster` | Notices changed `LoadBalancer` Services and starts the sync that opens their ports and writes their ingress; pages `KubernetesClusterPVMigrationStuck` | Services stay pending (no ingress) |
| `KubernetesNode` | The CSI mesh check: a node that fails it goes `unavailable` and pages (§9) | No node health |

**Metrics.** BYOH sites run no VictoriaMetrics, so the cluster's metrics tab and API answer "Metrics are not available on this site, which runs no metrics store; use kubectl top or monitoring inside the cluster". metrics-server is installed, so `kubectl top` works. An operator who sets up a VictoriaMetrics store (`victoria_metrics_endpoint_override`, or a VictoriaMetrics resource in the service project) gets the charts back. That setup is UNVERIFIED on BYOH.

---

## 13. Turning it off

- **One site.** `sudo ubicloud-admin site set byoh-site1 --no-kubernetes`. No new cluster can be created there. Existing clusters keep running; the opt-out does not block scaling, upgrading or deleting them.
- **The whole control plane.** `sudo ubicloud-admin k8s disable`.
  - **It refuses** (exit 2) while any cluster exists or any site offers Kubernetes.
  - **What it removes.** `KUBERNETES_SERVICE_PROJECT_ID`, `KUBERNETES_BYOH_ONLY`, and the monitor types `KubernetesCluster` and `KubernetesNode`.
  - **What it keeps.** `LoadBalancerVmPort` stays in `MONITOR_RESOURCE_TYPES`, because plain load balancers need it for target health too. The scoped monitor therefore keeps running; remove the type yourself (`ubicloud-admin env set MONITOR_RESOURCE_TYPES`) if no load balancer needs it. `Type:metrics` entries also stay. With no type left, the key is removed and `ubicloud-monitor` is disabled and stopped.
  - **The service project stays**, and a later `enable` reuses it.

  Development layout: `packaging/bin/ubicloud-admin --dev k8s disable` prints the `.env.rb` lines to remove.

---

## 14. Limits, and what later milestones add

| Limit (phase 1) | Why | Fixed by |
|---|---|---|
| One host per cluster on ULA sites; one control-plane node there, so no HA | No cross-host private networking on ULA hosts | ROADMAP M10 (WireGuard underlay mesh, `ula_underlay: mesh`), or the operator routing the ULA /64s (`ula_underlay: operator`) |
| No stable apiserver address; re-download the kubeconfig after a control-plane change | The kubeconfig names a current control-plane VM | ROADMAP M7: a load-balancer-owned address (VIP) |
| The cluster-admin token in the kubeconfig never expires | Upstream's `k8s-access` service-account token | Token rotation (ROADMAP M7) |
| Volumes are node-local | ubicsi stores loop files on the worker's disk | A network block store (not planned) |
| Local etcd snapshots only; manual restore | No blob storage | ROADMAP M12 (object storage, then upstream's `EtcdBackupNexus`) |
| Nodes install on first boot | No machine-image store for `kubernetes-*` images | ROADMAP M12 (machine images; `BuildNodeImage`) |
| No metrics charts | No VictoriaMetrics on BYOH sites | ROADMAP M9 |
| Only the minors pinned in the release; the key expires 2026-12-29 | Every download is pinned | A release with refreshed pins (§6) |
| Some images by tag (§6) | Not pinned yet | More `IMAGE_DIGESTS` |
| `kvm` hosts only | Nodes are `standard` VMs | §15 |
| Host health (`unavailable`) is not watched by the scoped monitor | The VmHost checks stay off until the F5 soak | ROADMAP M9 |
| No data-plane ingress filtering on the host | No `host_guard` | ROADMAP M7 |

Fixed on `k8s-byoh` along the way, all spec-tested and UNVERIFIED live:
- **The load-balancer DNS bug.** A load-balancer membership change rebuilt a VM's NAT without the port-53 SNAT, which broke guest DNS on IPv6-less hosts ([NETWORKING.md](NETWORKING.md) §4.7, ROADMAP M7).
- **The namespace ULA return route,** for same-host VM-to-VM IPv6 ([NETWORKING.md](NETWORKING.md) §7.4, ROADMAP M10).

---

## 15. PVM and container tiers: design note

Not built: phase 1 refuses lower-tier sizes for clusters ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) §3), and nodes are `standard` VMs on `kvm` hosts. What each tier would need:

**PVM (`pvm-*`, [NO_KVM.md](NO_KVM.md) §6).** A PVM VM boots the location's pinned guest kernel directly (`--kernel vmlinux`), on `ubuntu-noble` only, so the first-boot install fits.
- **Kernel.** The install must skip the kernel pin and its restart, because the guest kernel is the location's, not a package.
- **What the guest kernel must offer:**
  - cgroup v2 with the controllers kubelet needs (cpu, memory, pids, cpuset);
  - overlayfs for containerd;
  - netfilter with conntrack, nat and the `nf_tables` or `iptables` backends kube-proxy uses;
  - `br_netfilter`;
  - veth and bridge for the CNI.

  These are config options of the guest kernel build, checked through `--pvm-guest-config`. kube-proxy in `nftables` mode avoids the `ip_tables` modules.
- **Tenancy.** The tier is single-project per location, which fits a cluster only if the service project is that one project. That is a policy change: today the service project holds every customer's nodes.

**Container (`container-*`, [NO_KVM.md](NO_KVM.md) §5).** A node would be an LXC system container sharing the host kernel.
- **Kernel modules.** containerd, the CNI and kube-proxy would run nested inside LXC with no kernel modules of their own. The host would have to load `overlay`, `br_netfilter`, `nf_conntrack` and the nftables modules, and kube-proxy would likely need `nftables` mode.
- **Privilege.** kubelet needs a writable cgroup v2 subtree and `/dev/kmsg`. That most likely means a privileged or specially delegated container and an idmap that lets containerd create its own user namespaces.
- **Isolation.** That weakens isolation further than the tier's current model, which is already a shared kernel.

Both need their own real-machine gate before any site offers them.

---

## 16. Testing on real infrastructure

`scripts/byoh/test/real/k8s-e2e.sh` is the real-run script. It refuses to do anything without `BYOH_REAL_E2E=1`, and while no version is pinned.
- **Where.** It runs on the control plane, against a site with a `kvm` host at `accepting` and at least four free public or nat addresses.
- **Machines.** `scripts/byoh/test/aws-e2e` launches such a host as the opt-in role `k8s`: an m8i.4xlarge with nested KVM and five secondary IPs, each with an EIP.
- **Phases.** In order: preflight, k8s-enable, location, create, wait-running, kubeconfig, show, nodes-ready, deploy, service-lb, pvc, upgrade, scale, etcd-snapshot, billing, destroy and teardown.
- **What it checks beyond the cluster's life.** `KUBERNETES_BYOH_ONLY` as the API applies it (a cluster in eu-central-h1 is refused, and no upstream location is offered); that every node booted `ubuntu-noble`, runs the pinned kernel and containerd package and has `ubicloud-etcd-snapshot.timer` enabled (read over SSH by `m2-checks k8s-cluster --probe`); the apiserver's version against the pinned patch; and, on a packaged control plane, that `ubicloud-admin backup now` archives the pulled snapshot as `etcd-snapshots.tar.age`.
- **Report.** `var/k8s-e2e/k8s-e2e-report.txt`.
- **Never covered.** The report always ends with what the script never covers: multi-host clusters, a 3-node control plane, a node failure, an etcd restore, the hourly snapshot timer firing, the web UI, the hostname-suffix mode and `ubicloud-admin k8s dns`, the ULA return route, metrics-server (`kubectl top`) and the metrics notice, the public endpoint without `K8S_E2E_PUBLIC=1`, and the upgrade while only one minor is pinned.

```bash
BYOH_REAL_E2E=1 K8S_E2E_SITE=byoh-site1 K8S_E2E_PROJECT=pj... \
  UBI_TOKEN=pat-... UBI_URL=https://api.cloud.example.com/cli \
  scripts/byoh/test/real/k8s-e2e.sh all
```

The settings are in the script's header (`--help`). It has run only against stubs (`scripts/byoh/test/k8s-e2e-stubs.sh`).
