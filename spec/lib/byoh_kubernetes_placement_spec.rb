# frozen_string_literal: true

RSpec.describe ByohKubernetesPlacement do
  let(:project) { Project.create(name: "k8s-placement") }
  let(:location) { create_byoh_location(underlay_cidrs: ["10.98.0.0/16"], overlay_ipv4_cidrs: ["172.20.0.0/14"]) }
  let(:standard2) { Validation.validate_vm_size("standard-2", "x64") }
  let(:standard4) { Validation.validate_vm_size("standard-4", "x64") }

  let(:host_numbers) { (1..).each }

  def ula_host(**)
    create_byoh_vm_host(location, net6: "fd00:1:2:#{host_numbers.next}::/64", total_cpus: 16, total_cores: 8, used_cores: 0, total_hugepages_1g: 50, used_hugepages_1g: 0, **)
  end

  describe ".single_host?" do
    it "is true on a BYOH location with a ULA host and no operator underlay" do
      expect(described_class.single_host?(location)).to be false
      create_byoh_vm_host(location, net6: "2001:db8:1::/64")
      expect(described_class.single_host?(location)).to be false
      ula_host
      expect(described_class.single_host?(location)).to be true
      location.update(byoh_network: Sequel.pg_jsonb(location.byoh_network.to_h.merge("ula_underlay" => "mesh")))
      expect(described_class.single_host?(location)).to be true
      location.update(byoh_network: Sequel.pg_jsonb(location.byoh_network.to_h.merge("ula_underlay" => "operator")))
      expect(described_class.single_host?(location)).to be false
    end

    it "is false on upstream locations" do
      create_vm_host(net6: "fd00:9::/64")
      expect(described_class.single_host?(Location[Location::HETZNER_FSN1_ID])).to be false
    end
  end

  describe ".host_id" do
    it "is the host of the first placed control-plane node" do
      kc = KubernetesCluster.create(name: "kc", version: "v1.37", cp_node_count: 1, location_id: location.id, project_id: project.id, target_node_size: "standard-2",
        private_subnet_id: PrivateSubnet.create(name: "ps", location_id: location.id, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "172.20.0.0/16", state: "waiting", project_id: project.id).id)
      expect(described_class.host_id(kc)).to be_nil
      unplaced = create_vm(name: "cp0", created_at: Time.now - 20)
      KubernetesNode.create(vm_id: unplaced.id, kubernetes_cluster_id: kc.id)
      expect(described_class.host_id(kc)).to be_nil
      host1, host2 = ula_host, ula_host
      KubernetesNode.create(vm_id: create_vm(name: "cp2", vm_host_id: host2.id, created_at: Time.now).id, kubernetes_cluster_id: kc.id)
      KubernetesNode.create(vm_id: create_vm(name: "cp1", vm_host_id: host1.id, created_at: Time.now - 10).id, kubernetes_cluster_id: kc.id)
      expect(described_class.host_id(kc)).to eq host1.id
    end
  end

  describe ".validate_cp_node_count" do
    it "refuses more than one control-plane node on a single-host location" do
      expect(described_class.validate_cp_node_count(location, 3)).to be_nil
      ula_host
      expect(described_class.validate_cp_node_count(location, 1)).to be_nil
      expect { described_class.validate_cp_node_count(location, 3) }
        .to raise_error(Validation::ValidationFailed) { expect(it.details[:cp_nodes]).to eq "This location keeps every node of a cluster on one host, so 3 control-plane nodes give no high availability; use 1" }
    end
  end

  describe ".headroom_error" do
    it "is nil off single-host locations and for no nodes" do
      expect(described_class.headroom_error(location, [standard2])).to be_nil
      ula_host
      expect(described_class.headroom_error(location, [])).to be_nil
    end

    it "asks for room for the nodes plus one of the largest for upgrades on some accepting KVM host" do
      host = ula_host
      # standard-2: 1 core, 8 GiB; standard-4: 2 cores, 16 GiB; 8 cores and 50 GiB free.
      expect(described_class.headroom_error(location, [standard2, standard4])).to be_nil
      expect(described_class.headroom_error(location, [standard2] * 3 + [standard4])).to eq "This location keeps every node of a cluster on one host, and any host of this location lacks room for 4 nodes plus one for upgrades: they need 7 cores and 56 GiB, it has 8 cores and 50 GiB free"
      host.update(used_cores: 7)
      expect(described_class.headroom_error(location, [standard2])).to eq "This location keeps every node of a cluster on one host, and any host of this location lacks room for 1 node plus one for upgrades: they need 2 cores and 16 GiB, it has 1 cores and 50 GiB free"
      ula_host(allocation_state: "draining")
      ula_host(total_cpus: nil)
      expect(described_class.headroom_error(location, [standard2])).to include("it has 1 cores")
      roomy = ula_host
      expect(described_class.headroom_error(location, [standard2])).to be_nil
      expect(described_class.headroom_error(location, [standard2], host_id: host.id)).to start_with "This location keeps every node of a cluster on one host, and the cluster's host lacks room"
      expect(described_class.headroom_error(location, [standard2], host_id: roomy.id)).to be_nil
    end

    it "says so when no host accepts VMs" do
      host = ula_host(allocation_state: "draining")
      expect(described_class.headroom_error(location, [standard2], host_id: host.id)).to eq "This location keeps every node of a cluster on one host, and the cluster's host accepts no new VMs"
    end
  end

  describe ".cluster_subnet4" do
    let(:service) { NetAddr::IPv4Net.parse("172.30.0.0/16") }

    it "draws a /16 from the overlay that no site network, project subnet or the service network overlaps" do
      location.update(byoh_network: Sequel.pg_jsonb(location.byoh_network.to_h.merge("overlay_ipv4_cidrs" => ["172.20.0.0/14"], "cp_source_cidrs" => ["172.21.0.10/32"])))
      PrivateSubnet.create(name: "taken", location_id: location.id, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "172.22.4.0/26", state: "waiting", project_id: project.id)
      Address.create(cidr: "172.23.1.0/30", routed_to_host_id: ula_host.id)
      expect { described_class.cluster_subnet4(location, project, NetAddr::IPv4Net.parse("172.20.0.0/16")) }
        .to raise_error(Validation::ValidationFailed) { expect(it.details[:location]).to eq "No free /16 is left in 172.20.0.0/14 for the cluster's private subnet" }

      expect(described_class.cluster_subnet4(location, Project.create(name: "other"), NetAddr::IPv4Net.parse("172.20.0.0/16")).to_s).to eq "172.22.0.0/16"
    end

    it "keeps clear of the service network, the underlay and upstream's banned ranges without an overlay" do
      location.update(byoh_network: Sequel.pg_jsonb({"underlay_cidrs" => ["10.0.0.0/9"], "overlay_ipv4_cidrs" => []}))
      picks = Array.new(40) { described_class.cluster_subnet4(location, project, NetAddr::IPv4Net.parse("10.128.0.0/9")) }
      expect(picks).to all(satisfy { |net| ["172.16.0.0/12", "192.168.0.0/16"].any? { NetAddr::IPv4Net.parse(it).rel(net) } })
      expect(picks.map(&:to_s)).not_to include("172.16.0.0/16", "172.17.0.0/16", "172.18.0.0/16")
    end

    it "takes nothing from an overlay smaller than a /16" do
      location.update(byoh_network: Sequel.pg_jsonb({"overlay_ipv4_cidrs" => ["172.20.0.0/20"]}))
      expect { described_class.cluster_subnet4(location, project, service) }.to raise_error(Validation::ValidationFailed)
    end
  end
end
