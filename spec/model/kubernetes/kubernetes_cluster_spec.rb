# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe KubernetesCluster do
  subject(:kc) {
    Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "kc-name",
      version: Option.selectable_kubernetes_versions.first,
      location_id: Location::HETZNER_FSN1_ID,
      cp_node_count: 3,
      project_id: project.id,
      target_node_size: "standard-2",
    ).subject
  }

  let(:project) { Project.create(name: "test") }

  before {
    allow(Config).to receive(:kubernetes_service_project_id).and_return(project.id)
  }

  it "displays location properly" do
    expect(kc.display_location).to eq("eu-central-h1")
  end

  it "names the cluster DNS address of a BYOH cluster's service network" do
    expect(kc.byoh_service_cidr4).to be_nil
    expect(kc.byoh_cluster_dns4).to be_nil
    kc.update(byoh_service_cidr4: "172.30.0.0/16")
    expect(kc.reload.byoh_cluster_dns4).to eq "172.30.0.10"
  end

  it "returns path" do
    expect(kc.path).to eq("/location/eu-central-h1/kubernetes-cluster/kc-name")
  end

  it "#display_state shows appropriate state" do
    np = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: kc.id).subject

    kc.strand.update(label: "wait")
    np.strand.update(label: "wait")
    kc.reload
    expect(kc.display_state).to eq "creating"

    kc.update(kubeconfig: "stored")
    expect(kc.display_state).to eq "running"

    kc.strand.update(label: "start")
    kc.reload
    expect(kc.display_state).to eq "creating"

    kc.strand.update(label: "upgrade")
    np.strand.update(label: "wait")
    kc.reload
    expect(kc.display_state).to eq "upgrading"

    kc.strand.update(label: "wait_upgrade")
    kc.reload
    expect(kc.display_state).to eq "upgrading"

    kc.strand.update(label: "wait")
    kc.incr_upgrade
    kc.reload
    expect(kc.display_state).to eq "upgrading"
    Semaphore.where(strand_id: kc.id, name: "upgrade").delete

    kc.incr_upgrade_nodepools
    kc.reload
    expect(kc.display_state).to eq "upgrading"
    Semaphore.where(strand_id: kc.id, name: "upgrade_nodepools").delete

    kc.incr_destroy
    kc.reload
    expect(kc.display_state).to eq "deleting"
    Semaphore.dataset.destroy
    kc.incr_destroying
    kc.reload
    expect(kc.display_state).to eq "deleting"
  end

  describe "#request_upgrade" do
    before do
      kc.strand.update(label: "wait")
      kc.update(version: Option.selectable_kubernetes_versions[1])
    end

    it "sets the target version and the upgrade semaphore" do
      candidate = kc.available_upgrade_version

      expect(kc.reload.request_upgrade).to eq(candidate)
      expect(kc.reload.version).to eq(candidate)
      expect(kc.upgrade_set?).to be true
    end

    it "raises when the cluster is not idle" do
      kc.strand.update(label: "upgrade")

      expect { kc.reload.request_upgrade }.to raise_error(RuntimeError, "Cluster #{kc.ubid} is not ready to be upgraded")
      expect(kc.reload.version).to eq(Option.selectable_kubernetes_versions[1])
    end

    it "raises when a nodepool is more than two minor versions behind" do
      kc.update(version: Option.kubernetes_versions.first)
      np = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: kc.id).subject
      np.update(version: Option.kubernetes_versions.last)

      expect { kc.reload.request_upgrade }.to raise_error(RuntimeError, "Cluster #{kc.ubid} has nodepools more than two minor versions behind")
      expect(kc.reload.version).to eq(Option.kubernetes_versions.first)
      expect(kc.upgrade_set?).to be false
    end
  end

  it "#ready_for_upgrade? is true only when an upgrade is available and the whole cluster is idle" do
    np1 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np1", node_count: 1, kubernetes_cluster_id: kc.id).subject
    np2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id).subject
    kc.strand.update(label: "wait")
    np1.strand.update(label: "wait")
    np2.strand.update(label: "wait")
    expect(kc.reload.ready_for_upgrade?).to be false

    kc.update(version: Option.selectable_kubernetes_versions[1])
    expect(kc.reload.ready_for_upgrade?).to be true

    np2.strand.update(label: "bootstrap_worker_nodes")
    expect(kc.reload.ready_for_upgrade?).to be false

    np2.strand.update(label: "upgrade")
    expect(kc.reload.ready_for_upgrade?).to be false

    np2.strand.update(label: "wait")
    kc.incr_upgrade
    expect(kc.reload.ready_for_upgrade?).to be false

    Semaphore.where(strand_id: kc.id, name: "upgrade").delete
    kc.incr_upgrade_nodepools
    expect(kc.reload.ready_for_upgrade?).to be false

    Semaphore.where(strand_id: kc.id, name: "upgrade_nodepools").delete
    np2.incr_upgrade_requested
    expect(kc.reload.ready_for_upgrade?).to be false

    Semaphore.where(strand_id: np2.id, name: "upgrade_requested").delete
    np2.incr_scale_worker_count
    expect(kc.reload.ready_for_upgrade?).to be false

    Semaphore.where(strand_id: np2.id, name: "scale_worker_count").delete
    kc.incr_sync_kubeconfig
    expect(kc.reload.ready_for_upgrade?).to be true
  end

  it "#nodepools_within_version_skew? is true only when every nodepool is within two minor versions of the cluster" do
    np1 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np1", node_count: 1, kubernetes_cluster_id: kc.id).subject
    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id)
    expect(kc.nodepools_within_version_skew?).to be true

    np1.update(version: Option.kubernetes_versions[3])
    expect(kc.nodepools_within_version_skew?).to be false

    np1.update(version: Option.kubernetes_versions[2])
    expect(kc.nodepools_within_version_skew?).to be true
  end

  describe "#kubeadm_recorded_version" do
    let(:ssh_session) { Net::SSH::Connection::Session.allocate }
    let(:get_kubeadm_config) { "sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}'" }

    before do
      vm = create_vm
      Sshable.create_with_id(vm)
      KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: kc.id)
      expect(kc.sshable).to receive(:connect).and_return(ssh_session)
    end

    it "returns the kubernetesVersion field from the kubeadm-config ConfigMap" do
      cluster_config = "apiServer: {}\nkubernetesVersion: v1.34.0\n"
      expect(ssh_session).to receive(:_exec!).with(get_kubeadm_config).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(cluster_config, 0))
      expect(kc.kubeadm_recorded_version).to eq("v1.34.0")
    end

    it "extracts the major.minor portion of the recorded version" do
      cluster_config = "apiServer: {}\nkubernetesVersion: v1.34.5\n"
      expect(ssh_session).to receive(:_exec!).with(get_kubeadm_config).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(cluster_config, 0))
      expect(kc.kubeadm_recorded_minor_version).to eq("v1.34")
    end

    it "returns no minor version when the ConfigMap does not record one" do
      expect(ssh_session).to receive(:_exec!).with(get_kubeadm_config).and_return(Net::SSH::Connection::Session::StringWithExitstatus.new("apiServer: {}\n", 0))
      expect(kc.kubeadm_recorded_minor_version).to be_nil
    end
  end

  it "#display_state shows appropriate state when nodepool is deleted" do
    kc.strand.update(label: "wait")
    kc.update(kubeconfig: "stored")
    expect(kc.nodepools).to be_empty
    expect(kc.display_state).to eq "running"
  end

  describe "on a BYOH location" do
    let(:newer) { Option.selectable_kubernetes_versions[0] }
    let(:older) { Option.selectable_kubernetes_versions[1] }
    let(:byoh_kc) {
      location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
        byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
      load_k8s_rates("byoh-1")
      Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-kc", version: older, location_id: location.id, cp_node_count: 1, project_id: project.id).subject
    }

    it "refuses a version without pinned node packages when it is set" do
      pin_k8s_versions(older)
      expect(byoh_kc.valid?).to be true
      byoh_kc.version = newer
      expect(byoh_kc.valid?).to be false
      expect(byoh_kc.errors[:version]).to eq ["has no pinned node packages on BYOH locations (lib/byoh_k8s_pins.rb)"]
      pin_k8s_versions(newer)
      expect(byoh_kc.valid?).to be true
    end

    it "offers an upgrade only to a pinned version" do
      pin_k8s_versions(older)
      expect(byoh_kc.available_upgrade_version).to be_nil
      expect(byoh_kc.unpinned_upgrade_version).to eq newer
      pin_k8s_versions(older, newer)
      expect(byoh_kc.available_upgrade_version).to eq newer
      expect(byoh_kc.unpinned_upgrade_version).to be_nil
      byoh_kc.update(version: newer)
      expect(byoh_kc.unpinned_upgrade_version).to be_nil
    end

    it "keeps upstream's checks elsewhere" do
      expect(kc.unpinned_upgrade_version).to be_nil
      kc.update(version: older)
      expect(kc.unpinned_upgrade_version).to be_nil
    end

    describe "endpoints" do
      let(:api_lb) {
        lb = LoadBalancer.create(private_subnet_id: byoh_kc.private_subnet_id, name: byoh_kc.apiserver_load_balancer_name, health_check_endpoint: "/healthz", project_id: project.id)
        LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 443, dst_port: 6443)
        byoh_kc.update(api_server_lb_id: lb.id)
        lb
      }

      before { pin_k8s_versions(older) }

      def cp_node(ip, age, state: "active", nodepool: nil)
        vm = create_vm(name: "vm-#{ip.tr(".", "-")}", project_id: project.id, location_id: byoh_kc.location_id, created_at: Time.now - age)
        nic = Prog::Vnet::NicNexus.assemble(byoh_kc.private_subnet_id, ipv4_addr: "#{ip}/32").subject
        nic.update(vm_id: vm.id)
        KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: byoh_kc.id, kubernetes_nodepool_id: nodepool&.id, state:, created_at: Time.now - age)
      end

      def net4(node, ip)
        AssignedVmAddress.create(dst_vm_id: node.vm_id, ip:)
      end

      it "names the endpoint under .internal without a hostname suffix" do
        api_lb
        expect(byoh_kc.reload.endpoint).to eq "#{byoh_kc.ubid}.k8s.internal"
        expect(byoh_kc.internal_endpoint_name).to eq "#{byoh_kc.ubid}.k8s.internal"
      end

      it "names the endpoint after the apiserver load balancer's hostname" do
        api_lb.update(custom_hostname: "byoh-kc-apiserver-abcde.k8s.example.com")
        expect(byoh_kc.reload.endpoint).to eq "byoh-kc-apiserver-abcde.k8s.example.com"
      end

      it "keeps upstream's load balancer hostname elsewhere" do
        lb = LoadBalancer.create(private_subnet_id: kc.private_subnet_id, name: "api", health_check_endpoint: "/healthz", project_id: project.id, custom_hostname: "kc-apiserver.k8s.ubicloud.com")
        kc.update(api_server_lb_id: lb.id)
        expect(kc.endpoint).to eq "kc-apiserver.k8s.ubicloud.com"
      end

      it "maps the endpoint to the staying control-plane nodes, the node itself last" do
        api_lb
        first = cp_node("10.0.0.5", 30)
        joining = cp_node("10.0.0.9", 10)
        cp_node("10.0.0.7", 40, state: "draining")
        worker = cp_node("10.0.1.2", 5, nodepool: Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: byoh_kc.id).subject)
        byoh_kc.reload
        name = "#{byoh_kc.ubid}.k8s.internal"
        expect(byoh_kc.endpoint_hosts_entry(joining.vm)).to eq({"name" => name, "ips" => ["10.0.0.5", "10.0.0.9"]})
        expect(byoh_kc.endpoint_hosts_entry(first.vm)).to eq({"name" => name, "ips" => ["10.0.0.9", "10.0.0.5"]})
        expect(byoh_kc.endpoint_hosts_entry(worker.vm)).to eq({"name" => name, "ips" => ["10.0.0.5", "10.0.0.9"]})

        Sshable.create_with_id(worker.vm)
        expect(worker.vm.sshable).to receive(:_cmd).with("sudo kubernetes/bin/sync-hosts-entry", stdin: JSON.generate({"name" => name, "ips" => ["10.0.0.5", "10.0.0.9"]})).and_return("updated\n")
        byoh_kc.write_endpoint_hosts(worker.vm)
      end

      it "prefers a control-plane VM whose apiserver port is up for the client endpoint" do
        down = cp_node("10.0.0.5", 30)
        up = cp_node("10.0.0.9", 20)
        net4(cp_node("10.0.0.7", 40, state: "draining"), "198.51.100.7")
        net4(down, "198.51.100.5")
        net4(up, "198.51.100.9")
        expect(byoh_kc.reload.client_endpoint_ip).to eq "198.51.100.5"

        api_lb.add_vm(down.vm)
        api_lb.add_vm(up.vm)
        api_lb.vm_ports_by_vm(up.vm).update(state: "up")
        expect(byoh_kc.reload.client_endpoint_ip).to eq "198.51.100.9"
      end

      it "takes the public address, or the pool address with endpoint pool" do
        node = cp_node("10.0.0.5", 30)
        expect(byoh_kc.client_endpoint_ip).to be_nil
        AssignedVmAddress.create(dst_vm_id: node.vm_id, ip: "10.98.1.5", external_ip: "203.0.113.5")
        expect(byoh_kc.reload.client_endpoint_ip).to eq "203.0.113.5"
        byoh_kc.location.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true, "endpoint" => "pool"}))
        expect(byoh_kc.reload.client_endpoint_ip).to eq "10.98.1.5"
        byoh_kc.location.update(byoh_kubernetes: nil)
        expect(byoh_kc.reload.client_endpoint_ip).to eq "203.0.113.5"
      end

      it "gives customers the apiserver URL once a control-plane VM has an address, or the suffix name" do
        expect(byoh_kc.byoh_api_server_host).to be_nil
        expect(byoh_kc.byoh_api_server_url).to be_nil
        api_lb
        node = cp_node("10.0.0.5", 30)
        expect(byoh_kc.reload.byoh_api_server_url).to be_nil
        net4(node, "198.51.100.5")
        expect(byoh_kc.reload.byoh_api_server_url).to eq "https://198.51.100.5:443"
        api_lb.update(custom_hostname: "byoh-kc-apiserver-abcde.k8s.example.com")
        expect(byoh_kc.reload.byoh_api_server_url).to eq "https://byoh-kc-apiserver-abcde.k8s.example.com:443"
      end

      it "lists the worker addresses, or the suffix name, as the services endpoints" do
        expect(byoh_kc.byoh_services_endpoints).to eq []
        services_lb = LoadBalancer.create(private_subnet_id: byoh_kc.private_subnet_id, name: byoh_kc.services_load_balancer_name, health_check_endpoint: "/", project_id: project.id)
        byoh_kc.update(services_lb_id: services_lb.id)
        nodepool = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 3, kubernetes_cluster_id: byoh_kc.id).subject
        net4(cp_node("10.0.0.5", 30), "198.51.100.5")
        cp_node("10.0.1.4", 25, nodepool:)
        AssignedVmAddress.create(dst_vm_id: cp_node("10.0.1.3", 20, nodepool:).vm_id, ip: "10.98.1.30", external_ip: "203.0.113.30")
        AssignedVmAddress.create(dst_vm_id: cp_node("10.0.1.2", 10, nodepool:).vm_id, ip: "10.98.1.20", external_ip: "203.0.113.20")
        expect(byoh_kc.reload.byoh_services_endpoints).to eq ["203.0.113.20", "203.0.113.30"]
        byoh_kc.location.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true, "endpoint" => "pool"}))
        expect(byoh_kc.reload.byoh_services_endpoints).to eq ["10.98.1.20", "10.98.1.30"]
        byoh_kc.location.update(byoh_kubernetes: nil)
        expect(byoh_kc.reload.byoh_services_endpoints).to eq ["203.0.113.20", "203.0.113.30"]
        services_lb.update(custom_hostname: "byoh-kc-services-abcde.k8s.example.com")
        expect(byoh_kc.reload.byoh_services_endpoints).to eq ["byoh-kc-services-abcde.k8s.example.com"]
      end

      describe "#generate_kubeconfig" do
        let(:admin_config) {
          <<~YAML
            apiVersion: v1
            kind: Config
            clusters:
              - name: byoh-kc
                cluster:
                  certificate-authority-data: "ca"
                  server: https://#{byoh_kc.ubid}.k8s.internal:6443
            users:
              - name: admin
                user:
                  client-certificate-data: "mocked_cert_data"
                  client-key-data: "mocked_key_data"
          YAML
        }

        def expect_admin_config(node)
          expect(described_class).to receive(:kubeconfig).with(having_attributes(id: node.vm_id)).and_return(admin_config)
        end

        def cluster_entry
          YAML.safe_load(byoh_kc.reload.generate_kubeconfig)["clusters"].first["cluster"]
        end

        it "points at a current control-plane VM with the internal name as the TLS server name" do
          api_lb
          net4(cp_node("10.0.0.7", 40, state: "draining"), "198.51.100.7")
          node = cp_node("10.0.0.5", 30)
          net4(node, "198.51.100.5")
          expect_admin_config(node)
          expect(cluster_entry).to eq({"certificate-authority-data" => "ca", "server" => "https://198.51.100.5:443", "tls-server-name" => "#{byoh_kc.ubid}.k8s.internal"})
        end

        it "points at the suffix name when the cluster has one" do
          api_lb.update(custom_hostname: "byoh-kc-apiserver-abcde.k8s.example.com")
          node = cp_node("10.0.0.5", 30)
          net4(node, "198.51.100.5")
          expect_admin_config(node)
          expect(cluster_entry).to eq({"certificate-authority-data" => "ca", "server" => "https://byoh-kc-apiserver-abcde.k8s.example.com:443", "tls-server-name" => "byoh-kc-apiserver-abcde.k8s.example.com"})
        end

        it "falls back to the internal name while no control-plane VM has an address" do
          api_lb
          node = cp_node("10.0.0.5", 30, state: "draining")
          expect_admin_config(node)
          expect(cluster_entry["server"]).to eq "https://#{byoh_kc.ubid}.k8s.internal:443"
        end
      end
    end
  end

  describe "#available_upgrade_version" do
    it "returns upgrade version when available" do
      kc.update(version: Option.selectable_kubernetes_versions[1])
      expect(kc.available_upgrade_version).to eq(Option.selectable_kubernetes_versions.first)
    end

    it "returns nil when on latest version" do
      expect(kc.available_upgrade_version).to be_nil
    end
  end

  it "initiates a new health monitor session" do
    vm = create_vm
    Sshable.create_with_id(vm)
    KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: kc.id)
    expect(kc.sshable).to receive(:start_fresh_session).and_return("session")

    expect(kc.init_health_monitor_session).to eq({ssh_session: "session"})
  end

  describe "#check_pulse" do
    let(:ssh_session) { Net::SSH::Connection::Session.allocate }
    let(:session) { {ssh_session:} }
    let(:lb) { LoadBalancer.create(private_subnet_id: kc.private_subnet_id, name: "services_lb", health_check_endpoint: "/", project_id: kc.project_id) }
    let(:down_pulse) { {reading: "down", reading_rpt: 5, reading_chg: Time.now - 30} }
    let(:up_pulse) { {reading: "up", reading_rpt: 5, reading_chg: Time.now - 30} }

    before { kc.update(services_lb_id: lb.id) }

    it "checks pulse" do
      LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 80, dst_port: 30000)
      lb_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      pv_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(lb_response).ordered
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get pv -ojson").and_return(pv_response).ordered

      expect(kc.check_pulse(session:, previous_pulse: down_pulse)[:reading]).to eq("up")
      expect(kc.sync_kubernetes_services_set?(cached: false)).to be true
    end

    it "keeps a single sync_kubernetes_services semaphore across pulses" do
      LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 80, dst_port: 30000)
      kc.incr_sync_kubernetes_services
      pv_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get pv -ojson").and_return(pv_response)

      expect(kc.check_pulse(session:, previous_pulse: up_pulse)[:reading]).to eq("up")
      expect(Semaphore.where(strand_id: kc.id, name: "sync_kubernetes_services").count).to eq 1
    end

    it "checks pulse on with no changes to the internal services" do
      lb_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      pv_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(lb_response).ordered
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get pv -ojson").and_return(pv_response).ordered

      expect(kc.check_pulse(session:, previous_pulse: up_pulse)[:reading]).to eq("up")
    end

    it "checks pulse and fails" do
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_raise(Sshable::SshError)
      expect(kc.check_pulse(session:, previous_pulse: down_pulse)[:reading]).to eq("down")
    end

    it "returns down and creates a page when a PV has migration retry count >= 3" do
      pv_json = JSON.generate({"items" => [
        {"metadata" => {"name" => "pv-healthy", "annotations" => {"csi.ubicloud.com/migration-retry-count" => "1"}}},
        {"metadata" => {"name" => "pv-stuck", "annotations" => {"csi.ubicloud.com/migration-retry-count" => "3"}}},
        {"metadata" => {"name" => "pv-no-annotation", "annotations" => {}}},
      ]})

      lb_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      pv_response = Net::SSH::Connection::Session::StringWithExitstatus.new(pv_json, 0)
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(lb_response).ordered
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get pv -ojson").and_return(pv_response).ordered
      expect(kc.check_pulse(session:, previous_pulse: up_pulse)[:reading]).to eq("down")

      page = Page.from_tag_parts("KubernetesClusterPVMigrationStuck", kc.id)
      expect(page.summary).to eq("#{kc.ubid} PV migration stuck")
      expect(page.details["stuck_pvs"]).to eq(["pv-stuck"])
      expect(page.resource_id).to eq(kc.id)
    end

    it "resolves the page when PVs are no longer stuck" do
      Prog::PageNexus.assemble("#{kc.ubid} PV migration stuck",
        ["KubernetesClusterPVMigrationStuck", kc.id], kc.ubid,
        resource_id: kc.id, extra_data: {stuck_pvs: ["pv-stuck"]})

      lb_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      pv_response = Net::SSH::Connection::Session::StringWithExitstatus.new(JSON.generate({"items" => []}), 0)
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(lb_response).ordered
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get pv -ojson").and_return(pv_response).ordered

      expect(kc.check_pulse(session:, previous_pulse: up_pulse)[:reading]).to eq("up")
      page = Page.from_tag_parts("KubernetesClusterPVMigrationStuck", kc.id)
      expect(page.resolve_set?(cached: false)).to be true
    end

    [IOError.new("closed stream"), Errno::ECONNRESET.new("recvfrom(2)")].each do |ex|
      it "reraises #{ex.class}" do
        expect(ssh_session).to receive(:_exec!).and_raise(ex)
        expect { kc.check_pulse(session:, previous_pulse: down_pulse) }.to raise_error(ex)
      end
    end
  end

  describe "#client" do
    it "creates a new client" do
      session = Net::SSH::Connection::Session.allocate
      expect(kc.client(session:)).to be_an_instance_of(Kubernetes::Client)
    end
  end

  describe "#firewall_rule_diff_for_lb" do
    let(:lb) {
      Prog::Vnet::LoadBalancerNexus.assemble_with_multiple_ports(
        kc.private_subnet_id, ports: [], name: kc.services_load_balancer_name,
        algorithm: "hash_based", health_check_endpoint: "/", health_check_protocol: "tcp",
      ).subject
    }

    it "reports missing keys for ports not yet in the firewall" do
      lb.add_port(443, 31234)
      extra, missing = kc.firewall_rule_diff_for_lb(lb)
      expect(extra).to be_empty
      expect(missing).to eq [["0.0.0.0/0", 443], ["::/0", 443]]
    end

    it "reports extra rules for descriptions whose port is no longer on the LB" do
      kc.internal_worker_vm_firewall.insert_firewall_rule("0.0.0.0/0", Sequel.pg_range(443..443), description: "k8s-svc-lb:443")
      extra, missing = kc.firewall_rule_diff_for_lb(lb)
      expect(missing).to be_empty
      expect(extra.map(&:description)).to eq ["k8s-svc-lb:443"]
    end

    it "ignores rules without the k8s-svc-lb prefix" do
      kc.internal_worker_vm_firewall.insert_firewall_rule("10.0.0.0/8", Sequel.pg_range(5432..5432), description: "operator-added")
      kc.internal_worker_vm_firewall.insert_firewall_rule("172.16.0.0/12", Sequel.pg_range(9999..9999))
      lb.add_port(443, 31234)
      extra, missing = kc.firewall_rule_diff_for_lb(lb)
      expect(extra).to be_empty
      expect(missing).to eq [["0.0.0.0/0", 443], ["::/0", 443]]
    end
  end

  describe "#validate" do
    it "validates cp_node_count" do
      kc.cp_node_count = 0
      expect(kc.valid?).to be false
      expect(kc.errors[:cp_node_count]).to eq(["must be a positive integer"])

      kc.cp_node_count = 2
      expect(kc.valid?).to be true
    end

    it "validates version" do
      kc.version = "v1.30"
      expect(kc.valid?).to be false
      expect(kc.errors[:version]).to eq(["must be a valid Kubernetes version"])

      kc.version = Option.selectable_kubernetes_versions.first
      expect(kc.valid?).to be true
    end

    it "adds error if cp_node_count is nil" do
      kc.cp_node_count = nil
      expect(kc.valid?).to be false
      expect(kc.errors[:cp_node_count]).to eq(["is not present", "must be a positive integer"])
    end

    it "adds error if cp_node_count is not an integer" do
      kc.cp_node_count = "three"
      expect(kc.valid?).to be false
      expect(kc.errors[:cp_node_count]).to eq(["is not a valid integer", "must be a positive integer"])
    end

    it "validates csi_config" do
      kc.csi_config = {"RESERVE_PERCENT" => "80"}
      expect(kc.valid?).to be false
      expect(kc.errors[:csi_config]).to eq(["RESERVE_PERCENT must be between 10 and 50"])

      kc.csi_config = {"RESERVE_PERCENT" => "40"}
      expect(kc.valid?).to be true
    end
  end

  describe "#rendered_csi_config" do
    it "defaults every key when nothing is set" do
      expect(kc.rendered_csi_config).to eq({"EXTERNAL_ENDPOINTS" => "ipv4.google.com:443", "DISK_LIMIT_GB" => "10", "RESERVE_PERCENT" => "20"})
    end

    it "overrides the defaults with the stored values" do
      kc.update(csi_config: {"DISK_LIMIT_GB" => "50"})
      expect(kc.rendered_csi_config).to eq({"EXTERNAL_ENDPOINTS" => "ipv4.google.com:443", "DISK_LIMIT_GB" => "50", "RESERVE_PERCENT" => "20"})
    end
  end

  describe "#update_csi_config" do
    it "stores the value as a string and asks the nexus to sync" do
      kc.set_csi_disk_limit_gb(50)

      expect(kc.csi_config).to eq({"DISK_LIMIT_GB" => "50"})
      expect(kc.sync_csi_config_set?).to be true
    end

    it "sets several keys at once and keeps the keys that were already set" do
      kc.set_csi_disk_limit_gb(50)
      kc.update_csi_config("RESERVE_PERCENT" => 30, "EXTERNAL_ENDPOINTS" => "example.com:443")

      expect(kc.csi_config).to eq({"DISK_LIMIT_GB" => "50", "RESERVE_PERCENT" => "30", "EXTERNAL_ENDPOINTS" => "example.com:443"})
    end

    it "stores the canonical form of the endpoint list" do
      kc.set_csi_external_endpoints(" example.com:0443 ,10.0.0.1:8080")

      expect(kc.csi_config).to eq({"EXTERNAL_ENDPOINTS" => "example.com:443,10.0.0.1:8080"})
    end

    it "keeps an unparsable endpoint list so validation can reject it" do
      expect { kc.set_csi_external_endpoints("example.com") }.to raise_error(Sequel::ValidationFailed, "csi_config EXTERNAL_ENDPOINTS must be a comma separated list of host:port")
    end

    it "removes the key when the value is nil so the default applies again" do
      kc.set_csi_disk_limit_gb(50)
      kc.set_csi_disk_limit_gb(nil)

      expect(kc.csi_config).to eq({})
      expect(kc.rendered_csi_config["DISK_LIMIT_GB"]).to eq "10"
    end

    it "rejects a value the CSI would not accept" do
      expect { kc.set_csi_reserve_percent(80) }.to raise_error(Sequel::ValidationFailed, "csi_config RESERVE_PERCENT must be between 10 and 50")
      expect(kc.reload.csi_config).to eq({})
    end
  end

  describe "#generate_kubeconfig" do
    let(:sshable) {
      vm = create_vm
      KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: kc.id)
      Sshable.create_with_id(vm)
      kc.cp_vms.first.sshable
    }

    it "removes client certificate and key data from users and adds an RBAC token to users" do
      admin_config = <<~YAML
        apiVersion: v1
        kind: Config
        users:
          - name: admin
            user:
              client-certificate-data: "mocked_cert_data"
              client-key-data: "mocked_key_data"
      YAML
      expect(sshable).to receive(:_cmd).with("kubectl --kubeconfig <(sudo cat /etc/kubernetes/admin.conf) -n kube-system get secret k8s-access -o jsonpath='{.data.token}' | base64 -d", log: false).and_return("mocked_rbac_token")
      expect(sshable).to receive(:_cmd).with("sudo cat /etc/kubernetes/admin.conf", log: false).and_return(admin_config)

      expect(YAML.safe_load(kc.generate_kubeconfig)).to eq({
        "apiVersion" => "v1",
        "kind" => "Config",
        "users" => [{"name" => "admin", "user" => {"token" => "mocked_rbac_token"}}],
      })
    end

    it "supports swallow_connection_exception: true to suppress connection errors" do
      expect(sshable).to receive(:_cmd).with("kubectl --kubeconfig <(sudo cat /etc/kubernetes/admin.conf) -n kube-system get secret k8s-access -o jsonpath='{.data.token}' | base64 -d", log: false).and_raise(IOError).twice
      expect { kc.generate_kubeconfig }.to raise_error(IOError)
      expect(kc.generate_kubeconfig(swallow_connection_exception: true)).to be_nil
    end
  end

  describe "#vm_diff_for_lb" do
    it "finds the extra and missing vms" do
      lb = Prog::Vnet::LoadBalancerNexus.assemble(kc.private_subnet.id, name: kc.services_load_balancer_name, src_port: 443, dst_port: 8443).subject
      extra_vm = Prog::Vm::Nexus.assemble("k y", kc.project.id, name: "extra-vm", private_subnet_id: kc.private_subnet.id).subject
      missing_vm = Prog::Vm::Nexus.assemble("k y", kc.project.id, name: "missing-vm", private_subnet_id: kc.private_subnet.id).subject
      lb.add_vm(extra_vm)
      kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: kc.id, target_node_size: "standard-2").subject
      KubernetesNode.create(vm_id: missing_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: kn.id)

      expect(kc.vm_diff_for_lb(lb)).to eq [[extra_vm], [missing_vm]]
    end
  end

  describe "#port_diff_for_lb" do
    it "finds the extra and missing ports" do
      lb = Prog::Vnet::LoadBalancerNexus.assemble(kc.private_subnet.id, name: kc.services_load_balancer_name, src_port: 80, dst_port: 8000).subject

      extra_ports, missing_ports = kc.port_diff_for_lb(lb, [[443, 8443]])
      expect(extra_ports).to eq lb.ports
      expect(missing_ports).to eq [[443, 8443]]
    end
  end

  describe "#install_rhizome" do
    it "creates a strand for each control plane node to update the contents of rhizome folder" do
      node = Prog::Kubernetes::KubernetesNodeNexus.assemble(Config.kubernetes_service_project_id, sshable_unix_user: "ubi", name: "test-node", location_id: Location::HETZNER_FSN1_ID, size: "standard-2", storage_volumes: [{encrypted: true, size_gib: 40}], boot_image: "kubernetes-#{kc.version.tr(".", "_")}", enable_ip4: true, kubernetes_cluster_id: kc.id).subject

      expect(kc.install_rhizome.map { [it.prog, it.stack.first["subject_id"]] }).to eq [["InstallRhizome", node.vm.sshable.id]]
    end
  end

  describe "#all_nodes" do
    it "returns the control plane nodes followed by the nodes of every nodepool" do
      cp_node = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id)
      np1 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np1", node_count: 1, kubernetes_cluster_id: kc.id).subject
      np2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id).subject
      np1_node = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np1.id)
      np2_node = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np2.id)

      expect(kc.all_nodes).to eq [cp_node, np1_node, np2_node]
    end
  end

  describe "#worker_vms" do
    it "returns the vms of every nodepool node" do
      KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id)
      np1 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np1", node_count: 1, kubernetes_cluster_id: kc.id).subject
      np2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id).subject
      np1_vm = create_vm
      np2_vm = create_vm
      KubernetesNode.create(vm_id: np1_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np1.id)
      KubernetesNode.create(vm_id: np2_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np2.id)

      expect(kc.worker_vms).to eq [np1_vm, np2_vm]
    end
  end

  describe "#functional_nodes" do
    it "includes control-plane nodes in active and renewing_certs states" do
      active = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, created_at: Time.now - 2)
      renewing = KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, state: "renewing_certs", created_at: Time.now - 1)
      KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, state: "draining")
      expect(kc.reload.functional_nodes.map(&:id)).to eq([active.id, renewing.id])
    end
  end

  describe "#all_functional_nodes_ready?" do
    let(:ssh_session) { Net::SSH::Connection::Session.allocate }
    let(:node) {
      Prog::Kubernetes::KubernetesNodeNexus.assemble(
        project.id,
        sshable_unix_user: "ubi",
        name: "#{kc.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
        location_id: kc.location_id,
        size: kc.target_node_size,
        storage_volumes: [{encrypted: true, size_gib: 40}],
        boot_image: "kubernetes-#{kc.version.tr(".", "_")}",
        enable_ip4: true,
        kubernetes_cluster_id: kc.id,
      ).subject
    }

    before do
      node
      kc.reload
      expect(kc.sshable).to receive(:connect).and_return(ssh_session)
    end

    it "returns true when every functional node has Ready=True" do
      body = JSON.generate("items" => [{"metadata" => {"name" => node.name}, "status" => {"conditions" => [{"type" => "Ready", "status" => "True"}]}}])
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get nodes -ojson").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(body, 0))
      expect(kc.all_functional_nodes_ready?).to be true
    end

    it "returns false when a functional node reports Ready=False" do
      body = JSON.generate("items" => [{"metadata" => {"name" => node.name}, "status" => {"conditions" => [{"type" => "Ready", "status" => "False"}]}}])
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get nodes -ojson").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(body, 0))
      expect(kc.all_functional_nodes_ready?).to be false
    end

    it "returns false when a functional node is missing from the API response" do
      body = JSON.generate("items" => [])
      expect(ssh_session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get nodes -ojson").and_return(Net::SSH::Connection::Session::StringWithExitstatus.new(body, 0))
      expect(kc.all_functional_nodes_ready?).to be false
    end
  end
end
