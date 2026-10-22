#  frozen_string_literal: true

require_relative "../../model"
require_relative "../../lib/net_ssh"

class KubernetesCluster < Sequel::Model
  one_to_one :strand, key: :id
  many_to_one :api_server_lb, class: :LoadBalancer, read_only: true
  many_to_one :services_lb, class: :LoadBalancer
  many_to_one :private_subnet, read_only: true
  many_to_one :project, read_only: true
  many_to_many :cp_vms, join_table: :kubernetes_node, right_key: :vm_id, class: :Vm, order: :created_at, conditions: {kubernetes_nodepool_id: nil}, read_only: true
  one_to_many :nodes, class: :KubernetesNode, order: :created_at, conditions: {kubernetes_nodepool_id: nil}, read_only: true
  one_to_many :functional_nodes, class: :KubernetesNode, order: :created_at, conditions: {kubernetes_nodepool_id: nil, state: ["active", "renewing_certs"]}, read_only: true
  one_to_many :nodepools, class: :KubernetesNodepool, read_only: true, order: :name
  one_to_many :active_billing_records, class: :BillingRecord, key: :resource_id, read_only: true, &:active
  many_to_one :location, read_only: true
  one_to_one :kubernetes_etcd_backup, read_only: true

  dataset_module Pagination

  plugin ResourceMethods, encrypted_columns: :kubeconfig
  plugin SemaphoreMethods, :destroy, :sync_kubernetes_services, :upgrade, :upgrade_nodepools, :install_metrics_server, :sync_worker_mesh, :install_csi, :sync_csi_config, :update_billing_records, :sync_internal_dns_config, :sync_kubeconfig, :install_prometheus_rbac, :sync_endpoint_hosts
  include HealthMonitorMethods

  def validate
    super
    errors.add(:cp_node_count, "must be a positive integer") unless cp_node_count.is_a?(Integer) && cp_node_count > 0
    errors.add(:version, "must be a valid Kubernetes version") unless Option.kubernetes_versions.include?(version)
    # Checked when the version is set, so that a cluster whose pin is
    # withdrawn later can still be saved.
    if changed_columns.include?(:version) && location.byoh? && !ByohK8sPins.pinned?(version)
      errors.add(:version, "has no pinned node packages on BYOH locations (lib/byoh_k8s_pins.rb)")
    end
    Validation::CsiConfigValidator.validate(csi_config || {}, errors)
  end

  def rendered_csi_config
    Validation::CsiConfigValidator::DEFAULTS.merge(csi_config)
  end

  def set_csi_external_endpoints(value)
    update_csi_config("EXTERNAL_ENDPOINTS" => value)
  end

  def set_csi_disk_limit_gb(value)
    update_csi_config("DISK_LIMIT_GB" => value)
  end

  def set_csi_reserve_percent(value)
    update_csi_config("RESERVE_PERCENT" => value)
  end

  def update_csi_config(config)
    config = config.to_h { |key, value| [key, value && Validation::CsiConfigValidator.canonicalize(key, value.to_s)] }
    DB.transaction do
      update(csi_config: csi_config.merge(config).compact)
      incr_sync_csi_config
    end
  end

  def display_state
    label = strand.label
    return "deleting" if destroying_set? || destroy_set?
    return "upgrading" if upgrading?
    return "running" if label == "wait" && !kubeconfig.nil?

    "creating"
  end

  def display_location
    location.display_name
  end

  def path
    "/location/#{display_location}/kubernetes-cluster/#{name}"
  end

  # The apiserver endpoint the nodes use. BYOH sites run no Ubicloud DNS
  # and their nodes do not reach the apiserver load balancer, so there it
  # is a name each node maps to the control-plane VMs in /etc/hosts
  # (#endpoint_hosts_entry), served on the apiservers' own port.
  def endpoint
    location.byoh? ? internal_endpoint_name : api_server_lb.hostname
  end

  # On a BYOH location: the name under the location's hostname suffix,
  # which create_load_balancers stores on the apiserver load balancer, or
  # a name under the reserved .internal TLD. Read from the load balancer,
  # so a later change of the suffix never renames a cluster: the name is
  # in its certificates and in every node's kubelet.conf.
  def internal_endpoint_name
    api_server_lb.custom_hostname || "#{ubid}.k8s.internal"
  end

  BYOH_APISERVER_PORT = 6443

  # The /etc/hosts entry of a node on a BYOH location: the private IPv4s
  # of the control-plane nodes that are not leaving. Clients try them in
  # order, so the node's own address goes last: a control-plane node that
  # is joining has no apiserver yet. Nodes join one control-plane node at
  # a time, so only the newest address may belong to a VM that has not
  # booted.
  def endpoint_hosts_entry(vm)
    cp_vms = functional_nodes(eager: {vm: :nics}).map(&:vm)
    ordered = cp_vms.reject { it.id == vm.id }
    ordered << vm if ordered.length < cp_vms.length
    {"name" => internal_endpoint_name, "ips" => ordered.map(&:private_ipv4_string)}
  end

  def write_endpoint_hosts(vm)
    vm.sshable.cmd("sudo kubernetes/bin/sync-hosts-entry", stdin: JSON.generate(endpoint_hosts_entry(vm)))
  end

  # The address customers reach the apiserver load balancer on: a current
  # control-plane VM whose apiserver port is up, else any current one. It
  # is the VM's public IPv4, or its pool IPv4 when the location's
  # Kubernetes endpoint is pool. Nil while no such VM has one.
  def client_endpoint_ip
    profile = location.byoh_kubernetes_profile || ByohKubernetesProfile.new({})
    up_vm_ids = LoadBalancerVm
      .where(load_balancer_id: api_server_lb_id, id: LoadBalancerVmPort.where(state: "up").select(:load_balancer_vm_id))
      .select_map(:vm_id)
    up, others = functional_nodes(eager: {vm: :assigned_vm_address}).map(&:vm).partition { up_vm_ids.include?(it.id) }
    (up + others).lazy.filter_map { profile.client_ip4(it) }.first
  end

  # The cluster DNS Service address of a BYOH cluster: the tenth address
  # of its service network, where kubeadm puts it. Nil for upstream
  # clusters, whose nodes keep 10.96.0.10.
  def byoh_cluster_dns4
    byoh_service_cidr4&.nth(10)&.to_s
  end

  # The host customers reach the apiserver load balancer on, port 443,
  # on a BYOH location: the suffix name, or a control-plane VM's address.
  # Nil while neither exists.
  def byoh_api_server_host
    api_server_lb&.custom_hostname || client_endpoint_ip
  end

  def byoh_api_server_url
    host = byoh_api_server_host
    "https://#{host}:443" if host
  end

  # Where a LoadBalancer Service is reached on a BYOH location: the
  # services load balancer's suffix name, or the address of each worker
  # VM, all of which forward the Service ports to the healthy workers.
  # Empty until the load balancer or a worker address exists.
  def byoh_services_endpoints
    return [] unless services_lb
    return [services_lb.custom_hostname] if services_lb.custom_hostname

    profile = location.byoh_kubernetes_profile || ByohKubernetesProfile.new({})
    nodepools(eager: {vms: :assigned_vm_address}).flat_map(&:vms).filter_map { profile.client_ip4(it) }.uniq.sort
  end

  # A BYOH site runs no VictoriaMetrics unless its operator sets one up
  # (docs/byoh/KUBERNETES.md), so the charts could only fail; in
  # development the client would fall back to localhost:8428.
  def byoh_metrics_unavailable?
    location.byoh? && !Config.victoria_metrics_endpoint_override &&
      VictoriaMetricsResource.where(project_id: [Config.kubernetes_service_project_id, Config.victoria_metrics_service_project_id].compact).empty?
  end

  def client(session: sshable.connect)
    Kubernetes::Client.new(self, session)
  end

  def sshable
    functional_nodes.first.sshable
  end

  def services_load_balancer_name
    "#{ubid}-services"
  end

  def apiserver_load_balancer_name
    "#{ubid}-apiserver"
  end

  def self.kubeconfig(vm)
    rbac_token = vm.sshable.cmd("kubectl --kubeconfig <(sudo cat /etc/kubernetes/admin.conf) -n kube-system get secret k8s-access -o jsonpath='{.data.token}' | base64 -d", log: false)
    admin_kubeconfig = vm.sshable.cmd("sudo cat /etc/kubernetes/admin.conf", log: false)
    kubeconfig = YAML.safe_load(admin_kubeconfig)
    kubeconfig["users"].each do |user|
      user["user"].delete("client-certificate-data")
      user["user"].delete("client-key-data")
      user["user"]["token"] = rbac_token
    end
    kubeconfig.to_yaml
  end

  def generate_kubeconfig(swallow_connection_exception: false)
    return self.class.kubeconfig(cp_vms.first) unless location.byoh?

    byoh_client_kubeconfig(self.class.kubeconfig(functional_nodes.first&.vm || cp_vms.first))
  rescue *Sshable::SSH_CONNECTION_ERRORS
    raise unless swallow_connection_exception
  end

  # admin.conf names the internal endpoint, which only the nodes resolve.
  # Customers reach the apiserver load balancer on a control-plane VM's
  # address, or on the suffix name when the operator publishes it
  # (bin/byoh-k8s dns), port 443. tls-server-name keeps the check on the
  # internal name, which every apiserver certificate carries, so the file
  # works whichever control-plane VM answers. It names a current one:
  # sync_endpoint_hosts regenerates it on each control-plane change.
  def byoh_client_kubeconfig(admin_kubeconfig)
    kubeconfig = YAML.safe_load(admin_kubeconfig)
    server = "https://#{byoh_api_server_host || internal_endpoint_name}:443"
    kubeconfig["clusters"].each do |cluster|
      cluster["cluster"]["server"] = server
      cluster["cluster"]["tls-server-name"] = internal_endpoint_name
    end
    kubeconfig.to_yaml
  end

  def internal_cp_vm_firewall
    Firewall.first(project_id: Config.kubernetes_service_project_id, name: "#{ubid}-cp-vm-firewall")
  end

  def internal_worker_vm_firewall
    Firewall.first(project_id: Config.kubernetes_service_project_id, name: "#{ubid}-worker-vm-firewall")
  end

  def vm_diff_for_lb(load_balancer)
    worker_vms = nodepools(eager: :vms).flat_map(&:vms)
    worker_vm_ids = worker_vms.map(&:id).to_set
    lb_vms = load_balancer.load_balancer_vms(eager: :vm).map(&:vm)
    lb_vm_ids = lb_vms.map(&:id).to_set

    extra_vms = lb_vms.reject { |vm| worker_vm_ids.include?(vm.id) }
    missing_vms = worker_vms.reject { |vm| lb_vm_ids.include?(vm.id) }
    [extra_vms, missing_vms]
  end

  def port_diff_for_lb(load_balancer, desired_ports)
    lb_ports_hash = load_balancer.ports.to_h { |p| [[p.src_port, p.dst_port], p.id] }
    missing_ports = desired_ports - lb_ports_hash.keys
    extra_ports = (lb_ports_hash.keys - desired_ports).map { |p| LoadBalancerPort[id: lb_ports_hash[p]] }

    [extra_ports, missing_ports]
  end

  def firewall_rule_diff_for_lb(load_balancer)
    existing = internal_worker_vm_firewall
      .firewall_rules_dataset
      .where(Sequel[:description].like("k8s-svc-lb:%"))
      .all
    existing_by_key = existing.to_h { |r| [[r.cidr.to_s, r.port_range.begin], r] }
    desired_keys = load_balancer.ports_dataset.all.flat_map { |p| [["0.0.0.0/0", p.src_port], ["::/0", p.src_port]] }

    missing_keys = desired_keys - existing_by_key.keys
    extra_rules = (existing_by_key.keys - desired_keys).map { existing_by_key[it] }
    [extra_rules, missing_keys]
  end

  def kubeadm_recorded_version
    raw = client.kubectl("-n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}'")
    YAML.safe_load(raw)["kubernetesVersion"]
  end

  def kubeadm_recorded_minor_version
    kubeadm_recorded_version&.[](/^v\d+\.\d+/)
  end

  def available_upgrade_version
    candidate = Option.kubernetes_upgrade_candidate(version)
    candidate unless candidate && byoh_unpinned?(candidate)
  end

  # The next version, when a BYOH location cannot upgrade to it because
  # its node packages are not pinned (ByohK8sPins).
  def unpinned_upgrade_version
    candidate = Option.kubernetes_upgrade_candidate(version)
    candidate if candidate && byoh_unpinned?(candidate)
  end

  def byoh_unpinned?(target)
    location.byoh? && !ByohK8sPins.pinned?(target)
  end

  def init_health_monitor_session
    {
      ssh_session: sshable.start_fresh_session,
    }
  end

  def check_pulse(session:, previous_pulse:)
    reading = begin
      k8s_client = client(session: session[:ssh_session])
      incr_sync_kubernetes_services if !sync_kubernetes_services_set?(cached: false) && k8s_client.any_lb_services_modified?

      pvs = JSON.parse(k8s_client.kubectl("get pv -ojson"))["items"]
      stuck_pvs = pvs.select { Integer(it.dig("metadata", "annotations", "csi.ubicloud.com/migration-retry-count") || "0", 10) >= 3 }

      if stuck_pvs.any?
        Prog::PageNexus.assemble("#{ubid} PV migration stuck",
          ["KubernetesClusterPVMigrationStuck", id], ubid,
          resource_id: id, extra_data: {stuck_pvs: stuck_pvs.map { it.dig("metadata", "name") }})
        "down"
      else
        Page.from_tag_parts("KubernetesClusterPVMigrationStuck", id)&.incr_resolve
        "up"
      end
    rescue IOError, Errno::ECONNRESET
      raise
    rescue => e
      Clog.emit("Exception in KubernetesCluster #{ubid}", Util.exception_to_hash(e))
      "down"
    end
    aggregate_readings(previous_pulse:, reading:)
  end

  def install_rhizome
    nodes.map(&:install_rhizome)
  end

  def all_nodes(eager: nil)
    nodes(eager:) + nodepools(eager: {nodes: eager}).flat_map(&:nodes)
  end

  def all_functional_nodes(eager: nil)
    functional_nodes(eager:) + nodepools(eager: {functional_nodes: eager}).flat_map(&:functional_nodes)
  end

  def all_functional_nodes_ready?
    nodes_by_name = JSON.parse(client.kubectl("get nodes -ojson"))
      .fetch("items")
      .to_h { [it.dig("metadata", "name"), it] }
    all_functional_nodes.all? do |fn|
      conditions = nodes_by_name[fn.name]&.dig("status", "conditions") || []
      conditions.any? { it["type"] == "Ready" && it["status"] == "True" }
    end
  end

  def worker_vms
    nodepools(eager: :vms).flat_map(&:vms)
  end

  def worker_functional_nodes
    nodepools(eager: :functional_nodes).flat_map(&:functional_nodes)
  end

  def worker_mesh_nodes
    nodepools(eager: :mesh_nodes).flat_map(&:mesh_nodes)
  end

  UPGRADE_LABELS = %w[upgrade wait_upgrade].freeze

  def upgrading?
    UPGRADE_LABELS.include?(strand.label) || upgrade_set? || upgrade_nodepools_set?
  end

  IDLE_BLOCKING_SEMAPHORES = %w[destroy destroying upgrade upgrade_nodepools].freeze

  def idle?
    strand.label == "wait" && semaphores.none? { IDLE_BLOCKING_SEMAPHORES.include?(it.name) } && nodepools(eager: [:strand, :semaphores]).all?(&:idle?)
  end

  def nodepools_within_version_skew?
    cluster_minor = Option.kubernetes_minor_version(version)
    nodepools_dataset.select_map(:version).all? { Option.kubernetes_minor_version(it) >= cluster_minor - 2 }
  end

  def ready_for_upgrade?
    !available_upgrade_version.nil? && idle?
  end

  def request_upgrade
    fail "Cluster #{ubid} has nodepools more than two minor versions behind" unless nodepools_within_version_skew?
    fail "Cluster #{ubid} is not ready to be upgraded" unless ready_for_upgrade?

    DB.transaction do
      update(version: available_upgrade_version)
      incr_upgrade
    end

    version
  end
