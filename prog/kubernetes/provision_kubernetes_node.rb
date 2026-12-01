# frozen_string_literal: true

class Prog::Kubernetes::ProvisionKubernetesNode < Prog::Base
  subject_is :kubernetes_cluster

  frame_reader :nodepool_id, :machine_image_version_id
  frame_accessor :node_id, :no_bundler_install, :first_boot_install, :node_boot_id, :endpoint_hosts

  NODE_INSTALL_UNIT = "byoh_k8s_node_install"

  def node
    @node ||= KubernetesNode[node_id]
  end

  def kubernetes_nodepool
    return @kubernetes_nodepool if defined?(@kubernetes_nodepool)
    @kubernetes_nodepool = KubernetesNodepool[nodepool_id]
  end

  def vm
    @vm ||= node.vm
  end

  # We need to create a random ula cidr for the cluster services subnet with
  # a NetMask of /108
  # For reference read here:
  # https://github.com/kubernetes/kubernetes/blob/44c230bf5c321056e8bc89300b37c497f464f113/cmd/kubeadm/app/constants/constants.go#L251-L255
  # This is an excerpt from the link:
  # MaximumBitsForServiceSubnet defines maximum possible size of the service subnet in terms of bits.
  # For example, if the value is 20, then the largest supported service subnet is /12 for IPv4 and /108 for IPv6.
  # Note however that anything in between /108 and /112 will be clamped to /112 due to the limitations of the underlying allocation logic.
  # MaximumBitsForServiceSubnet = 20
  def random_ula_cidr
    random_bytes = 0xfd.chr + SecureRandom.bytes(13)
    high_bits = random_bytes[0...8].unpack1("Q>")
    low_bits = (random_bytes[8...14] + "\x00\x00").unpack1("Q>")
    network_address = NetAddr::IPv6.new((high_bits << 64) | low_bits)
    NetAddr::IPv6Net.new(network_address, NetAddr::Mask128.new(108))
  end

  def before_run
    if kubernetes_cluster.strand.label == "destroy" && strand.label != "destroy"
      hop_destroy
    end
  end

  label def start
    register_deadline(nil, 20 * 60, message: "finish provisioning node")
    hop_create_node
  end

  label def create_node
    if kubernetes_nodepool && kubernetes_nodepool.kubernetes_cluster_id != kubernetes_cluster.id
      fail "nodepool #{kubernetes_nodepool.ubid} does not belong to cluster #{kubernetes_cluster.ubid}"
    end

    # A single-host BYOH cluster puts every later node on the host of its
    # first control-plane node (KubernetesNodeNexus.assemble), so they
    # wait until that node has one, and while that host takes no new VMs:
    # a forced allocation would not check, and placing nodes there would
    # defeat a drain.
    if kubernetes_cluster.byoh_single_host && (kubernetes_nodepool || !kubernetes_cluster.cp_vms_dataset.empty?)
      nap 10 unless (host = VmHost[ByohKubernetesPlacement.host_id(kubernetes_cluster)])
      if host.allocation_state != "accepting"
        Prog::PageNexus.assemble("kubernetes cluster #{kubernetes_cluster.ubid} keeps its nodes on host #{host.ubid}, which is #{host.allocation_state}; new nodes wait until it accepts VMs",
          ["ByohK8sClusterHost", kubernetes_cluster.ubid], [kubernetes_cluster.ubid, host.ubid], resource_id: kubernetes_cluster.id, severity: "warning")
        nap 60
      end
      Page.from_tag_parts("ByohK8sClusterHost", kubernetes_cluster.ubid)&.incr_resolve
    end

    name, vm_size, storage_size_gib = if kubernetes_nodepool
      ["#{kubernetes_nodepool.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
        kubernetes_nodepool.target_node_size,
        kubernetes_nodepool.target_node_storage_size_gib]
    else
      ["#{kubernetes_cluster.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
        kubernetes_cluster.target_node_size,
        kubernetes_cluster.target_node_storage_size_gib]
    end

    boot_image = "kubernetes-#{(kubernetes_nodepool || kubernetes_cluster).version.tr(".", "_")}"

    # BYOH hosts have no kubernetes-* boot image (only Ubicloud's blob
    # storage serves those): a node boots a ready machine image of that
    # name when one exists, else ubuntu-noble and installs its pinned
    # packages on first boot (lib/byoh_k8s_pins.rb).
    mi_version_id = machine_image_version_id
    # The node maps the cluster's internal endpoint before its role
    # (write_endpoint_hosts).
    self.endpoint_hosts = true if kubernetes_cluster.location.byoh?
    if kubernetes_cluster.location.byoh? && !mi_version_id
      mi_version_id = byoh_machine_image_version_id(boot_image, vm_size, storage_size_gib)
      unless mi_version_id
        boot_image = "ubuntu-noble"
        self.first_boot_install = true
        # Package upgrades, the pinned install, kubeadm's image pull and
        # a restart come before upstream's init or join.
        register_deadline(nil, 45 * 60, allow_extension: true, message: "finish the first-boot node install")
      end
    end

    if storage_size_gib || mi_version_id
      storage_volumes = [{encrypted: true, size_gib: storage_size_gib, machine_image_version_id: mi_version_id}.compact]
    end

    node = Prog::Kubernetes::KubernetesNodeNexus.assemble(
      Config.kubernetes_service_project_id,
      sshable_unix_user: "ubi",
      name:,
      location_id: kubernetes_cluster.location.id,
      size: vm_size,
      storage_volumes:,
      boot_image:,
      enable_ip4: true,
      kubernetes_cluster_id: kubernetes_cluster.id,
      kubernetes_nodepool_id: kubernetes_nodepool&.id,
    ).subject
    vm = node.vm

    self.node_id = node.id
    self.no_bundler_install = true if vm.vm_storage_volumes_dataset.first(boot: true).machine_image_version_id

    unless kubernetes_nodepool
      kubernetes_cluster.api_server_lb.add_vm(vm)
    end

    hop_bootstrap_rhizome
  end

  def byoh_machine_image_version_id(boot_image, vm_size, storage_size_gib)
    return unless (mi_project_id = Config.machine_images_service_project_id)

    size_gib = storage_size_gib || Validation.validate_vm_size(vm_size, "x64").storage_size_options.first
    Prog::Vm::Nexus.lookup_machine_image_version(mi_project_id, kubernetes_cluster.location.id, boot_image, "latest", size_gib, true)&.id
  end

  # The node's firewall, then its services. A first-boot node runs this
  # after its packages are installed (enable_node_services).
  def configure_node_services
    nft_rules = <<~NFT
      #!/usr/sbin/nft -f
      flush ruleset

      table ip nat {
        chain postrouting {
          type nat hook postrouting priority 100;
          ip saddr #{vm.user_nic.private_ipv4} oifname "ens3" masquerade
        }
      }

      table ip6 pod_access {
        chain ingress_egress_control {
          type filter hook forward priority filter; policy drop;
          # allow access to the vm itself in order to not break the normal functionality of Clover and SSH
          ip6 daddr #{vm.ip6} ct state established,related,new counter accept
          ip6 saddr #{vm.ip6} ct state established,related,new counter accept

          # not allow new connections from internet but allow new connections from inside
          ip6 daddr #{vm.ephemeral_net6} ct state established,related counter accept
          ip6 saddr #{vm.ephemeral_net6} ct state established,related,new counter accept

          # used for internal private ipv6 communication between pods
          ip6 saddr #{kubernetes_cluster.private_subnet.net6} ct state established,related,new counter accept
          ip6 daddr #{kubernetes_cluster.private_subnet.net6} ct state established,related,new counter accept
        }
      }

      # pod netns keep net.mptcp.enabled=1, so strip MPTCP from incoming SYNs (CVE-2026-98432)
      table inet strip_mptcp {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          tcp flags syn tcp option mptcp exists reset tcp option mptcp
        }
      }
    NFT
    vm.sshable.cmd("sudo tee /etc/nftables.conf > /dev/null", stdin: nft_rules)
    vm.sshable.cmd("sudo systemctl enable --now nftables")

    # Node.js and newer Go releases listen on Multipath TCP when the kernel
    # supports it, but nothing here depends on it. MPTCP listeners are a
    # remote path to CVE-2026-98432, so that exposure costs more than it
    # gives. Turn MPTCP off and let them fall back to plain TCP. This only
    # narrows the exposure: a patched kernel is the fix.
    vm.sshable.cmd("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n")
    vm.sshable.cmd("sudo sysctl --system")
    vm.sshable.cmd "sudo systemctl enable --now kubelet"
  end

  label def bootstrap_rhizome
    nap 5 unless vm.strand.label == "wait"

    configure_node_services unless first_boot_install

    if kubernetes_nodepool.nil? && Config.operator_ssh_public_keys
      all_keys_str = "#{vm.sshable.keys.first.public_key}\n#{Config.operator_ssh_public_keys}\n"
      vm.sshable.write_file("/home/ubi/.ssh/authorized_keys", all_keys_str, user: :current)
    end

    bud Prog::BootstrapRhizome, {"target_folder" => "kubernetes", "subject_id" => vm.id, "user" => "ubi", "no_bundler_install" => no_bundler_install}.compact

    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    next_label = if first_boot_install
      :install_node_packages
    elsif endpoint_hosts
      :write_endpoint_hosts
    else
      :assign_role
    end
    reap(next_label)
  end

  # BYOH first boot: build-node-image --first-boot, daemonized, with the
  # pin set on stdin. Each check stays far below respirate's apoptosis.
  label def install_node_packages
    case (state = vm.sshable.d_check(NODE_INSTALL_UNIT))
    when "Succeeded"
      Page.from_tag_parts("ByohK8sNodeInstall", node.ubid)&.incr_resolve
      vm.sshable.d_clean(NODE_INSTALL_UNIT)
      hop_enable_node_services if vm.sshable.cmd("uname -r").strip == install_spec["kernel"]

      # The restart kills the guest without a shutdown, so the new kernel,
      # initrd and grub.cfg must be on disk first.
      vm.sshable.cmd("sudo sync")
      self.node_boot_id = vm.sshable.cmd("cat /proc/sys/kernel/random/boot_id").strip
      vm.incr_restart
      hop_wait_node_reboot
    when "NotStarted"
      vm.sshable.d_run(NODE_INSTALL_UNIT, "kubernetes/bin/build-node-image", "--first-boot", stdin: JSON.generate(install_spec))
      nap 15
    when "InProgress"
      nap 15
    when "Failed"
      Clog.emit("byoh kubernetes node install failed", {logs: vm.sshable.d_logs(NODE_INSTALL_UNIT, lines: 200)})
      Prog::PageNexus.assemble(
        "kubernetes node install failed on node #{node.ubid}",
        ["ByohK8sNodeInstall", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      # Cleared, the next check starts the install again with the pins
      # as they are then.
      vm.sshable.d_clean(NODE_INSTALL_UNIT)
      nap 60
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  def install_spec
    ByohK8sPins.install_spec((kubernetes_nodepool || kubernetes_cluster).version)
  end

  # Into the pinned kernel, once. A node that came back on another
  # kernel lacks the pinned linux-modules-extra, so it pages and waits
  # until it boots the pinned one (an operator reboot is checked again).
  label def wait_node_reboot
    nap 5 unless vm.sshable.available?
    nap 5 if vm.sshable.cmd("cat /proc/sys/kernel/random/boot_id").strip == node_boot_id

    kernel = install_spec["kernel"]
    running = vm.sshable.cmd("uname -r").strip
    unless running == kernel
      Prog::PageNexus.assemble(
        "kubernetes node #{node.ubid} booted kernel #{running}, not the pinned #{kernel}",
        ["ByohK8sNodeInstall", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 60
    end

    Page.from_tag_parts("ByohK8sNodeInstall", node.ubid)&.incr_resolve
    hop_enable_node_services
  end

  label def enable_node_services
    configure_node_services
    hop_write_endpoint_hosts
  end

  # BYOH: the node reaches the apiservers by the cluster's internal name
  # (KubernetesCluster#endpoint), which this maps in /etc/hosts before
  # kubeadm needs it. EtcdBackupNexus needs blob storage, which BYOH
  # sites lack, so every node also gets the local etcd snapshot timer
  # here, whether it booted ubuntu-noble or a ready machine image; it
  # runs only where kubeadm's etcd runs.
  label def write_endpoint_hosts
    kubernetes_cluster.write_endpoint_hosts(vm)
    vm.sshable.cmd("sudo /home/ubi/kubernetes/bin/etcd-snapshot install-timer")
    hop_assign_role
  end

  # Upstream joins through the apiserver load balancer on 443; BYOH nodes
  # go to the apiservers' own port.
  def endpoint_port
    kubernetes_cluster.location.byoh? ? KubernetesCluster::BYOH_APISERVER_PORT : 443
  end

  label def assign_role
    hop_join_worker if kubernetes_nodepool

    hop_init_cluster if kubernetes_cluster.nodes.count == 1

    hop_join_control_plane
  end

  label def init_cluster
    state = vm.sshable.d_check("init_kubernetes_cluster")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeInitClusterFailed", node.ubid)&.incr_resolve
      hop_wait_api_server_lb
    when "NotStarted"
      params = {
        node_name: vm.name,
        cluster_name: kubernetes_cluster.name,
        lb_hostname: kubernetes_cluster.endpoint,
        port: endpoint_port.to_s,
        private_subnet_cidr4: kubernetes_cluster.private_subnet.net4,
        private_subnet_cidr6: kubernetes_cluster.private_subnet.net6,
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
        service_subnet_cidr6: random_ula_cidr,
      }
      # BYOH: the location's service network, kept per cluster.
      params[:service_subnet_cidr4] = kubernetes_cluster.byoh_service_cidr4.to_s if kubernetes_cluster.byoh_service_cidr4
      # BYOH: the pinned patch the node installed, not kubeadm's stable-1.
      params[:kubernetes_version] = install_spec["kubernetes_version"] if kubernetes_cluster.location.byoh?
      vm.sshable.d_run("init_kubernetes_cluster", "/home/ubi/kubernetes/bin/init-cluster", stdin: JSON.generate(params), log: false)
      nap 30
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("init kubernetes cluster failed", {logs: vm.sshable.d_logs("init_kubernetes_cluster")})
      Prog::PageNexus.assemble(
        "init kubernetes cluster failed on node #{node.ubid}",
        ["KubernetesNodeInitClusterFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def wait_api_server_lb
    kubernetes_cluster.client.kubectl("get --raw=/healthz")
    hop_install_cni
  rescue RuntimeError
    nap 5
  end

  label def join_control_plane
    state = vm.sshable.d_check("join_control_plane")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeJoinControlPlaneFailed", node.ubid)&.incr_resolve
      hop_install_cni
    when "NotStarted"
      cp_sshable = kubernetes_cluster.sshable
      params = {
        is_control_plane: true,
        node_name: vm.name,
        endpoint: "#{kubernetes_cluster.endpoint}:#{endpoint_port}",
        join_token: cp_sshable.cmd("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).chomp,
        certificate_key: cp_sshable.cmd("sudo kubeadm init phase upload-certs --upload-certs", log: false)[/certificate key:\n(.*)/, 1],
        discovery_token_ca_cert_hash: cp_sshable.cmd("sudo kubeadm token create --print-join-command", log: false)[/discovery-token-ca-cert-hash (\S+)/, 1],
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
      }
      vm.sshable.d_run("join_control_plane", "kubernetes/bin/join-node", stdin: JSON.generate(params), log: false)
      nap 15
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("join cp node to cluster failed", {logs: vm.sshable.d_logs("join_control_plane")})
      Prog::PageNexus.assemble(
        "join cp node to cluster failed on node #{node.ubid}",
        ["KubernetesNodeJoinControlPlaneFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def join_worker
    state = vm.sshable.d_check("join_worker")
    case state
    when "Succeeded"
      Page.from_tag_parts("KubernetesNodeJoinWorkerFailed", node.ubid)&.incr_resolve
      hop_install_cni
    when "NotStarted"
      cp_sshable = kubernetes_cluster.sshable
      params = {
        is_control_plane: false,
        node_name: vm.name,
        endpoint: "#{kubernetes_cluster.endpoint}:#{endpoint_port}",
        join_token: cp_sshable.cmd("sudo kubeadm token create --ttl 24h --usages signing,authentication", log: false).tr("\n", ""),
        discovery_token_ca_cert_hash: cp_sshable.cmd("sudo kubeadm token create --print-join-command", log: false)[/discovery-token-ca-cert-hash (\S+)/, 1],
        node_ipv4: vm.private_ipv4,
        node_ipv6: vm.ip6,
        node_labels: {"ubicloud.com/nodepool" => kubernetes_nodepool.ubid},
      }
      vm.sshable.d_run("join_worker", "kubernetes/bin/join-node", stdin: JSON.generate(params), log: false)
      nap 15
    when "InProgress"
      nap 10
    when "Failed"
      Clog.emit("join worker node to cluster failed", {logs: vm.sshable.d_logs("join_worker")})
      Prog::PageNexus.assemble(
        "join worker node to cluster failed on node #{node.ubid}",
        ["KubernetesNodeJoinWorkerFailed", node.ubid],
        node.ubid,
        resource_id: node.id,
      )
      nap 30
    else
      Clog.emit("got unknown state from daemonizer2 check: #{state}")
      nap 30
    end
  end

  label def install_cni
    # BYOH: pods resolve through the cluster DNS address of the cluster's
    # own service network (rhizome/kubernetes/lib/ubi_cni.rb).
    dns_nameserver = ",\n      \"dns_nameserver\": \"#{kubernetes_cluster.byoh_cluster_dns4}\"" if kubernetes_cluster.byoh_cluster_dns4
    cni_config = <<CONFIG
{
  "cniVersion": "1.0.0",
  "name": "ubicni-network",
  "plugins": [
    {
      "type": "ubicni",
      "ranges":{
          "subnet_ipv6": "#{NetAddr::IPv6Net.new(vm.ephemeral_net6.network, NetAddr::Mask128.new(vm.ephemeral_net6.netmask.prefix_len + 1))}",
          "subnet_ula_ipv6": "#{vm.user_nic.private_ipv6}",
          "subnet_ipv4": "#{vm.user_nic.private_ipv4}"
      }#{dns_nameserver}
    },
    {
      "type": "portmap",
      "capabilities": {"portMappings": true}
    }
  ]
}
CONFIG
    vm.sshable.cmd("sudo tee /etc/cni/net.d/ubicni-config.conflist", stdin: cni_config)
    hop_approve_new_csr
  end

  label def approve_new_csr
    approved_csr = kubernetes_cluster.client.get_csr(node.name, csr_status: "Approved")
    if approved_csr.empty?
      pending_csr = kubernetes_cluster.client.get_csr(node.name, csr_status: "Pending")
      nap 5 if pending_csr.empty?
      kubernetes_cluster.client.approve_csr(pending_csr)
    end
    kubernetes_cluster.incr_sync_internal_dns_config
    kubernetes_cluster.incr_sync_worker_mesh
    kubernetes_cluster.incr_update_billing_records
    kubernetes_cluster.incr_sync_endpoint_hosts if kubernetes_nodepool.nil? && kubernetes_cluster.location.byoh?
    node.incr_configure_metrics
    pop({node_id: node.id})
  end

  label def destroy
    if node_id
      node_ubid = UBID.to_ubid(node_id)
      tags = %w[KubernetesNodeInitClusterFailed KubernetesNodeJoinControlPlaneFailed KubernetesNodeJoinWorkerFailed]
      tags += ["ByohK8sNodeInstall"] if first_boot_install
      tags.each do
        Page.from_tag_parts(it, node_ubid)&.incr_resolve
      end
    end
    Page.from_tag_parts("ByohK8sClusterHost", kubernetes_cluster.ubid)&.incr_resolve if kubernetes_cluster.byoh_single_host

    pop "provisioning canceled"
  end
end
