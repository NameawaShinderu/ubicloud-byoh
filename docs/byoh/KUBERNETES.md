# Managed Kubernetes on BYOH sites

Upstream Ubicloud's managed Kubernetes (clusters, node pools, kubeconfig, a services load balancer and the `ubicloud-standard` storage class) runs on BYOH sites that opt in. Phase 1 covers KVM-tier hosts only.

Nothing in this guide has run on a real site yet. Every runtime statement is UNVERIFIED until the real-run script `scripts/byoh/test/real/k8s-e2e.sh` passes on AWS.

The operator and customer paths, the endpoint model and the other limits are added to this guide with the rest of the phase 1 docs. This section covers storage, because storage behaves differently from what a managed Kubernetes service like EKS leads people to expect.

---

## Persistent volumes and node disks

### What a persistent volume is here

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

### What happens to the data

| Event | Result |
|---|---|
| The pod restarts or is deleted and recreated | It comes back on the same worker, with the data |
| The worker reboots | The data stays |
| A planned node replacement: a version upgrade, a node pool scale-down, or any other retire | Before the drain, the node marks each of its bound volumes `Retain`, so they are kept and not deleted (`KubernetesNodeNexus#retain_volumes`). When the pod is scheduled on another worker, that worker copies the volume file from the old node with rsync over SSH. The old node is deleted only after every copy has finished (`KubernetesNodeNexus#wait_for_copy`, within the 6-hour retire deadline) |
| The worker VM is destroyed outside a retire, or its host loses its disk | **The data is lost** |
| The cluster is deleted | Every volume is deleted with it |

A planned replacement needs room for the copies. If no other worker has a free volume slot and enough capacity (below), the pod stays Pending, the old node waits at `wait_for_copy`, and the retire deadline pages after 6 hours. For a scale-down, make sure the remaining workers can hold the volumes of the nodes that leave.

On sites where a cluster's nodes all stay on one host (the single-host placement rule), every volume of the cluster is on that one host. Losing the host loses every volume. Keep your own backups (application dumps, or a backup tool that copies to storage outside the site) for any data that matters.

### How much a node can hold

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

### Host storage

Every node's disk is a volume on the host's storage devices at its full size: the allocator subtracts it from `available_storage_gib`. Control-plane nodes take the cluster's node size and workers their node pool's, so the two can differ. Plan for the sum of every node's default disk (the table above), plus the default disk of the largest node size in the cluster for the extra node an upgrade adds while it replaces each node. For example, a cluster of one `standard-2` control-plane node and two `standard-2` workers needs 3 × 40 GiB plus 40 GiB. With a `standard-8` control plane and the same workers it needs 160 + 2 × 40 GiB, plus 160 GiB for the extra node: 400 GiB.

The headroom check that runs when a cluster or node pool is created on a single-host site counts cores, memory and IPv4 addresses, **not disk**. When the host lacks disk, the cluster is accepted, and its nodes then wait with "no space left on any eligible host" ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) §3). Check free disk first: `SELECT name, available_storage_gib FROM storage_device WHERE vm_host_id = '<host uuid>' AND enabled;`. One node's disk must fit on one device.

### The CSI mesh check

Each node's CSI plugin also checks that it reaches the other nodes' CSI pods and the endpoints in the `EXTERNAL_ENDPOINTS` setting (default `ipv4.google.com:443`). With the scoped monitor running (`MONITOR_RESOURCE_TYPES` includes `KubernetesNode`), a node that fails the check moves to `unavailable` and pages after 15 minutes. On a site whose egress cannot reach the default endpoint, set one it can reach:

```ruby
KubernetesCluster["kc..."].set_csi_external_endpoints("deb.debian.org:443")
```