end

# Table: kubernetes_cluster
# Columns:
#  id                           | uuid                     | PRIMARY KEY
#  name                         | text                     | NOT NULL
#  cp_node_count                | integer                  | NOT NULL
#  version                      | text                     | NOT NULL
#  created_at                   | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  project_id                   | uuid                     | NOT NULL
#  private_subnet_id            | uuid                     | NOT NULL
#  api_server_lb_id             | uuid                     |
#  target_node_size             | text                     | NOT NULL
#  target_node_storage_size_gib | bigint                   |
#  location_id                  | uuid                     | NOT NULL
#  services_lb_id               | uuid                     |
#  kubeconfig                   | text                     |
#  csi_config                   | jsonb                    | NOT NULL DEFAULT '{}'::jsonb
#  byoh_service_cidr4           | cidr                     |
#  byoh_single_host             | boolean                  |
# Indexes:
#  kubernetes_cluster_pkey                             | PRIMARY KEY btree (id)
#  kubernetes_cluster_project_id_location_id_name_uidx | UNIQUE btree (project_id, location_id, name)
# Check constraints:
#  kubernetes_cluster_byoh_service_cidr4_check | (family(byoh_service_cidr4::inet) = 4)
# Foreign key constraints:
#  kubernetes_cluster_api_server_lb_id_fkey  | (api_server_lb_id) REFERENCES load_balancer(id)
#  kubernetes_cluster_location_id_fkey       | (location_id) REFERENCES location(id)
#  kubernetes_cluster_private_subnet_id_fkey | (private_subnet_id) REFERENCES private_subnet(id)
#  kubernetes_cluster_project_id_fkey        | (project_id) REFERENCES project(id)
#  kubernetes_cluster_services_lb_id_fkey    | (services_lb_id) REFERENCES load_balancer(id)
# Referenced By:
#  kubernetes_etcd_backup | kubernetes_etcd_backup_kubernetes_cluster_id_fkey | (kubernetes_cluster_id) REFERENCES kubernetes_cluster(id)
#  kubernetes_node        | kubernetes_node_kubernetes_cluster_id_fkey        | (kubernetes_cluster_id) REFERENCES kubernetes_cluster(id)
#  kubernetes_nodepool    | kubernetes_nodepool_kubernetes_cluster_id_fkey    | (kubernetes_cluster_id) REFERENCES kubernetes_cluster(id)
