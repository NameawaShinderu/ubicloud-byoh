# frozen_string_literal: true

require "netaddr"

# The Kubernetes settings of a BYOH location, stored in
# location.byoh_kubernetes (docs/byoh/KUBERNETES.md).
#
# #errors lists every problem with the stored hash. The readers fill in
# defaults; they assume #errors is empty.
class ByohKubernetesProfile
  KEYS = %w[enabled hostname_suffix endpoint service_cidr4 pod_cidr4_base].freeze

  # The first one is the default.
  ENDPOINTS = %w[public pool].freeze

  # kubeadm's own serviceSubnet, which clusters get when the location sets
  # none (rhizome/kubernetes/bin/init-cluster).
  DEFAULT_SERVICE_CIDR4 = "10.96.0.0/12"

  # kube-apiserver refuses a service range of more than 20 host bits; a
  # range smaller than a /24 leaves too few Service addresses.
  SERVICE_PREFIXES = 12..24

  # Lowercase DNS labels, at least two of them.
  HOSTNAME_SUFFIX = /\A(?=.{1,200}\z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

  def initialize(hash)
    @raw = hash.respond_to?(:to_hash) ? hash.to_hash.transform_keys(&:to_s) : hash
  end

  def to_h
    @raw
  end

  def enabled?
    @raw["enabled"] == true
  end

  def hostname_suffix
    @raw["hostname_suffix"]
  end

  def endpoint
    @raw.fetch("endpoint", ENDPOINTS.first)
  end

  def service_cidr4
    NetAddr::IPv4Net.parse(@raw.fetch("service_cidr4", DEFAULT_SERVICE_CIDR4))
  end

  def service_cidr4_default?
    !@raw.key?("service_cidr4")
  end

  def errors
    return ["must be a JSON object"] unless @raw.is_a?(Hash)

    errors = (@raw.keys - KEYS).map { "unknown key #{it}" }
    errors << "enabled must be true or false" unless [true, false].include?(@raw["enabled"])
    errors << "endpoint must be one of #{ENDPOINTS.join(", ")}" if @raw.key?("endpoint") && !ENDPOINTS.include?(@raw["endpoint"])
    if @raw.key?("hostname_suffix") && !HOSTNAME_SUFFIX.match?(@raw["hostname_suffix"].to_s)
      errors << "hostname_suffix #{@raw["hostname_suffix"]} must be a lowercase DNS name of at least two labels, such as k8s.example.com"
    end
    if @raw.key?("service_cidr4")
      net = private_net4(@raw["service_cidr4"])
      if net.nil?
        errors << "service_cidr4 #{@raw["service_cidr4"]} must be an RFC 1918 IPv4 network without host bits"
      elsif !SERVICE_PREFIXES.cover?(net.netmask.prefix_len)
        errors << "service_cidr4 #{net} must be a /#{SERVICE_PREFIXES.first} to /#{SERVICE_PREFIXES.last}"
      end
    end
    if @raw.key?("pod_cidr4_base") && private_net4(@raw["pod_cidr4_base"]).nil?
      errors << "pod_cidr4_base #{@raw["pod_cidr4_base"]} must be an RFC 1918 IPv4 network without host bits"
    end
    errors
  end

  # The site networks the service network overlaps, as [what, cidr]
  # pairs: a Service address there would hide that address from every
  # pod. network_profile is the location's ByohNetworkProfile, or the one
  # a pending change would store.
  def site_overlaps(location, network_profile = location.byoh_profile)
    self.class.overlaps(location, service_cidr4, network_profile)
  end

  def self.overlaps(location, service, network_profile, networks = site_networks(location, network_profile))
    networks.flat_map { |what, nets| nets.select { ByohNetworkProfile.overlap?(it, service) }.map { [what, it] } }
  end

  def self.site_networks(location, network_profile)
    pools = Address.where(routed_to_host_id: VmHost.where(location_id: location.id).select(:id)).select_map(:cidr)
    {
      "underlay_cidrs" => network_profile.underlay_cidrs, "overlay_ipv4_cidrs" => network_profile.overlay_ipv4_cidrs,
      "cp_source_cidrs" => network_profile.cp_source_cidrs, "an IPv4 pool" => pools,
    }
  end
  private_class_method :site_networks

  # Where free_service_cidr4 looks for a /16, in order: kubeadm's default
  # range first, so the pick usually keeps its 10.96.0.10 DNS address.
  SERVICE_SEARCH_RANGES = %w[10.96.0.0/12 172.16.0.0/12 10.0.0.0/8 192.168.0.0/16].freeze

  # The first /16 of SERVICE_SEARCH_RANGES that overlaps none of the
  # site's networks, or nil. It stays outside overlay_ipv4_cidrs, where
  # the clusters' pod networks come from.
  def self.free_service_cidr4(location, network_profile)
    networks = site_networks(location, network_profile)
    SERVICE_SEARCH_RANGES.each do |range|
      net = NetAddr::IPv4Net.parse(range)
      (0...2**(16 - net.netmask.prefix_len)).each do |i|
        candidate = NetAddr::IPv4Net.new(NetAddr::IPv4.new(net.network.addr + (i << 16)), NetAddr::Mask32.new(16))
        return candidate if overlaps(location, candidate, network_profile, networks).empty?
      end
    end
    nil
  end

  # The service networks the location's existing clusters recorded when
  # they were created (kubernetes_cluster.byoh_service_cidr4). A later
  # change of service_cidr4 leaves them in use, so the site's networks
  # must keep clear of them too.
  def self.cluster_service_cidr4s(location)
    KubernetesCluster.where(location_id: location.id).exclude(byoh_service_cidr4: nil).distinct.select_order_map(:byoh_service_cidr4)
  end

  # Like #site_overlaps for the service networks of existing clusters
  # other than except, as [service network, what, cidr] triples.
  def self.cluster_site_overlaps(location, network_profile = location.byoh_profile, except: nil)
    cluster_service_cidr4s(location).reject { it.to_s == except.to_s }.flat_map do |service|
      overlaps(location, service, network_profile).map { [service, *it] }
    end
  end

  # Whether some host of the location has an unreserved public or nat
  # IPv4 pool address, which every cluster node needs.
  def self.internet_pool?(location)
    !DB[:ipv4_address].join(:address, [:cidr]).join(:vm_host, id: :routed_to_host_id)
      .where(Sequel[:vm_host][:location_id] => location.id, Sequel[:ipv4_address][:reserved] => false, Sequel[:address][:exposure] => VmHost::IP4_EXPOSURE_POOLS["internet"])
      .empty?
  end

  # The names of a cluster's endpoints under the hostname suffix, built
  # like upstream's load balancer hostnames
  # (KubernetesClusterNexus#create_load_balancers); nil without a suffix,
  # where the clusters use IP endpoints.
  def apiserver_hostname(cluster)
    "#{cluster.name}-apiserver-#{cluster.ubid[-5..]}.#{hostname_suffix}" if hostname_suffix
  end

  def services_hostname(cluster)
    "#{cluster.name}-services-#{cluster.ubid[-5..]}.#{hostname_suffix}" if hostname_suffix
  end

  # The IPv4 customers reach a node VM on: its public address, or with
  # endpoint pool its pool address. Nil while the VM has none.
  def client_ip4(vm)
    ((endpoint == "pool") ? vm.ip4 : vm.public_ip4)&.to_s
  end

  # One line for bin/byoh-location show.
  def summary
    return "off" unless enabled?

    cidr = "#{service_cidr4}#{" (default)" if service_cidr4_default?}"
    "on (endpoint #{endpoint}, service CIDR #{cidr}, hostname suffix #{hostname_suffix || "none (IP endpoints)"})"
  end

  private

  def private_net4(value)
    net = ByohNetworkProfile.parse_cidr(value.to_s)
    net if net.is_a?(NetAddr::IPv4Net) && ByohNetworkProfile::RFC1918.any? { ByohNetworkProfile.covers?(it, net) }
  end
end
