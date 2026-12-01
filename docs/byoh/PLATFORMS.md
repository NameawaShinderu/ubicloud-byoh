# BYOH platforms: compatibility and host preflight

This page answers two questions:
1. Will a given machine work as a BYOH data-plane host (VmHost)?
2. Which known bugs block which platforms, and where is each fix planned?

Readers: operators deciding where to run a host, and developers fixing the gaps.

Base: branch `byoh-driver` at e6f5e328e. `origin/main:` means upstream Ubicloud. Line numbers are hints; re-read the file before relying on one.

## Tags

| Tag | Meaning |
|---|---|
| **[TODAY]** | True of the code or the live deployment now |
| **[FIXED &lt;commit&gt;]** | Fixed by a commit already on `byoh-driver` |
| **FIXED IN M2** | Fixed by a commit of milestone M2 (built on branch `m2-network`, merged into `byoh-driver`; [VERIFY.md](VERIFY.md)) |
| **[PLANNED NET-Pn]** | Owned by phase *n* of the networking plan ([NETWORKING.md](NETWORKING.md) §14, where it is written `Pn`) |
| **[PLANNED CMP-Pn]** | Owned by phase *n* of the compute plan ([COMPUTE.md](COMPUTE.md) §12, where it is written `Pn`) |
| **[PLANNED F*n*]** | Owned by this page's fix group F*n* (section 5), with no networking or compute phase |
| **[no-kvm]** | Part of the virtualization ladder (milestone MV in [ROADMAP.md](ROADMAP.md), built on branch `no-kvm` and merged into `byoh-driver`; design and status in [NO_KVM.md](NO_KVM.md)) |
| **UNVERIFIED** | Not proven in code or on a live host |

Preflight checks are numbered **PF1–PF21** on this page so they do not clash with phase numbers. They are the checks P1–P21 of the portability plan.

Networking and compute rules are not repeated here. Where a finding belongs to one of those designs, this page names the phase and stops. [ROADMAP.md](ROADMAP.md) §3 says which milestone (M0-M12) carries each phase and fix group.

See also: [ROADMAP.md](ROADMAP.md) · [NETWORKING.md](NETWORKING.md) · [COMPUTE.md](COMPUTE.md) · [QUICKSTART.md](QUICKSTART.md).

---

## 1. Hard requirements

These are the rules a host must meet **today**. The right-hand column shows how a planned change relaxes or tightens the rule.

| Requirement | How to check | Why (code) | Changes later |
|---|---|---|---|
| Ubuntu 24.04, x86_64 or aarch64 | `lsb_release -rs`; `uname -m` | `wait_prep` sets `accepts_slices = (os == "ubuntu-24.04")`; LearnOs | none |
| KVM present | `test -c /dev/kvm` and `vmx` or `svm` in `/proc/cpuinfo` | cloud-hypervisor needs it. `scripts/byoh/bootstrap-data-plane.sh` refuses the host before registration, and PrepHost aborts with the same reason after it (`rhizome/host/lib/kvm_check.rb`, [FIXED 05f1eefb2]). A VPS without nested virtualization fails here | [no-kvm] `bin/byoh-virt probe` names the cause and the platform's fix; a host registered on the `container` or `emulated` tier needs no KVM (PF-V rows, section 6.2) |
| 1 GiB hugepage CPU flag (x86) | `grep -qw pdpe1gb /proc/cpuinfo` | dedicated VMs are backed by 1G hugepages (`prog/setup_hugepages.rb:16`) | not needed for a `flexible` profile host [PLANNED CMP-P1]; not needed on a `container`, `pvm` or `emulated` host [no-kvm] ([COMPUTE.md](COMPUTE.md) §9a) |
| RAM ≥ 14 GiB (16+ recommended) | sum of `dmidecode -t memory` sizes | hugepages = `total_mem_gib*42/43 - 5` (`prog/setup_hugepages.rb:14`); the smallest slice books 8 | `flexible` profile uses 0 hugepages, so smaller hosts become usable [PLANNED CMP-P1] |
| DIMM sizes readable | `dmidecode -t memory \| grep -E '^\s+Size: [0-9]'` | LearnMemory sums kB/MB/GB/TB sizes and rounds down to whole GiB; with no SMBIOS memory device it uses `MemTotal` rounded up. Only an unknown unit fails (`prog/learn_memory.rb`) [FIXED IN M2] | none |
| ≥ 2 physical cores **beyond** CPUs 0-1 | `lscpu -e` | CPUs 0-1 are marked `spdk` on every host with ≤ 64 CPUs (`model/vm_host.rb:173-178`, `prog/vm/host_nexus.rb:154-160`), even though SPDK is never installed | generic hosts get 0 IO CPUs [PLANNED CMP-P0 step 3] |
| Uniform threads per core, all CPUs online | `lscpu -Jy -e=CPU,SOCKET,CORE,ONLINE` | `fail "BUG" unless r.zero?` (`model/metal/vm.rb:29-30`); offline CPUs were counted (`prog/learn_cpu.rb`) | [FIXED IN M4 F4] for BYOH hosts: only online CPUs are learned, and mixed thread counts count every CPU as a core, so the topology divides. Preflight warns on offline CPUs (PF8) and fails a hybrid CPU unless accepted (`PF8-hybrid`). Other hosts keep upstream's rule |
| cgroup v2 with `cpuset` | `stat -fc %T /sys/fs/cgroup`; `/sys/fs/cgroup/cgroup.controllers` | VM slices (`rhizome/host/lib/slice_setup.rb`) | none |
| GRUB boot with a `GRUB_CMDLINE_LINUX="..."` line | `/etc/default/grub` | hugepage args are appended with `sed` (`prog/setup_hugepages.rb:16`). The `sed` exits 0 even when nothing matches | [PLANNED F3] |
| `/var/storage` on ext4 or xfs | `findmnt -no FSTYPE --target /var/storage` | btrfs/ZFS made `write_through_device?` raise `ENOENT` on every VM prep (`rhizome/host/lib/storage_volume.rb:434-450`) | rescue [FIXED IN M4 F6]; host preflight still refuses ZFS and fails btrfs unless accepted (PF10) |
| Root SSH from the control plane with the registration key | `ssh -o BatchMode=yes root@<host> true` | `bootstrap_rhizome` | since M4 `host add` installs the key over the operator's login and checks the root login (PF2), pinned to the host keys |
| Outbound HTTPS (github.com, cloud-images.ubuntu.com) and HTTP (cloud-images-archive.ubuntu.com) | `curl -sfI`; `curl -sfIL` on a pinned image URL | PrepHost downloads cloud-hypervisor and htcat; boot images download from the internet, and the pinned Ubuntu releases redirect to the archive host over plain HTTP | none |
| No other firewall manager on the host | `systemctl is-active docker ufw tailscaled k3s libvirtd` | every reload of `/etc/nftables.conf` (Ubuntu default starts with `flush ruleset`) wipes their rules (`rhizome/host/bin/setup-nftables.rb:42-50`) | [PLANNED NET-P2] with `host_guard` (milestone M7); fix not designed yet. Since M4 preflight fails each active one (`PF16-<service>`, acceptable) |
| Pool IPs delivered to the host but **not** configured on it | `ip -br -4 addr` shows only the host's own address | if the host owns a pool IP, it answers for the VM | networking contract C5 [PLANNED NET-P2]; since M4 preflight fails a pool that holds the uplink IP, the main IP or the gateway (PF17, never acceptable) and warns on a multi-address cloud-init netplan (`PF17-netplan`) |

---

## 2. Per-platform notes

"Network shape" uses the `delivery` + `exposure` terms from `docs/byoh/NETWORKING.md` §3. Networking setup steps for each platform live there (§9), not here.

