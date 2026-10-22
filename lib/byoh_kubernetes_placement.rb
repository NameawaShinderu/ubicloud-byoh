# frozen_string_literal: true

require "netaddr"

# Where the nodes of a BYOH Kubernetes cluster go, and which IPv4
# networks the cluster uses (docs/byoh/KUBERNETES.md).
#
# Single host: VMs on two hosts with ULA IPv6 reach each other only over
# routes the operator runs between the hosts (byoh_network ula_underlay
# "operator"). Without them ("none", or "mesh" before ROADMAP M10) a
# cluster spread over two hosts would have nodes that cannot reach each
# other, so every node of a cluster goes on the host of its first
# control-plane node, and more than one control-plane node is refused:
# on one host it gives no real HA.
module ByohKubernetesPlacement
  ULA = "fc00::/7"

  CLUSTER_SUBNET_PREFIX = 16

  def self.single_host?(location)
    return false unless location.byoh?
    return false if location.byoh_profile.ula_underlay == "operator"

    !VmHost.where(location_id: location.id).where(Sequel.lit("net6 <<= ?::cidr", ULA)).empty?
  end

  # The host of the cluster's first placed control-plane node, which every
  # later node of a single-host cluster is forced onto.
  def self.host_id(cluster)
    cluster.cp_vms_dataset.exclude(vm_host_id: nil).unordered.order(Sequel[:vm][:created_at]).get(Sequel[:vm][:vm_host_id])
  end

  def self.validate_cp_node_count(location, count)
    return unless count > 1 && single_host?(location)

    fail Validation::ValidationFailed.new({cp_nodes: "This location keeps every node of a cluster on one host, so #{count} control-plane nodes give no high availability; use 1"})
  end

  # An error message when no host could hold the nodes (the VmSize of
  # each), plus one node of the largest size, which an upgrade creates
  # before it retires an old one: their cores, their memory in 1G
  # hugepages, and a free public or nat IPv4 pool address for each, which
  # every node takes on that host. For an existing cluster (cluster:) the
  # check follows the placement recorded when it was created, and only
  # its host counts. Advisory: the allocator still decides, and other VMs
  # may take the room meanwhile.
  def self.headroom_error(location, sizes, cluster: nil)
    return if sizes.empty? || !(cluster ? cluster.byoh_single_host : single_host?(location))

    sizes += [sizes.max_by { [it.vcpus, it.memory_gib] }]
    hosts = VmHost.where(location_id: location.id, allocation_state: "accepting", family: "standard", virt_tier: "kvm", arch: "x64").exclude(total_cpus: nil)
    host_id = host_id(cluster) if cluster
    hosts = hosts.where(id: host_id) if host_id
    hosts = hosts.all
    free_ip4 = free_internet_ip4(hosts.map(&:id))
    room = hosts.map do |host|
      need_cores = sizes.sum { [1, it.vcpus * host.total_cores / host.total_cpus].max }
      [host.total_cores - host.used_cores, host.total_hugepages_1g - host.used_hugepages_1g, free_ip4.fetch(host.id, 0), need_cores, sizes.sum(&:memory_gib), sizes.length]
    end
    return if room.any? { |free_cores, free_memory, free_ips, need_cores, need_memory, need_ips| need_cores <= free_cores && need_memory <= free_memory && need_ips <= free_ips }

    where = host_id ? "the cluster's host" : "any host of this location"
    nodes = "#{sizes.length - 1} node#{"s" unless sizes.length == 2} plus one for upgrades"
    if (best = room.max)
      "This location keeps every node of a cluster on one host, and #{where} lacks room for #{nodes}: they need #{best[3]} cores, #{best[4]} GiB and #{best[5]} public or nat IPv4 addresses, it has #{best[0]} cores, #{best[1]} GiB and #{best[2]} addresses free"
    else
      "This location keeps every node of a cluster on one host, and #{where} accepts no new VMs"
    end
  end

  # The number of unassigned, unreserved public or nat IPv4 pool
  # addresses of each of the hosts, by host id, as the allocator counts
  # them for a VM with ip4_exposure internet.
  def self.free_internet_ip4(host_ids)
    DB[:ipv4_address].left_join(:assigned_vm_address, ip: :ip).join(:address, [:cidr])
      .where(Sequel[:assigned_vm_address][:ip] => nil, Sequel[:ipv4_address][:reserved] => false,
        Sequel[:address][:exposure] => VmHost::IP4_EXPOSURE_POOLS["internet"], Sequel[:address][:routed_to_host_id] => host_ids)
      .group_and_count(Sequel[:address][:routed_to_host_id]).to_hash(:routed_to_host_id, :count)
  end
  private_class_method :free_internet_ip4

  # A free /16 for a cluster's private subnet, which is also its pod
  # network: from the location's overlay_ipv4_cidrs, else from upstream's
  # private ranges, never overlapping the service network, the site's
  # underlay, cp_source or pools, upstream's banned ranges, or the
  # project's other subnets in the location.
  def self.cluster_subnet4(location, project, service_cidr4)
    profile = location.byoh_profile
    sources = profile.overlay_ipv4_cidrs.select { it.is_a?(NetAddr::IPv4Net) }
    sources = PrivateSubnet::PRIVATE_SUBNET_RANGES.keys.map { NetAddr::IPv4Net.parse(it) } if sources.empty?
    taken = [
      service_cidr4, *profile.underlay_cidrs, *profile.cp_source_cidrs, *PrivateSubnet::BANNED_IPV4_SUBNETS,
      *Address.where(routed_to_host_id: VmHost.where(location_id: location.id).select(:id)).select_map(:cidr),
      *project.private_subnets_dataset.where(location_id: location.id).select_map(:net4),
    ]
    free = sources.flat_map { subnets(it) }.reject { |net| taken.any? { ByohNetworkProfile.overlap?(it, net) } }
    free.sample || fail(Validation::ValidationFailed.new({location: "No free /#{CLUSTER_SUBNET_PREFIX} is left in #{sources.join(", ")} for the cluster's private subnet"}))
  end

  def self.subnets(net)
    bits = CLUSTER_SUBNET_PREFIX - net.netmask.prefix_len
    return [] if bits < 0

    (0...2**bits).map { NetAddr::IPv4Net.new(NetAddr::IPv4.new(net.network.addr + (it << (32 - CLUSTER_SUBNET_PREFIX))), NetAddr::Mask32.new(CLUSTER_SUBNET_PREFIX)) }
  end
  private_class_method :subnets
end
