# frozen_string_literal: true

RSpec.describe Kubernetes::Client do
  let(:project) { Project.create(name: "test") }
  let(:kubernetes_cluster) {
    Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "test",
      version: Option.selectable_kubernetes_versions.first,
      cp_node_count: 3,
      location_id: Location::HETZNER_FSN1_ID,
      project_id: project.id,
      target_node_size: "standard-2",
    ).subject
  }
  let(:private_subnet) { kubernetes_cluster.private_subnet }
  let(:session) { Net::SSH::Connection::Session.allocate }
  let(:kubernetes_client) { described_class.new(kubernetes_cluster, session) }

  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "UbicloudKubernetesService").id)
  end

  describe "service_deleted?" do
    it "detects deleted service" do
      svc = {
        "metadata" => {
          "deletionTimestamp" => "asdf",
        },
      }
      expect(kubernetes_client.service_deleted?(svc)).to be(true)
    end

    it "detects not deleted service" do
      svc = {
        "metadata" => {},
      }
      expect(kubernetes_client.service_deleted?(svc)).to be(false)
    end
  end

  describe "lb_desired_ports" do
    it "returns desired ports sorted by creationTimestamp" do
      svc_list = [
        {
          "metadata" => {"name" => "svc-b", "namespace" => "default", "creationTimestamp" => "2024-01-03T00:00:00Z"},
          "spec" => {"ports" => [{"port" => 80, "nodePort" => 31942}, {"port" => 443, "nodePort" => 33212}]},
        },
        {
          "metadata" => {"name" => "svc-a", "namespace" => "default", "creationTimestamp" => "2024-01-01T00:00:00Z"},
          "spec" => {"ports" => [{"port" => 800, "nodePort" => 32942}]},
        },
      ]
      expect(kubernetes_client.lb_desired_ports(svc_list)).to eq([[800, 32942], [80, 31942], [443, 33212]])
    end

    it "keeps first occurrence of duplicate ports based on creationTimestamp" do
      svc_list = [
        {
          "metadata" => {"name" => "svc-newer", "namespace" => "default", "creationTimestamp" => "2024-01-02T00:00:00Z"},
          "spec" => {"ports" => [{"port" => 443, "nodePort" => 30123}]},
        },
        {
          "metadata" => {"name" => "svc-older", "namespace" => "default", "creationTimestamp" => "2024-01-01T00:00:00Z"},
          "spec" => {"ports" => [{"port" => 443, "nodePort" => 32003}]},
        },
      ]
      expect(kubernetes_client.lb_desired_ports(svc_list)).to eq([[443, 32003]])
    end

    it "returns empty list if no services have ports" do
      svc_list = [
        {"metadata" => {"name" => "svc0", "namespace" => "ns", "creationTimestamp" => "2024-01-01T00:00:00Z"}, "spec" => {}},
        {"metadata" => {"name" => "svc1", "namespace" => "ns", "creationTimestamp" => "2024-01-02T00:00:00Z"}, "spec" => {"ports" => nil}},
      ]
      expect(kubernetes_client.lb_desired_ports(svc_list)).to eq([])
    end

    it "ignores duplicate ports within the same service" do
      svc_list = [
        {
          "metadata" => {"name" => "svc0", "namespace" => "ns", "creationTimestamp" => "2024-01-01T00:00:00Z"},
          "spec" => {
            "ports" => [
              {"port" => 1234, "nodePort" => 30001},
              {"port" => 1234, "nodePort" => 30002},
            ],
          },
        },
      ]
      expect(kubernetes_client.lb_desired_ports(svc_list)).to eq([[1234, 30001]])
    end
  end

  describe "load_balancer_hostname_missing?" do
    it "returns false when hostname is present" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [
              {"hostname" => "asdf.com"},
            ],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(false)
    end

    it "returns true when ingress is an empty hash" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => {},
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when ingress is nil" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => nil,
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when ingress is an empty array" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when hostname key is missing" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [{}],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when hostname is nil" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [{"hostname" => nil}],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when hostname is empty string" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [{"hostname" => ""}],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns false when hostname is present in the first ingress even if others are missing" do
      svc = {
        "status" => {
          "loadBalancer" => {
            "ingress" => [
              {"hostname" => "example.com"},
              {"hostname" => nil},
            ],
          },
        },
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(false)
    end

    it "returns true when loadBalancer key is missing" do
      svc = {
        "status" => {},
      }
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end

    it "returns true when status key is missing" do
      svc = {}
      expect(kubernetes_client.load_balancer_hostname_missing?(svc)).to be(true)
    end
  end

  describe "kubectl" do
    it "runs kubectl command in the right format" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get nodes").and_return(response)
      expect { kubernetes_client.kubectl("get nodes") }.not_to raise_error
    end

    it "raises an error if passed a non-frozen string" do
      expect { kubernetes_client.kubectl("get nodes".dup) }.to raise_error(NetSsh::PotentialInsecurity)
    end

    it "raises an error" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("error happened", 1)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get nodes").and_return(response)
      expect { kubernetes_client.kubectl("get nodes") }.to raise_error(RuntimeError, "error happened")
    end
  end

  describe "version" do
    it "runs a version command on kubectl" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("Client Version: v1.33.0\nKustomize Version: v5.6.0", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s version --client").and_return(response)
      expect(kubernetes_client.version).to eq("v1.33")
    end
  end

  describe "delete_node" do
    it "deletes a node" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("node deleted", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s delete node asdf --ignore-not-found").and_return(response)
      kubernetes_client.delete_node("asdf")
    end
  end

  describe "retain_pv" do
    it "patches the PV reclaim policy to Retain" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("persistentvolume/my-pv patched", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s patch pv my-pv --type=merge -p \\{\\\"spec\\\":\\{\\\"persistentVolumeReclaimPolicy\\\":\\\"Retain\\\"\\}\\}").and_return(response)
      kubernetes_client.retain_pv("my-pv")
    end
  end

  describe "get_csr" do
    it "returns the pending csr name for the node" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("csr-abc123\n", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Pending/' && /kubelet-serving/ && /'my-node'/ {print $1}' | tail -1").and_return(response)
      expect(kubernetes_client.get_csr("my-node", csr_status: "Pending")).to eq("csr-abc123")
    end

    it "returns the approved csr name for the node" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("csr-xyz789\n", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get csr --sort-by=.metadata.creationTimestamp | awk /Approved/' && /kubelet-serving/ && /'my-node'/ {print $1}' | tail -1").and_return(response)
      expect(kubernetes_client.get_csr("my-node", csr_status: "Approved")).to eq("csr-xyz789")
    end
  end

  describe "approve_csr" do
    it "approves the given csr" do
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("approved", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s certificate approve csr-abc123").and_return(response)
      kubernetes_client.approve_csr("csr-abc123")
    end
  end

  describe "set_load_balancer_hostname" do
    it "calls kubectl function with right inputs" do
      svc = {
        "metadata" => {
          "namespace" => "default",
          "name" => "test-svc",
        },
      }
      response = Net::SSH::Connection::Session::StringWithExitstatus.new("node deleted", 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s -n default patch service test-svc --type=merge -p \\{\\\"status\\\":\\{\\\"loadBalancer\\\":\\{\\\"ingress\\\":\\[\\{\\\"hostname\\\":\\\"asdf.com\\\"\\}\\]\\}\\}\\} --subresource=status").and_return(response)
      kubernetes_client.set_load_balancer_hostname(svc, "asdf.com")
    end
  end

  describe "any_lb_services_modified?" do
    before do
      lb = Prog::Vnet::LoadBalancerNexus.assemble(private_subnet.id, name: kubernetes_cluster.services_load_balancer_name, src_port: 80, dst_port: 8000).subject
      kubernetes_cluster.update(services_lb: lb)
      @response = {
        "items" => ["metadata" => {"name" => "svc", "namespace" => "default", "creationTimestamp" => "2024-01-03T00:00:00Z"}],
      }.to_json
      response = Net::SSH::Connection::Session::StringWithExitstatus.new(@response, 0)
      allow(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
      expect(kubernetes_client.instance_variable_get(:@kubernetes_cluster)).to receive(:reload).at_least(:once)
      expect(kubernetes_client.instance_variable_get(:@load_balancer)).to receive(:reload).at_least(:once)
    end

    it "returns true early since there are no LoadBalancer services but there is a port" do
      response = {
        "items" => [],
      }.to_json
      response = Net::SSH::Connection::Session::StringWithExitstatus.new(response, 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
      expect(kubernetes_client.any_lb_services_modified?).to be(true)
    end

    it "determines lb_service is modified because vm_diff is not empty" do
      expect(kubernetes_cluster).to receive(:vm_diff_for_lb).and_return([[instance_double(Vm)], []])
      expect(kubernetes_client.any_lb_services_modified?).to be(true)

      expect(kubernetes_cluster).to receive(:vm_diff_for_lb).and_return([[], [instance_double(Vm)]])
      expect(kubernetes_client.any_lb_services_modified?).to be(true)
    end

    it "determines lb_service is modified because port_diff is not empty" do
      allow(kubernetes_cluster).to receive(:vm_diff_for_lb).and_return([[], []])

      expect(kubernetes_cluster).to receive(:port_diff_for_lb).and_return([[], [instance_double(LoadBalancerPort)]])
      expect(kubernetes_client.any_lb_services_modified?).to be(true)

      expect(kubernetes_cluster).to receive(:port_diff_for_lb).and_return([[instance_double(LoadBalancerPort)], []])
      expect(kubernetes_client.any_lb_services_modified?).to be(true)
    end

    it "determintes the modification because hostname is not set" do
      response = {"items" => [{
        "metadata" => {"name" => "svc", "namespace" => "default", "creationTimestamp" => "2024-01-03T00:00:00Z"},
        "spec" => {"ports" => [{"port" => 80, "nodePort" => 8000}]},
        "status" => {"loadBalancer" => {"ingress" => [{}]}},
      }]}.to_json
      response = Net::SSH::Connection::Session::StringWithExitstatus.new(response, 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
      expect(kubernetes_client.any_lb_services_modified?).to be(true)
    end
  end

  describe "sync_kubernetes_services" do
    before do
      lb = Prog::Vnet::LoadBalancerNexus.assemble(private_subnet.id, name: kubernetes_cluster.services_load_balancer_name, src_port: 80, dst_port: 8000).subject
      kubernetes_cluster.update(services_lb: lb)
      @response = {
        "items" => [
          "metadata" => {"name" => "svc", "namespace" => "default", "creationTimestamp" => "2024-01-03T00:00:00Z"},
        ],
      }.to_json
      response = Net::SSH::Connection::Session::StringWithExitstatus.new(@response, 0)
      allow(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
    end

    it "reconciles with pre existing lb with not ready loadbalancer" do
      kubernetes_cluster.services_lb.strand.update(label: "not waiting")
      missing_port = [80, 8000]
      missing_vm = create_vm
      extra_vm = create_vm
      allow(kubernetes_client).to receive(:lb_desired_ports).and_return([[30122, 80]])
      allow(kubernetes_cluster).to receive_messages(
        vm_diff_for_lb: [[extra_vm], [missing_vm]],
        port_diff_for_lb: [[kubernetes_cluster.services_lb.ports.first], [missing_port]],
      )
      expect(kubernetes_client).not_to receive(:set_load_balancer_hostname)
      kubernetes_client.sync_kubernetes_services
    end

    it "reconciles with pre existing lb with ready loadbalancer" do
      missing_port = [80, 8000]
      missing_vm = create_vm
      extra_vm = create_vm
      allow(kubernetes_client).to receive(:lb_desired_ports).and_return([[30122, 80]])
      allow(kubernetes_cluster).to receive_messages(
        vm_diff_for_lb: [[extra_vm], [missing_vm]],
        port_diff_for_lb: [[kubernetes_cluster.services_lb.ports.first], [missing_port]],
      )
      expect(kubernetes_client).to receive(:set_load_balancer_hostname)
      kubernetes_client.sync_kubernetes_services
    end

    it "raises error with non existing lb" do
      session = Net::SSH::Connection::Session.allocate
      kubernetes_client = described_class.new(instance_double(KubernetesCluster, services_lb: nil), session)
      response = Net::SSH::Connection::Session::StringWithExitstatus.new({"items" => [{}]}.to_json, 0)
      expect(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
      expect { kubernetes_client.sync_kubernetes_services }.to raise_error("services load balancer does not exist.")
    end
  end

  describe "sync_lb_firewall_rules" do
    let(:firewall) { kubernetes_cluster.internal_worker_vm_firewall }

    before do
      lb = Prog::Vnet::LoadBalancerNexus.assemble_with_multiple_ports(
        private_subnet.id, ports: [], name: kubernetes_cluster.services_load_balancer_name,
        algorithm: "hash_based", health_check_endpoint: "/", health_check_protocol: "tcp",
      ).subject
      kubernetes_cluster.update(services_lb: lb)
    end

    def lb_rule_keys
      firewall.firewall_rules_dataset
        .where(Sequel[:description].like("k8s-svc-lb:%"))
        .select_map([Sequel[:cidr].cast(String).as(:cidr), Sequel.function(:lower, :port_range).as(:port), :description])
        .sort
    end

    it "adds rules for new LB ports" do
      kubernetes_cluster.services_lb.add_port(443, 31234)
      kubernetes_cluster.services_lb.add_port(80, 31235)
      kubernetes_client.sync_lb_firewall_rules
      expect(lb_rule_keys).to eq [
        ["0.0.0.0/0", 80, "k8s-svc-lb:80"],
        ["0.0.0.0/0", 443, "k8s-svc-lb:443"],
        ["::/0", 80, "k8s-svc-lb:80"],
        ["::/0", 443, "k8s-svc-lb:443"],
      ]
    end

    it "removes rules whose LB port is gone" do
      kubernetes_cluster.services_lb.add_port(443, 31234)
      kubernetes_client.sync_lb_firewall_rules
      kubernetes_cluster.services_lb.remove_port(kubernetes_cluster.services_lb.ports.first)
      kubernetes_client.sync_lb_firewall_rules
      expect(lb_rule_keys).to be_empty
    end

    it "increments update_firewall_rules on attached VMs when rules change" do
      kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "test-np", node_count: 1, kubernetes_cluster_id: kubernetes_cluster.id, target_node_size: "standard-2").subject
      vm = Prog::Kubernetes::KubernetesNodeNexus.assemble(Config.kubernetes_service_project_id, sshable_unix_user: "ubi", name: "worker-vm", location_id: Location::HETZNER_FSN1_ID, size: "standard-2", storage_volumes: [{encrypted: true, size_gib: 40}], boot_image: "kubernetes-#{kubernetes_cluster.version.tr(".", "_")}", enable_ip4: true, kubernetes_cluster_id: kubernetes_cluster.id, kubernetes_nodepool_id: kn.id).subject.vm
      vm.semaphores_dataset.destroy
      kubernetes_cluster.services_lb.add_port(443, 31234)
      kubernetes_client.sync_lb_firewall_rules
      expect(vm.semaphores_dataset.select_map(:name)).to eq ["update_firewall_rules"]
    end

    it "is idempotent when rules already match the LB ports" do
      kubernetes_cluster.services_lb.add_port(443, 31234)
      kubernetes_client.sync_lb_firewall_rules
      rule_ids_before = firewall.firewall_rules.select { it.description&.start_with?("k8s-svc-lb:") }.map(&:id).sort
      kubernetes_client.sync_lb_firewall_rules
      firewall.reload
      rule_ids_after = firewall.firewall_rules.select { it.description&.start_with?("k8s-svc-lb:") }.map(&:id).sort
      expect(rule_ids_after).to eq rule_ids_before
    end
  end

  describe "on a BYOH location" do
    let(:byoh_cluster) {
      location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
        byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
      load_k8s_rates("byoh-1")
      pin_k8s_versions(Option.selectable_kubernetes_versions.first)
      cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh", version: Option.selectable_kubernetes_versions.first, cp_node_count: 1, location_id: location.id, project_id: project.id).subject
      lb = Prog::Vnet::LoadBalancerNexus.assemble(cluster.private_subnet_id, name: cluster.services_load_balancer_name, src_port: 80, dst_port: 8000).subject
      cluster.update(services_lb: lb)
      nodepool = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 2, kubernetes_cluster_id: cluster.id).subject
      {"10.98.1.20" => "203.0.113.20", "10.98.1.30" => "203.0.113.30"}.each do |ip, external_ip|
        vm = create_vm(project_id: project.id, location_id: location.id, name: "w-#{ip.tr(".", "-")}")
        KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: cluster.id, kubernetes_nodepool_id: nodepool.id)
        AssignedVmAddress.create(dst_vm_id: vm.id, ip:, external_ip:)
      end
      cluster
    }
    let(:byoh_client) { described_class.new(byoh_cluster, session) }
    let(:desired) { [{"ip" => "203.0.113.20"}, {"ip" => "203.0.113.30"}] }

    def service(name, ingress)
      svc = {"metadata" => {"name" => name, "namespace" => "default", "creationTimestamp" => "2024-01-03T00:00:00Z"}, "spec" => {"ports" => [{"port" => 80, "nodePort" => 8000}]}}
      svc["status"] = {"loadBalancer" => {"ingress" => ingress}} if ingress
      svc
    end

    def list_services(*svcs)
      response = Net::SSH::Connection::Session::StringWithExitstatus.new({"items" => svcs}.to_json, 0)
      allow(session).to receive(:_exec!).with("sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf --request-timeout=30s get service --all-namespaces --field-selector spec.type=LoadBalancer -ojson").and_return(response)
    end

    it "wants the worker addresses, or the suffix name, as the ingress" do
      expect(byoh_client.byoh_desired_ingress).to eq desired
      byoh_cluster.services_lb.update(custom_hostname: "byoh-services-abcde.k8s.example.com")
      expect(byoh_client.byoh_desired_ingress).to eq [{"hostname" => "byoh-services-abcde.k8s.example.com"}]
    end

    it "compares the ingress as a set of addresses and names" do
      # The apiserver adds ipMode and keeps its own order: no re-sync loop.
      expect(byoh_client.load_balancer_ingress_outdated?(service("a", [{"ip" => "203.0.113.30", "ipMode" => "VIP"}, {"ip" => "203.0.113.20", "ipMode" => "VIP"}]), desired)).to be false
      expect(byoh_client.load_balancer_ingress_outdated?(service("a", [{"ip" => "203.0.113.20"}, {"ip" => "203.0.113.99"}]), desired)).to be true
      expect(byoh_client.load_balancer_ingress_outdated?(service("a", [{"hostname" => "x.example.com"}]), desired)).to be true
      expect(byoh_client.load_balancer_ingress_outdated?(service("a", nil), desired)).to be true
      expect(byoh_client.load_balancer_ingress_outdated?(service("a", nil), [])).to be false
    end

    it "patches the ingress list of a service" do
      expect(byoh_client).to receive(:kubectl).with("-n :namespace patch service :service --type=merge -p :patch_data --subresource=status",
        namespace: "default", service: "a", patch_data: '{"status":{"loadBalancer":{"ingress":[{"ip":"203.0.113.20"},{"ip":"203.0.113.30"}]}}}')
      byoh_client.set_load_balancer_ingress(service("a", nil), desired)
    end

    describe "any_lb_services_modified?" do
      before do
        allow(byoh_cluster).to receive_messages(vm_diff_for_lb: [[], []], port_diff_for_lb: [[], []])
      end

      it "is false while every service has the wanted ingress" do
        list_services(service("a", [{"ip" => "203.0.113.30", "ipMode" => "VIP"}, {"ip" => "203.0.113.20", "ipMode" => "VIP"}]))
        expect(byoh_client.any_lb_services_modified?).to be false
      end

      it "is true when a worker address changed" do
        list_services(service("a", desired), service("b", [{"ip" => "203.0.113.20"}, {"ip" => "203.0.113.99"}]))
        expect(byoh_client.any_lb_services_modified?).to be true
      end

      it "does not ask for Ubicloud's load balancer hostname" do
        list_services(service("a", desired))
        expect(byoh_client).not_to receive(:load_balancer_hostname_missing?)
        expect(byoh_client.any_lb_services_modified?).to be false
      end
    end

    describe "sync_kubernetes_services" do
      before do
        allow(byoh_cluster).to receive_messages(vm_diff_for_lb: [[], []], port_diff_for_lb: [[], []])
        allow(byoh_client).to receive(:sync_lb_firewall_rules)
      end

      it "patches only the services whose ingress is outdated" do
        list_services(service("current", desired.reverse), service("stale", [{"ip" => "203.0.113.99"}]), service("new", nil))
        byoh_cluster.services_lb.strand.update(label: "wait")
        patched = []
        expect(byoh_client).to receive(:set_load_balancer_ingress).with(anything, desired).twice { |svc, _| patched << svc.dig("metadata", "name") }
        expect(byoh_client).not_to receive(:set_load_balancer_hostname)
        byoh_client.sync_kubernetes_services
        expect(patched).to eq %w[stale new]
      end

      it "waits for the load balancer before writing the ingress" do
        list_services(service("new", nil))
        byoh_cluster.services_lb.strand.update(label: "update_vm_load_balancers")
        expect(byoh_client).not_to receive(:set_load_balancer_ingress)
        byoh_client.sync_kubernetes_services
      end
    end
  end
end