| Platform | Status [TODAY] | Compute / KVM | Disk and health checks | Network shape (see NETWORKING §9) | Blockers today | Fix hint on failure |
|---|---|---|---|---|---|---|
| **AWS, nested virt (m8i/c8i/r8i)** | **Validated** in ap-south-1 (m8i.2xlarge: host `accepting` in ~4 min, VM create/destroy, reboot recovery, EIP ingress, egress, DNS) | `cpu_options.nested_virtualization = "enabled"`, AWS provider ≥ 6 [FIXED 003f2800d] | EBS has only `nvme-Amazon_Elastic_Block_Store_*` by-id links. IO limits now fall back to the path [FIXED e6f5e328e]. Upstream's health checks resolve a bogus device and fail SMART and clocksource checks; since M4 a BYOH host's checks allow for EBS (F5), but the 24-hour soak (VERIFY.md G-M4-3) has not run: leave `bin/monitor` off until it has | `fabric` + `nat` (ENI secondary IP + EIP) | UI shows the 10.98.x address, not the EIP (NH-5) [PLANNED NET-P1]; IMDS hop limit absent [PLANNED NET-P2] | use an m8i/c8i/r8i type with nested virt, or `.metal` |
| **AWS `.metal`** (m5d.metal) | Validated earlier (tag `aws-mumbai-working-v1`) | native VT-x | Instance store NVMe has `nvme-eui` links; EBS root as above. Extra instance-store disks are ignored (STOR-3) | as above | as above | — |
| **AWS without terraform** (`aws-routed-network-setup.sh`) | **Broken** | — | — | as above | cloud-init puts pool IPs back on the NIC at the bootstrap reboot (OPS-5). The script is retired at NET L10 | use `terraform/aws-byoh` |
| **GCP** | UNVERIFIED (never run) | `--enable-nested-virtualization` (N2/C3) | PD disks: same by-id and SMART caveats as EBS | `routed` (protocol forwarding) + `public`, or alias `fabric` + `internal` (NETWORKING §9.7) | same as AWS nested; guest agent must not add pool IPs locally | `gcloud ... --enable-nested-virtualization` |
| **Azure** | UNVERIFIED (never run) | Dv3/Ev3 or newer with nested virt | same caveats as EBS (UNVERIFIED) | `fabric` + `nat`; IPv6 `ula` (NETWORKING §9.8) | same as AWS nested | pick a nested-virt-capable size |
| **Proxmox guest** | Supported with caveats, UNVERIFIED (never run). Recipe: [recipes/proxmox.md](recipes/proxmox.md); runbook: [SETUP_PROXMOX.md](SETUP_PROXMOX.md). The old automated deploy scripts were deleted in M4 | CPU type `host` (gives `vmx` and `pdpe1gb`). Memory a multiple of 1024 MiB (OPS-16; required on builds without a0259a997) | virtio `vd*` disks have no `wwn-` link or SMART; F5's BYOH checks allow for that since M4 (soak G-M4-4 not run). Extra disks: dedicated virtual disks given to `host add --storage-disk` before the host is added. **Never mount a new disk over `/var/storage` after registration** (OPS-9) | `onlink` + `internal` (no public block) or `onlink` + `nat` (pfSense 1:1). One NIC on vmbr1; Proxmox NIC firewall / ipfilter off (UNVERIFIED default) | none known; the old `04-register-host.sh` (OPS-1, OPS-11) was deleted in M4. Preflight refuses the node itself (PF16-pve) and a `kvm64` CPU model (PF3) | `qm set <id> --cpu host` |
| **Homelab mini PC / desktop** | Supported; a hybrid CPU only with `--accept-check PF8-hybrid` (M4) | Enable VT-x/AMD-V in BIOS. Intel 12th-14th gen and Core Ultra (P+E cores) failed every VM with `BUG` (HW-6/VR-3); since M4 a BYOH host counts every CPU as a core and VMs boot, with uneven core speeds (UNVERIFIED on hybrid hardware) | SATA/NVMe usually have `wwn-`/`nvme-eui` links. Ubuntu's default LVM root has only `dm-uuid` links: IO limits work [FIXED b13872889]; since M4 the BYOH health checks walk LVM down to the disk (F5; soak G-M4-5 not run) | `onlink` + `internal`, `routed` via router static route, or the tunnel recipe (NETWORKING §9.3-9.4) | Docker/Tailscale rules get flushed (NH-6; preflight PF16) | disable E-cores in BIOS or accept PF8-hybrid; bind the GPU's IOMMU group to `vfio-pci`; stop other firewall managers ([recipes/homelab.md](recipes/homelab.md)) |
| **Bare metal, rented** (Hetzner, OVH, Leaseweb) | Supported (upstream's native shape) | native | `wwn-`/`nvme-eui` links and SMART work. Mount extra disks at `/var/storage/devices/<name>` (`UUID=` in fstab) **before** registration (STOR-3) | `routed` + `public`; OVH routed mode only; vSwitch is `onlink` (NETWORKING §9.5) | management IP inside a declared block is self-blocking (NH-1) [PLANNED NET-P0/P1] | enable VT-x/AMD-V |
| **Colo with BGP / static routes** | Supported (UNVERIFIED end to end) | native | as bare metal | `routed` + `public`, a per-host block and a routed /64 (NETWORKING §9.6). FRR on the host is operator-owned | as bare metal | — |
| **SMT off (`nosmt`) or offlined CPUs** | Supported on BYOH hosts since M4 (F4); not on other hosts | only online CPUs are learned; mixed thread counts count every CPU as a core (HW-7/VR-8) | — | — | hosts learned before M4 keep their old rows: re-register | — |
| **Any host also running Docker, ufw, Tailscale, k3s, libvirt** | **Not recommended** | — | — | — | `flush ruleset` on VM create/destroy wipes their rules (NH-6) | dedicate the host |

---

## 3. Already fixed on `byoh-driver`

| Commit | What it fixes | Findings it closes | What it does **not** fix |
|---|---|---|---|
| **971a3d608** (backport of upstream 7191118e6) | Per-VM dnsmasq used only IPv6 upstreams, so guests on IPv6-less hosts (AWS VPC, homelab, Proxmox) had no DNS. Now one upstream per family, with a netns SNAT of port-53 traffic to the VM's IPv4 (`rhizome/host/lib/vm_setup.rb:406-407`) | DNS half of NH-3, **for VMs that have an IPv4** | VMs **without** IPv4 still forward only to IPv6 upstreams and have no egress (NH-3) [PLANNED NET-P6]. Existing VMs converge only on recreate. `prog/vnet/update_load_balancer_node.rb` rebuilds the netns NAT without these rules, so adding or removing a VM from a load balancer breaks its DNS again (networking critic, item 1) [PLANNED NET-P2] |
| **003f2800d** | `terraform/aws-byoh`: nested-virt data plane (no `.metal` needed); cloud-init no longer puts ENI secondary IPs on the host NIC (`/etc/cloud/cloud.cfg.d/99-ubi-byoh-no-secondary-ips.cfg`, netplan strip, `ip addr del`) | OPS-5 on the **terraform** path only | the non-terraform `aws-routed-network-setup.sh` path (OPS-5); `systemctl reload ssh` under `set -eu` still runs before the cleanup (`terraform/aws-byoh/user-data-data.sh:29,47`), so a reload failure skips it (OPS-6, UNVERIFIED at runtime) |
| **b13872889** (upstream cherry-pick) | `persistent_device_id` accepts `dm-uuid-` links, so IO limits work on LVM/device-mapper storage | IO-limit prep failure on LVM hosts (not a numbered finding) | health checks on LVM (STOR-1/CP-3) |
| **e6f5e328e** | `persistent_device_id` falls back to the storage path when no stable by-id link exists; systemd resolves the path to the backing disk (`rhizome/host/lib/storage_volume.rb:271-294`). Before this, every VM with IO limits (all burstable sizes) failed `setup-vm prep` with "No persistent device ID found" on EBS, virtio and WWN-less SCSI | IO-limit prep failure on EBS/virtio/SCSI. This is the storage half of F5's last bullet | the control-plane side: `StorageDevice.convert_device_name_to_device_id` (`model/storage_device.rb:24-33`) and the health checks in `model/vm_host.rb:287-294,351-361,393` (STOR-1/CP-3) |

---

## 4. Ranked findings and status

Duplicates are merged; the canonical ID comes first. Severity is for BYOH hosts. "Owner" says which plan fixes it.

| # | Sev | IDs | Where | Platforms hit | Symptom | Owner | Status |
|---|---|---|---|---|---|---|---|
| 1 | blocker | NH-1, OPS-2 | `prog/setup_nftables.rb:7`; `model/address.rb:35`; `lib/byoh_registration.rb:155-164`; `lib/hosting/generic_apis.rb:46` | LAN/Proxmox/homelab, bare-metal /29 that contains the main IP | host IP lands in the blocked set, so SSH from the control plane is dropped; host IP or gateway can be given to a VM | F7 → NET-P0 (upstream host-address exclusion) + NET-P1 (validation, reserved rows) | OPEN |
| 2 | blocker (≤ 2 cores) / major | CP-1, HW-1, VR-1 | `prog/vm/host_nexus.rb:154-160`; `model/vm_host.rb:173`; `scheduling/allocator.rb:511-519`; `prog/vm/metal/nexus.rb:90-91` | all hosts ≤ 64 CPUs; live m8i | `failed to allocate cpus`, VM stuck in `creating`; a 2-core host never places a VM | F1 → CMP-P0 steps 2-3 | OPEN |
| 3 | major | HW-2, CP-2, VR-2 | `scheduling/allocator.rb:214,221,304-305,476-506` | all; 16 GiB hosts after 1 VM | `Sequel::CheckConstraintViolation hugepages_allocation_limit`, VM stuck in `creating` | F2 → CMP-P0 step 4 (with compute critic holes 1-2) | OPEN |
| 4 | major | STOR-1, CP-3 | `model/storage_device.rb:24-33`; `prog/learn_storage.rb:16,35-43`; `model/vm_host.rb:286-296,351-361,383-394` | EBS, PD, virtio, WWN-less sd*, LVM, `/dev/root`; non-tsc guests | once `bin/monitor` runs: `failed smartctl check`, `unexpected clock source`, host flaps to `unavailable` and pages | F5 (must land **before** CMP-P2 starts `bin/monitor`) | FIXED IN M4 for BYOH hosts (rhizome IO-limit side: b13872889, e6f5e328e; control-plane side: `ByohDeviceIdentity`, `ByohHealthProbe`, `byoh-host relearn-device-ids`). Tested on fixtures; the 24-hour monitor soak is UNVERIFIED |
| 5 | major | HW-6, VR-3, CP-4 | `model/metal/vm.rb:29-30`; `prog/learn_cpu.rb:15-23` | Intel hybrid (12th-14th gen, Core Ultra) | `RuntimeError "BUG"` at `write_params_json`; every VM stuck | F4. CMP-P1 flexible VMs use topology `1:N:1:1` and avoid this path; dedicated VMs still need F4 | FIXED IN M4 for BYOH hosts (d65882613, 29891aa7a, 5799881c5: every CPU counts as a core when thread counts differ; preflight `PF8-hybrid` fails unless accepted). P/E-aware placement is M5. UNVERIFIED on hybrid hardware |
| 6 | major | CP-5 | `scheduling/allocator.rb:135,161-166` | all BYOH; exhausted pool | VM without IPv4 (the default) gets "no space left" | F2 → upstream 02e47743d, via NET-P0 rebase or CMP-P0 step 5 | FIXED (M1 merge brought 02e47743d and 8e295c4d2: the allocator LEFT JOINs free IPv4 and filters on it only for IPv4 VMs) |
| 7 | major | NH-3 | `rhizome/host/lib/vm_setup.rb:386` (`return unless ip4`) | all ULA hosts | VM without IPv4 has no internet and no DNS, so apt, cloudflared and tailscale fail | F8.1 → NET-P6 egress-only VMs, pulled forward into milestone M2 | FIXED IN M2 (aca9eb544, 0c1054175: host-NAT egress and an IPv4 dnsmasq upstream for VMs without IPv4 and for `internal` VMs, on BYOH hosts; canary [VERIFY.md](VERIFY.md) G7/G8 pending) |
| 8 | major | NH-4, VR-5 | `prog/vm/metal/nexus.rb:179-198` | NAT/RFC1918 pools; control plane outside the site; VMs without IPv4 | with IPv4: stuck in `wait_sshable`, page at 10 min. Without IPv4: marked `running` with no boot check | F8.2 → NET-P1 (`cp_reach_ip4`), with a host-netns probe fallback for the no-IPv4 case (milestone M2, section 8 item 2) | FIXED IN M2 (3273c42df, e3810c8bc: `wait_sshable` dials `cp_reach_ip4`, else probes from the host netns for up to 8 minutes; canary pending) |
| 9 | major | NH-5, OPS-8 | `lib/hosting/generic_apis.rb:30-55`; `serializers/vm.rb:15`; `views/vm/overview.erb:17,21` | AWS EIP, GCP/Azure 1:1, pfSense 1:1 | UI shows 10.x and an SSH command that cannot work; the EIP exists only in terraform output | F8.4 → NET-P1 (`external_ip`, `Vm#public_ip4`) | FIXED IN M2 (3273c42df, 1fe2ee2ff: `external_ip`, `Vm#public_ip4`; UI, API and CLI show the EIP; canary pending) |
| 10 | major | NH-2 | `rhizome/host/lib/vm_setup.rb:289`; `prog/vnet/rekey_nic_tunnel.rb:74-75` | every host without a routed global /64 | VM-to-VM private traffic times out silently | F8.5 → NET-P4 (same host), NET-P4/P5 (cross host) | OPEN |
| 11 | major | NH-6 | `rhizome/host/bin/setup-nftables.rb:42-50`; `vm_setup.rb:145-146,157` | hosts that also run Docker, ufw, Tailscale, k3s, libvirt | other host firewall and NAT rules wiped on every reload | F7 → NET-P2 with `host_guard` (milestone M7, section 8 item 4); fix not designed yet | OPEN |
| 12 | major | VR-4 | `scheduling/allocator.rb:247`; `prog/learn_pci.rb:13,22` | NVIDIA + IOMMU | host never a candidate for non-GPU VMs; generic "no space" | F9 (backport 2bf64a34c, extend to `generic`) | FIXED IN M4 for BYOH locations (the allocator's single-location exemption covers provider `generic`; LearnPci on BYOH hosts keeps only GPUs whose IOMMU group is on `vfio-pci` and, whenever it runs, drops stale idle rows. Prep runs it once; `bin/byoh-host relearn-pci` reruns it, and `move-location` into a BYOH location starts it on a host past prep). Legacy generic hosts in hetzner-fsn1 unchanged |
| 13 | major | OPS-1 | `docs/byoh/deploy-scripts/04-register-host.sh:58-62` | Proxmox low tier | unscoped `update(accepts_slices:false)` makes every burstable request unplaceable on every host | F10 | FIXED IN M4 (the scripts were deleted; [recipes/proxmox.md](recipes/proxmox.md)) |
| 14 | major | OPS-3 | `scripts/byoh/bootstrap-data-plane.sh:121-127`; `bin/register-byoh-host:49,78` | all | host `accepting` with no boot image; every VM gets "no space left" | F10 (default `ubuntu-noble`) + PF20 | FIXED IN M4 (`register-byoh-host` and `host add` default to `ubuntu-noble`; PF20 checks the image can be downloaded) |
| 15 | major | OPS-5, OPS-6 | `scripts/byoh/providers/aws-routed-network-setup.sh:134-150`; `terraform/aws-byoh/user-data-data.sh:29,47` | AWS | pool IPs on the host NIC | F7 + NET L10 (retire the script) + PF17/PF18 | PARTLY FIXED (terraform path: 003f2800d) |
| 16 | major | OPS-11 | `docs/byoh/deploy-scripts/04-register-host.sh:14-22` | Proxmox automated deploy | `Permission denied (publickey)` ctrl→data | F10 | FIXED IN M4 (the scripts were deleted; `host add` installs its own root key over the operator's login, 5bb9d9b6e) |
| 17 | major | OPS-14 (+ location) | `bin/register-byoh-host:125-155`; `lib/byoh_registration.rb:51-57`; `prog/vm/host_nexus.rb:6` | all | no host preflight; every host lands in `HETZNER_FSN1_ID` | preflight: F10 (section 6). Location: NET-P1 (`bin/byoh-location`) and CMP-P1 (registration) | FIXED (location: ca8e608fe, 9ecea1072, `bin/byoh-location` and a required `--location`; preflight: M4 1702c749c, b9cf97087, 353b00e13, 5bb9d9b6e) |
| 18 | major/mod | HW-4, VR-6 | `rhizome/host/bin/prep_host.rb` | AWS without nested, GCP without nested, Proxmox `kvm64`, BIOS VT off | host reaches `accepting`; VMs never boot | F9 + PF3 | FIXED (05f1eefb2: PrepHost aborts; M2: `bootstrap-data-plane.sh` also checks `/dev/kvm`, `vmx`/`svm` and `pdpe1gb` before registration). Since the no-kvm merge PF3 takes the virtualization ladder's verdict (`ByohVirtLadder.preflight_check`), which names the rung and the platform's fix; `kvm64`-class CPU models and missing KVM capabilities are caught too |
| 19 | major (small) | HW-8, OPS-12 | `prog/setup_hugepages.rb:14` | hosts under 14 GiB | 0-7 hugepages, host still `accepting`, nothing fits | F3 → CMP-P0 step 5 (upstream MemAvailable clamp) + CMP-P1 (profile) | OPEN |
| 20 | medium | OPS-9 | `docs/byoh/SETUP_PROXMOX.md:2132-2142` | Proxmox disk passthrough | mount hides `/var/storage/images`; capacity stale | F6 (docs) | FIXED IN M4 (SETUP_PROXMOX §3.4: dedicated virtual disks through `host add --storage-disk`, before the host is added) |
| 21 | medium | OPS-17 | `scripts/byoh/bootstrap-dev-ctrl-plane.sh` (was `bootstrap-ctrl-plane.sh:217-242`) | all | no `bin/monitor`, no restarter | F10; monitor only after F5 and with compute critic hole 5 resolved | PARTLY FIXED (M3 `install.sh`: systemd units with `bin/restarter bin/respirate`, `ubicloud-monitor` installed but disabled until M9; the development bootstrap is unchanged) |
| 22 | minor | HW-3 | `prog/setup_hugepages.rb:16-19` | CPU models without `pdpe1gb`; edited grub | fails late at `verify_hugepages` after a reboot | F3 + PF4/PF5 | OPEN |
| 23 | minor | VR-7 | `prog/setup_hugepages.rb:16` | re-registered hosts; CMP-P1 profile changes | duplicate `hugepages=` tokens | F3 → CMP-P0 step 6 (same as compute critic hole 9) | OPEN |
| 24 | minor/mod | HW-7, VR-8 | `prog/learn_cpu.rb:15-23` | `nosmt`, offlined CPUs | wrong totals, `BUG`, slice `down` | F4 | FIXED IN M4 for BYOH hosts (d65882613, c989a11db). Hosts learned before M4 keep their rows |
| 25 | minor | STOR-5 | `rhizome/host/lib/storage_volume.rb:434-450` | btrfs, ZFS | `Errno::ENOENT` on every VM prep | F6 + PF10 | FIXED IN M4 (needs `install_rhizome` on older hosts) |
| 26 | minor | STOR-4 | `prog/learn_storage.rb:14-16` | single root FS (live host, Proxmox, homelab) | ENOSPC while the DB shows free space | CMP-P1 physical guard + ballast + 80/85/92% thresholds (supersedes F6's reserve change) | OPEN |
| 27 | minor | STOR-3 | `prog/learn_storage.rb:19` | multi-disk, instance store | extra disks ignored | F6 (`ubicloud-host storage-disk`, before prep) | FIXED IN M4 (opt-in) |
| 28 | minor | STOR-6, CP-6 | `scheduling/allocator.rb:39`; `prog/vm/metal/nexus.rb:90-91` | all | opaque "no space left"; other errors loop | F2 → CMP-P0 steps 2 and 8 | OPEN |
| 29 | minor | HW-5 | `scheduling/allocator.rb:511-519` | x86 SMT | slices span two physical cores | F4 (later: `core_id`) | OPEN |
| 30 | minor | NH-7 | `lib/byoh_registration.rb:104-118` | on-link global /64 | VM IPv6 dead | NET-P0 (`SetupNdpProxy`) + NET-P1 (`--ipv6 <cidr>,ndp`) | FIXED IN M2 (9ecea1072: `--routed-network <v6>/64,ndp` sets `ndp_needed`, and `bin/byoh-pool ipv6 set --cidr <v6>/64,ndp` starts `SetupNdpProxy`) |
| 31 | minor | NH-8 | `rhizome/host/lib/vm_setup.rb:404` | AWS VPC, LANs | VM cannot reach LAN/VPC/control plane | NET-P2 (`@ubicloud_peer4` SNAT exemption) | OPEN |
| 32 | minor | NH-9 | `origin/main:prog/check_ip_reachability.rb` | pools without ICMP egress | after rebase: stuck before `prep` forever | NET-P0 brings it in; NET-P3 extends it (section 8 item 7) | LATENT (rebase hazard) |
| 33 | minor | OPS-4, OPS-7, OPS-10, OPS-13, OPS-15, OPS-16, CP-7 | as cited in each finding | various | hardcoded `fd00:aa55::/64` (2nd host crashes on `vm_host_net6_key`); 10.99 vs 10.98; wrong storage docs; reconfigure destroys VMs before validating; /24 assumption; LearnMemory MB; R2 in production | OPS-4 → NET-P1 (ULA from `ula48`); OPS-13 → NET-P1 (`bin/byoh-pool`); OPS-15 → NET L10; OPS-16 → F9; others → F10 | OPEN |

---

## 5. Fix groups F1-F10 and who owns them

| Fix | Findings | Owner | What this page still adds |
|---|---|---|---|
| **F1** CPU reservation and accounting | #2 | **CMP-P0** step 2 (`NoSpaceLeft` from `select_cpuset`) and step 3 (port upstream 808be1ce6 / e0741bddb, generic `io_cpu_count = 0`, backfill migration) | nothing. CMP-P0 replaces the portability plan's "charge `used_cores` for IO CPUs" with "free the IO CPUs on generic hosts". See section 8 item 1 |
| **F2** Allocator capacity and diagnostics | #3, #6, #28 | **CMP-P0** steps 2, 4, 5, 8 | the CP-5 fix commit is 02e47743d (see section 8 item 6) |
| **F3** Hugepage sizing and minimum host | #19, #22, #23 | **CMP-P0** step 5 (upstream MemAvailable clamp, ≥ 2 GiB check), **CMP-P0** step 6 (idempotent grub tokens via a `/etc/default/grub.d/90-ubicloud-hugepages.cfg` drop-in) and **CMP-P1** (`hugepage_target_1g`, `flexible` profile) | the parts no compute phase lists: require `pdpe1gb` on x86; require the `GRUB_CMDLINE_LINUX` line; clamp at ≥ 0; fail when usable pages < 8 on a `dedicated`/`mixed` host [PLANNED F3]. Must land before any CMP-P1 profile change (compute critic hole 9) |
| **F4** CPU topology learning | #5, #24, #29 | this page | `lscpu -Jy -e=CPU,NODE,SOCKET,CORE,ONLINE`, keep `online == true`; non-uniform threads per core → `total_cores = total_cpus`; VmHostCpu rows for online CPUs only [DONE M4, BYOH hosts only: d65882613 (it reads `lscpu -a -p=CPU,NODE,SOCKET,CORE,ONLINE`, as util-linux 2.39's JSON prints a bare `-` for an offline CPU), c989a11db, 29891aa7a, 5799881c5; host preflight PF8, `PF8-hybrid`, PF-min-cpu]; later `core_id` and sibling groups (M5). A host registered before F4 keeps the rows of its offline CPUs (LearnCpuTopology, which replaced LearnNumaNode in the second upstream merge, leaves them alone; re-register the host to drop them). arm64 hosts without an ACPI PPTT table (device-tree boards, some VMs), where lscpu leaves every socket empty, count as one socket (UNVERIFIED on arm64 hardware). CMP-P1 flexible topology `1:N:1:1` avoids the `BUG` for flexible VMs only |
| **F5** Storage identity and health checks | #4 | this page | rhizome side done (b13872889, e6f5e328e). Control-plane side done in M4 (4c7aa0fab, 7f9a7d6e2, c8fe596b8, 03b6f6bd2, 33f7a35cb, 662c67898, 4edcab9a7), for BYOH hosts only (`vm_host.byoh?`; other hosts keep upstream's checks): `lib/byoh_device_identity.rb` resolves the mount with `findmnt` (handles `/dev/root`; btrfs by source path; ZFS refused), walks `lsblk -s` to every TYPE=disk, and picks `wwn-`, `nvme-eui.`, `nvme-<model>_<serial>`, `ata-`/`scsi-`/`virtio-`, else the kernel name, never `""`. `lib/byoh_health_probe.rb` runs one SSH exec per pulse (`smartctl -j -i -H`, `nvme id-ctrl`/`smart-log`, `available_clocksource`, `systemd-detect-virt`); virtual disk models (EBS verified by name; QEMU, VMware, Hyper-V, GCP UNVERIFIED) and SMART-less disks are skipped, a real failure still fails; `tsc` anywhere in the list passes, `kvm-clock` (or Hyper-V's TSC page, UNVERIFIED) passes on a virtual host. The read/write check always writes into each storage path. Older hosts: `bin/byoh-host relearn-device-ids`. The "per-pulse migrate" item was stale: no such code exists. The 24-hour soak on EBS/virtio/LVM is UNVERIFIED. **Prerequisite for CMP-P2 "start `bin/monitor`".** |
| **F6** Storage safety | #20, #25, #26, #27 | split | CMP-P0 step 7 (LearnStorage refuses to run with volumes) and CMP-P1 (physical guard, ballast, thresholds) replace the "proportional reserve" idea. Done in M4 (f3b0c7deb, a99a753d5, 4a6d43e7c, 284c8b167, e38603f99): `write_through_device?` rescues `Errno::ENOENT` only around the sysfs lookups and returns false (flushes stay on) with one log line; a missing disk file still raises. It is ungated, a no-op wherever the sysfs path exists, and reaches existing hosts only through `install_rhizome`. `scripts/byoh/host/ubicloud-host storage-disk --by-id <id> [--allow-shared-transport]` formats one blank whole disk as ext4 `ubi-diskN` and mounts it at the next free `/var/storage/devices/diskN` with `UUID=…,defaults,nofail` (atomic fstab write under the fstab lock, immutable mount point). It never wipes: it refuses the disks of `/`, `/boot` and `/boot/efi`, partitions, mounts, holders, swap, any `wipefs`/`blkid` signature and a backup GPT in the last block, and iSCSI/FC/FCoE, NVMe over fabrics (controller transport not `pcie`) and multipath unless allowed; a failed probe, short read or fstab copy is an internal error, never a pass; a re-run passes. The NVMe transport read (`/sys/block/<ns>/device/transport`, or `device/nvme*/transport` under a native multipath head) is UNVERIFIED on real fabrics or dual-port hardware. mke2fs checks for an existing filesystem only on a tty, so these probes, repeated under the lock, are the only guard. BYOH registration keeps `install_os: false`, so `format-storage-disks` (`wipefs -fa`) never runs on a generic host. Tested with shims (`scripts/byoh/test/storage-disk-fixtures.sh`); a real disk or loop device run is UNVERIFIED. Adding a disk to a host past prep is deferred (M5). SETUP_PROXMOX §3.4 replaces the old P4 storage section (dedicated virtual disks through `--storage-disk`) |
| **F7** Host network safety | #1, #11, #15, #32 | **NET-P0** (upstream host-address exclusion in `SetupNftables`, management IP never allocatable), **NET-P1** (registration validation, `reserved` rows), **NET-P2** (`check-pool-not-local`, `host_guard`), **NET L10** (retire `aws-routed-network-setup.sh`) | NH-6 (`flush ruleset`) is assigned to NET-P2 with `host_guard` (section 8 item 4) |
| **F8** VM reachability without a public IP | #7, #8, #9, #10 | 8.1 egress → **NET-P6**; 8.2 readiness → **NET-P1** (`cp_reach_ip4`); 8.4 display → **NET-P1**; 8.5 VM-to-VM → **NET-P4/P5** | 8.3 access: the old Tier 0 `ssh -J root@<host> ubi@<vm-private-ipv4>` does **not** work: the host root namespace has no route to a VM's private IPv4 (`rhizome/host/lib/vm_setup.rb:330-352`). Working operator forms [TODAY]: `ssh -J <host> ubi@<pool IPv4>`, or `ProxyCommand="ssh root@<host> ip netns exec <inhost> nc %h 22"`. Per-host `cloudflared` (old Tier 1) is replaced by the access tunnel (console phase C4, milestone M6); in-guest `cloudflared` (Tier 2) needs egress-only NAT (milestone M2). Browser console → console phases C0-C3 ([ROADMAP.md](ROADMAP.md) §4), not a compute phase |
| **F9** KVM, GPU, memory units | #12, #18, OPS-16 | this page | `prep_host.rb` KVM check (`File.chardev?("/dev/kvm")` + `vmx`/`svm`; the full verdict is `ByohVirtLadder`, see PF3); LearnPci on BYOH hosts runs `lspci -vnmmk -D` once and records an NVIDIA device only when every function of its IOMMU group is on `vfio-pci` (PCI bridges of any vendor, `pci-stub` and unbound non-NVIDIA functions follow the kernel's vfio viability rule and are allowed, and a bridge is never recorded; PCI domains other than 0000 are skipped, as rhizome addresses `0000:<slot>`), then deletes this host's idle rows that are no longer recorded, except rows a GPU partition holds. Prep runs LearnPci once; hosts learned before M4, or rebound since, need `bin/byoh-host relearn-pci --host vh...`, and `move-location` into a BYOH location starts it on a host past prep; the allocator's GPU-sharing exemption covers BYOH locations (provider `generic`) [DONE M4: ccdb5c7cc, 3eba9b76b, e569c907c, 4c4306af4, ad9bbf80b, 4958dafab, c3555151d; UNVERIFIED on real GPU hardware, fixtures synthesised]. LearnMemory accepts kB/MB/GB/TB and sums in MiB [DONE a0259a997] |
| **F10** Ops scripts and docs | #13-17, #21, #33 | split | Location → NET-P1 / CMP-P1. Systemd units and the R2 decoupling (`BOOT_IMAGE_SOURCE`) → M3. Done in M4: the `accepts_slices` hack and the rest of `docs/byoh/deploy-scripts/` deleted, with [recipes/](recipes/README.md) in their place; default boot image `ubuntu-noble`; the preflight (section 6); Proxmox key distribution by `host add`; terraform `host_add_command` (28f151878, bedee5935, never applied: UNVERIFIED). Monitor stays disabled until M9 |

**Order.** CMP-P0 (F1, F2, part of F3) first: it is the most likely reason a second or fourth VM fails on the live host. Then F3 remainder, F9 KVM check and the preflight (cheap, prevent bad hosts). F5 before anything starts `bin/monitor`. Networking items follow NET-P0..P6.

---

## 6. Host preflight

### 6.1 As built in M4

| Entry point | Behaviour |
|---|---|
| `scripts/byoh/host/ubicloud-host preflight [--json] [--standalone] [--main-ip IP]` | Runs as root on the host, sent on stdin over ssh (`bash -s`), so nothing is copied there. Read-only: no `apt-get update`, `sudo -n` only. It gathers **facts** and judges only the host-local checks. `--json` prints `UBIPF:<nonce> {"kind":"check"\|"fact",...}` lines, so `.bashrc` noise is ignored. Exit 0 when the checks ran (verdicts are in the output), 2 usage, 3 internal error |
| `lib/byoh_host_preflight.rb` (`ByohHostPreflight`) | On the control plane: judges what needs the pools or the database from the facts: PF17 (contract C5) with `ByohPoolDeclaration` and NetAddr, PF20 (site, boot images for the arch and the boot image source in effect), PF21 (web and respirate), PF-min-cpu. Applies `--accept-check` |
| `ubicloud-admin host add` / `host preflight` (`bin/byoh-host add\|preflight`, `lib/byoh_host_add.rb`) | Logs in as the operator, runs the script as root with sudo, adds PF2 after it installs the registration key (`ByohRootProbe`), and stops on any `fail` before it changes the host ([ROADMAP.md](ROADMAP.md) M4) |
| `bin/register-byoh-host --ssh-key` | Logs in as root with the registration key (PF2 first), runs the script over the same connection and stops on any `fail` before `register!`; `--skip-preflight` opts out. A generated key with `--yes` registers without preflight, with a warning |
| `scripts/byoh/bootstrap-data-plane.sh` | Runs the script at the end with `--standalone` (found next to it, at `host/ubicloud-host` below its directory, or by `--preflight-script`); standalone adds "exactly one IPv4 default route" and, with `--main-ip`, "the main IP is local". Exits 1 on any `fail`, after its own steps are done and marked |

Statuses are `pass`, `info`, `warn` and `fail`. Only these fails can be downgraded with `--accept-check ID` (an accepted fail becomes a `warn` that says what you accepted): `PF8-hybrid`, `PF10-btrfs`, `PF16-docker`, `PF16-ufw`, `PF16-tailscaled`, `PF16-k3s`, `PF16-libvirtd` (`PF16` names all five). Any other ID is a usage error (exit 2); PF3, `PF10-zfs`, `PF16-pve`, `PF16-rhizome-user`, PF17 and PF-min-cpu can never be accepted. Fixes per check: [TROUBLESHOOTING.md](TROUBLESHOOTING.md) §2.1a, one anchor per check (`#pf3`).

A spec runs the script's KVM rules and PrepHost's (`rhizome/host/lib/kvm_check.rb`) on the same fixture hosts (`rhizome/host/spec/ubicloud_host_parity_spec.rb`), and keeps `PREP_PACKAGES` complete. Fixture hosts: `scripts/byoh/test/fixtures/host/` (`preflight-fixtures.sh`); container runs: `scripts/byoh/test/m4-host-add.sh` (no `/dev/kvm`, a pool holding the uplink IP, a hybrid CPU). None has run on real hardware of the kind it models (UNVERIFIED).

The networking contract checks (C1-C7, `host_guard`, inbound probes) are **not** part of this preflight. They extend upstream `CheckIpReachability` in NET-P3 and block `accepting` there (M7); `pool verify` prints them as `unverified:` lines until then. PF17 is the subset that can run before registration.

### 6.2 Checks

The PF3 fix text is neutral ("enable hardware virtualization ... or nested virtualization with a host-passthrough CPU model"); the per-vendor hints are in [TROUBLESHOOTING.md](TROUBLESHOOTING.md#pf3).

**PF3 delegation (as built in the no-kvm merge).** PF3 does not keep its own KVM rule on the control
plane. `ubicloud-host` reports the ladder's facts as the fact `virt`: the probe itself
(`rhizome/host/lib/virt_probe.rb`, sent ahead of the script by `ByohHostPreflight.script` and run with
the host's ruby), or, on a host without ruby, the same keys gathered in shell (no `/dev/kvm` ioctls; a
parity spec keeps the lists equal). `ByohHostPreflight#evaluate` then sets PF3 to
`ByohVirtLadder.preflight_check(facts, declared_tier:)`: the detail is the script's own words followed by
`ladder: <tier> (<rung>) on <platform>: <reasons>`, the fix is the ladder's (the platform's fix and the
fallbacks), and the caveats follow in the detail. For `kvm`, facts the shell could not gather leave the
script's own status standing (so a working KVM host without ruby still passes). The ladder refuses
`kvm64`/`qemu64` CPU models as `kvm_blocked`, cause `cpu_model`, so PF3 and the ladder never disagree.
For a host declared `container`, `pvm` or `emulated` (or picked by `--virt-tier auto`), PF3 is the tier's
readiness (PF-V1 below), `PF3-tier` checks that the location offers the tier, and PF4, PF5 and PF7
(hugepages and GRUB) become info. `--no-virt-probe` leaves the facts unused and keeps the script's PF3.

| # | Check | Where | Pass rule | Status when not met | Rule changes when | Derived from |
|---|---|---|---|---|---|---|
| PF1 | OS | host | Ubuntu `24.04`; `x86_64` or `aarch64` | fail | — | LearnOs; `prog/learn_cpu.rb` |
| PF2 | Root SSH | control plane (`ByohRootProbe`) | root login with the registration key runs a command, host key matches the pin | fail | — | `bootstrap_rhizome` |
| PF3 | KVM | host facts, judged on the control plane | the ladder's verdict for the declared tier (above): for kvm, usable KVM with what cloud-hypervisor needs; the script alone checks `/dev/kvm`, a `vmx`/`svm` flag and a CPU model that is not kvm64-class (`kvm64`, `qemu64`, "Common KVM processor", "QEMU Virtual CPU") | fail, never acceptable | — | HW-4; `rhizome/host/lib/kvm_check.rb`; `lib/byoh_virt_ladder.rb` |
| PF3-tier | Tier offered | control plane | a lower declared tier is shipped and the location offers and acknowledged it | fail, never acceptable | — | `lib/byoh_virt_tiers.rb` |
| PF4 | 1G pages (x86) | host | `pdpe1gb` flag; always passes on aarch64 | fail | warn only on a `flexible` profile host [CMP-P1] | `prog/vm/host_nexus.rb` |
| PF5 | GRUB | host | `/etc/default/grub` and `update-grub` | fail | — | `prog/setup_hugepages.rb` |
| PF6 | RAM units | host (`sudo -n dmidecode`) | every size in kB/MB/GB/TB; `info` and MemTotal when dmidecode is missing or fails | fail on an unknown unit | — | `prog/learn_memory.rb` (a0259a997) |
| PF7 | Hugepage yield | host | `G*42/43 - 5` ≥ 8 (warn below 16) | fail / warn | after CMP-P1 only for `dedicated`/`mixed` profiles | `prog/setup_hugepages.rb` |
| PF8 | CPU topology | host | all CPUs online; `PF8-hybrid`: cores of one kind: no Intel `cpu_core`/`cpu_atom` PMUs, one thread count per core, one `cpu_capacity`, maximum frequencies within 20% | PF8 warn (offline CPUs are left out since F4); `PF8-hybrid` fail, acceptable | P/E-aware placement in M5 | `prog/learn_cpu.rb` (F4); `model/metal/vm.rb` |
| PF-min-cpu | CPUs | host, judged on the control plane | ≥ 2 online CPUs | fail, never acceptable | — | `model/vm_host.rb` |
| PF9 | cgroup v2 cpuset | host | `cgroup2fs` with `cpuset` | fail | — | `rhizome/host/lib/slice_setup.rb` |
| PF10 | Storage mount | host | avail ≥ 5 + 4 × images + planned VM disk at `/var/storage` (or the nearest existing parent) | fail; warn if it shares `/` | `PF10-zfs` fail, never acceptable; `PF10-btrfs` fail, acceptable (write-through detection off, UNVERIFIED); after CMP-P1 also warn when physical free is under `max(RESERVED_STORAGE_GIB, 15%)` | `prog/learn_storage.rb`; `rhizome/host/lib/storage_volume.rb` (F6) |
| PF11 | Extra disks | host | — | info: blank unused disks, by their by-id names for `--storage-disk` | — | `lib/system_parser.rb` |
| PF12 | Device identity | host | by-id link for each storage disk | info (F5 makes a missing link harmless on BYOH hosts) | — | `lib/byoh_device_identity.rb` (F5) |
| PF13 | SMART | host (`sudo -n smartctl`) | no disk SMART calls failing | fail; info without SMART | — | `lib/byoh_health_probe.rb` (F5) |
| PF14 | Clocksource | host | `tsc`, or a paravirtual clock on a virtual host, or `arch_sys_counter` | warn | — | `model/vm_host.rb` (F5) |
| PF15 | Packages and egress | host | `PF15-apt`: `apt-get install -s` of `PREP_PACKAGES`; `PF15-egress`: the htcat release asset (through `release-assets.githubusercontent.com`), `https://cloud-images.ubuntu.com` and a pinned image URL that ends at `http://cloud-images-archive.ubuntu.com` | fail (apt: warn with empty package lists) | — | `prep_host.rb`; `download_boot_image.rb` |
| PF16 | Coexistence | host | `PF16-docker`/`-tailscaled`/`-k3s`/`-libvirtd`: not active; `PF16-ufw`: not `ENABLED=yes` in `/etc/ufw/ufw.conf`; `PF16-pve`: no `/etc/pve` or `pveversion`; `PF16-rhizome-user`: no `rhizome` user | fail; the five services acceptable, `pve` and `rhizome-user` never | the services until NET-P2's `host_guard` (M7) | `rhizome/host/bin/setup-nftables.rb` (NH-6); `prog/bootstrap_rhizome.rb` |
| PF17 | Addressing | host facts, judged on the control plane | `PF17-route`: one IPv4 default route with a source address (or `--uplink-ip` on one of several); `PF17`: no pool contains the uplink IP, the main IP or the gateway (C5); `PF17-main-ip`: main IP local (warn otherwise, right only behind NAT); `PF17-uplink`: pools file `uplink` is the default route's interface (warn); `PF17-netplan`: cloud-init's netplan gives the uplink at most one IPv4 address (warn); `PF17-multipath`: a multipath default route over several interfaces fails when the cloud-init netplan selects one by name (PrepHost's uplink MAC pin refuses it), warns otherwise | fail, never acceptable (except the warns) | NET-P2 adds `check-pool-not-local` on every `SetupNftables` | NH-1, OPS-2, OPS-4, OPS-5 |
| PF19 | GPU | host | no NVIDIA device whose IOMMU group is not all on `vfio-pci` | info "the host takes only non-GPU VMs" (F9) | — | `prog/learn_pci.rb` (F9) |
| PF20 | Site and boot images | control plane | the site is a BYOH location; each `--default-boot-image` (default `ubuntu-noble`) has a URL for the host's arch from the source in effect | fail | — | OPS-3, OPS-14 |
| PF21 | Control plane | control plane | `ubicloud-web` and `ubicloud-respirate` active (packaged); `info` on the development layout | fail | — | OPS-17 |

PF18 (AWS extras through IMDS) is **dropped from the code**: the preflight stays platform-neutral. Its useful part is `PF17-netplan` above, and the AWS checks are by hand in [recipes/aws.md](recipes/aws.md) §1.

**PF-V: checks for a host declared on a lower tier [no-kvm].** They replace PF3 (now INFO), PF4, PF5 and
PF7 for that host. PF-V1 runs before registration (the probe's facts); PF-V2 and PF-V3 are what
rhizome's `prep_host.rb <host> <env> <tier>` checks at prep, never installing anything
(`rhizome/host/lib/host_tier.rb`). Every row is spec-covered; none has run on a real host (UNVERIFIED).

| # | Check | Facts or command | Pass rule | Fail fix | Derived from |
|---|---|---|---|---|---|
| PF-V1 | Ladder verdict for the declared tier | `ByohVirtLadder.preflight_check(facts, declared_tier:)` | the tier is `ready` | `possible`: install its packages (`apt-get install lxc lxcfs uidmap xz-utils quota cryptsetup-bin e2fsprogs`; `apt-get install qemu-system-x86 ovmf`); fails on an L1 host ("register it as kvm"), in a container, without permission, or on a kernel that cannot run the tier | NO_KVM.md §2.3, §11.2 |
| PF-V2 | Container host (`container`) | `uname -m`, `/sys/fs/cgroup/cgroup.controllers`, kernel release, systemd version, `dpkg-query`, `aa-status`, four sysctls, `/etc/subuid` and `/etc/subgid` | x86_64; cgroup v2; Linux ≥ 5.12; systemd ≥ 254; the packages; AppArmor profile `lxc-container-default-cgns` loaded; `kernel.dmesg_restrict` ≥ 1, `kptr_restrict` ≥ 1, `unprivileged_bpf_disabled` ≥ 1, `perf_event_paranoid` ≥ 2 (Ubuntu's defaults pass); no subordinate id range reaching 1,000,000,000 | `bootstrap-data-plane.sh --tier container`; the sysctl lines in `/etc/sysctl.d/`; remove the overlapping range ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) §2.2) | NO_KVM.md §5.5 |
| PF-V3 | Emulated host (`emulated`) | `uname -m`; `dpkg-query -W -f='${Package} ${db:Status-Abbrev}' qemu-system-x86 ovmf`; `qemu-system-x86_64 -accel help` | x86_64; both packages `ii`; `tcg` listed | `bootstrap-data-plane.sh --tier emulated` | NO_KVM.md §8.1; EMULATED_HOSTS.md §6.3 |
| PF-V4 | PVM host (`pvm`) | `uname -m`, `/proc/cpuinfo` flags, `/dev/kvm`, `modules.dep` (`kvm-pvm.ko`), Secure Boot, lockdown, `vulnerabilities/meltdown`; with `--install-pvm-kernel` also rhizome's `install-pvm-host-kernel preflight` at `verify_virt_tier` (GRUB, `GRUB_SAVEDEFAULT`, a `/boot/grub` GRUB can write, free space, drivers) | A stock kernel: x86_64, no `vmx`/`svm`, no `/dev/kvm`, no `kvm_pvm`; or a PVM kernel with `kvm_pvm` loaded; always Secure Boot off and Meltdown "Not affected"; the location pins both PVM kernels | `bootstrap-data-plane.sh --tier pvm` prints the facts; a Meltdown-affected CPU or Secure Boot on has no override ([TROUBLESHOOTING.md](TROUBLESHOOTING.md) §2.2 PVM rows) | NO_KVM.md §6.5, §6.7, §11.2 |

### 6.3 Running the host-side checks by hand

The script itself, as root on the candidate host (from a clone, or copied there):

```bash
sudo bash scripts/byoh/host/ubicloud-host preflight --standalone --main-ip <main IP>
```

Without the script, these commands are read-only equivalents of the host-side facts. The block as a whole is UNVERIFIED as a script; each command is standard.

```bash
lsb_release -rs; uname -m                                                    # PF1
test -c /dev/kvm && echo kvm-ok; grep -Ewo 'vmx|svm' /proc/cpuinfo | head -1 # PF3 ([no-kvm]: run bin/byoh-virt probe from the control plane instead)
grep -qw pdpe1gb /proc/cpuinfo && echo pdpe1gb-ok                            # PF4
grep -E '^GRUB_CMDLINE_LINUX=".*"$' /etc/default/grub; command -v update-grub # PF5
dmidecode -t memory | grep -E '^\s+Size: [0-9]'                              # PF6 (kB/MB/GB/TB)
G=$(dmidecode -t memory | awk '/^\s+Size: [0-9]+ GB/{s+=$2} END{print s}'); echo "hugepages=$(( G*42/43 - 5 ))"  # PF7 (need >= 8)
lscpu -Jy -e=CPU,SOCKET,CORE,ONLINE                                          # PF8
stat -fc %T /sys/fs/cgroup; cat /sys/fs/cgroup/cgroup.controllers            # PF9
mkdir -p /var/storage; findmnt -no SOURCE,FSTYPE --target /var/storage; df -BG --output=avail /var/storage  # PF10
lsblk -dno NAME,TYPE,MOUNTPOINTS                                             # PF11
ls -l /dev/disk/by-id/                                                       # PF12
cat /sys/devices/system/clocksource/clocksource0/available_clocksource       # PF14
curl -sfIL https://github.com/ubicloud/htcat/releases/download/v2.0.0-ubi1/htcat_2.0.0-ubi1_linux_amd64.tar.gz >/dev/null &&  # follows to release-assets.githubusercontent.com
  curl -sfI https://cloud-images.ubuntu.com >/dev/null &&
  curl -sfIL https://cloud-images.ubuntu.com/releases/noble/release-20250502.1/ubuntu-24.04-server-cloudimg-amd64.img >/dev/null && echo egress-ok  # PF15; the last one ends at http://cloud-images-archive.ubuntu.com
systemctl is-active docker tailscaled k3s libvirtd 2>/dev/null               # PF16 (want all inactive/unknown)
grep -i '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null                           # PF16 (want nothing; ufw.service is active even when ufw is disabled)
ip -br -4 addr; ip route show default                                        # PF17 (no pool IP listed)
lspci -Dnd 10de:: 2>/dev/null                                                # PF19
```

---

## 7. Troubleshooting "the second VM will not create"

The allocator error does not say which resource ran out (STOR-6), and storage is rarely the cause: VM disks are sparse (`rhizome/host/lib/storage_volume.rb:660`) and the allocator subtracts exactly `size_gib` (`scheduling/allocator.rb:754-759`). Check in this order.

| Cause | How it shows | Status |
|---|---|---|
| IO-CPU over-count (#2) | `RuntimeError failed to allocate cpus` in respirate logs, VM stuck in `creating` | OPEN, CMP-P0 |
| Burstable hugepage CHECK (#3) | `Sequel::CheckConstraintViolation hugepages_allocation_limit` | OPEN, CMP-P0 |
| IPv4 pool exhausted (#6) | An IPv4 VM gets "no space left" when no address of its exposure is free. VMs without IPv4 no longer depend on the pool | FIXED for VMs without IPv4 (M1 merge); add addresses with `bin/byoh-pool add` |
| No boot image (#14) | "no space left" on a fresh host | OPEN, pass `--default-boot-image ubuntu-noble` |
| No persistent device id (EBS, virtio, LVM) | "No persistent device ID found for storage path" in `setup-vm prep` | [FIXED e6f5e328e, b13872889]; requires `install_rhizome` on existing hosts |

On the control plane (`RACK_ENV=development bundle exec bin/pry`):

```ruby
h = VmHost.first
h.values.slice(:total_cores,:used_cores,:total_cpus,:total_hugepages_1g,:used_hugepages_1g,:accepts_slices,:allocation_state)
StorageDevice.where(vm_host_id: h.id).select_map([:name,:total_storage_gib,:available_storage_gib,:unix_device_list])
BootImage.where(vm_host_id: h.id).select_map([:name,:version,:activated_at,:size_gib])
DB[:ipv4_address].where(routed_to_host_id: h.id).exclude(ip: DB[:assigned_vm_address].select(:ip)).count
Strand.where(prog: "Vm::Metal::Nexus").exclude(label: "wait").select_map([:id,:label,:try])   # exception loops
```

On the host: `df -BG /var/storage /` and `ls -ls /var/storage/*/*/disk.raw` (the first column is the real allocated size).

---

## 8. Open contradictions between the designs

These must be decided before the affected phase ships.

| # | Topic | Conflict | Proposed resolution |
|---|---|---|---|
| 1 | IO CPUs on generic hosts | Portability F1 charges the 2 IO CPUs to `used_cores`. CMP-P0 step 3 frees them (`io_cpu_count = 0`). Compute critic hole 11 warns that this puts sshd, IRQs and every vhost backend on overcommitted CPUs, and suggests keeping 1 thread reserved on hosts with fewer than 16 threads | CMP-P0 wins; size the reserve from the G3 test |
| 2 | Readiness check for VMs without IPv4 | Portability F8.2 probes from the host netns (`ip netns exec <vm> ... /dev/tcp/<private_ipv4>/22`). NET-P1 switches `wait_sshable` to `cp_reach_ip4`, which still skips VMs without IPv4 (they are marked `running` unchecked, VR-5) | add the host-netns probe as the fallback when `cp_reach_ip4` is nil. **Adopted**: milestone M2 (ROADMAP §3.3) |
| 3 | SSH over a Cloudflare tunnel | The product direction asks for VM access without a public IP. Portability F8.3 proposes a per-host `cloudflared` (Tier 1). NETWORKING §3.3 lists tunnels and VPN routers on the host as "lab-access helpers only", and in-guest `cloudflared` (Tier 2) needs NET-P6 egress, the last networking phase | **Resolved** in [ROADMAP.md](ROADMAP.md) §4.8: per-host `cloudflared` is dropped; the Ubicloud access tunnel (`ubi vm ssh --tunnel`, console phase C4, milestone M6) rides the existing CP → host SSH, so `host_guard` needs no new port. Egress-only NAT moves to M2 so in-guest tunnels work |
| 4 | `flush ruleset` (NH-6) | Portability F7 wants a dedicated nftables unit without `flush`. NETWORKING has no phase for it, and the networking critic proposes shipping `host_guard` as `/etc/nftables.d/1-host-guard.conf`, which keeps the flush model | **Adopted**: NH-6 is assigned to NET-P2 with `host_guard` (milestone M7); the fix itself is not designed yet |
| 5 | AWS source/dest check | Portability PF18 (dropped from the preflight in M4) required `SourceDestCheck=false`. The networking critic says it is not needed for ENI secondary IPs (`fabric`) and widens the spoofing surface. Terraform sets it false today (`terraform/aws-byoh/main.tf:284`) | UNVERIFIED live; test on a second host before changing the live one |
| 6 | Upstream commit for CP-5 | Portability cites 02e47743d ("Fix allocator excluding hosts without available IPv4 for IPv6-only VMs"). The compute plan cites 8e295c4d2 ("Stop keeping a pre-assigned IPv4 address in the allocator") as "IPv4 LEFT join". Both exist on origin/main and neither is in HEAD | port 02e47743d first; take 8e295c4d2 with the allocator rebase |
| 7 | `CheckIpReachability` after the rebase | Portability says skip it or make it advisory for generic hosts. NET-P0 brings it in and NET-P3 extends it. The networking critic notes it adds every pool IP to `lo`, which violates C5, and naps forever on failure, which blocks `internal` sites | NET-P0 must ship a generic skip policy; NET-P3 must skip allocated IPs |
| 8 | Network and broadcast addresses | Portability F7 drops them for any block larger than /31. The networking critic says an `onlink` sub-block (e.g. 10.80.0.200/29 inside a /24) must keep them and strip only the segment's network, broadcast and gateway | networking rule wins. **Done in M2:** `routed`/`fabric` pools use every address; `onlink` pools reserve the segment's network, broadcast and gateway; CLAUDE.md §10 item 2 closed as by design |
| 9 | Maximum IPv4 block size | Portability PF17: ≤ 256 addresses. NET-P1: no larger than /22. CLAUDE.md §4: blocks larger than /24 fail late in `Address#validate` today | **Decided in M2:** IPv4 pools are /24 or longer (`ByohPoolDeclaration`), matching `Address#validate`; NETWORKING §10 updated |
| 10 | Minimum host RAM | 14 GiB is a hugepage rule. A `flexible` profile host (CMP-P1) has 0 hugepages, so the minimum becomes `host_reserved_mem_gib` + VM memory | PF7 becomes profile-aware in CMP-P1 |
| 11 | Terraform `data_plane_open_ingress` | The networking critic says the `variables.tf` default is `true` and the live tfvars sets `true`. The current uncommitted working tree shows `default = false`, and `company-mumbai.tfvars` (live workspace) sets `data_plane_open_ingress = false` (checked 2026-10-12; no `*.tfplan` files exist) | confirm before any `terraform apply` on the live environment; the security group must open only after `host_guard` (NETWORKING L5/L6) |
| 12 | Dedicated VMs and physical disk rails | CMP-P1 gives dedicated disks thin storage but applies the physical guard and freeze only to flexible VMs (compute critic hole 4); F6/STOR-4 assumed every tier is protected | apply the physical guard to every tier |
