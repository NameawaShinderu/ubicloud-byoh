# frozen_string_literal: true

require "tmpdir"

RSpec.describe ByohPreflightWarnings do
  def byoh_location(name, profile = {})
    Location.create(name:, display_name: name, ui_name: name, visible: false, provider: HostProvider::GENERIC_PROVIDER_NAME, byoh_network: profile)
  end

  def rate(location, type, family, active_from: Time.utc(2020, 1, 1), byoc: false)
    {"resource_type" => type, "resource_family" => family, "location" => location, "active_from" => active_from, "byoc" => byoc}
  end

  let(:full_rates) { described_class::MINIMUM_RATES.map { |type, family| rate("byoh-1", type, family) } }

  describe ".missing_rates" do
    it "lists the minimum rates the location lacks" do
      expect(described_class.missing_rates("byoh-1", [])).to eq described_class::MINIMUM_RATES
      expect(described_class.missing_rates("byoh-1", full_rates)).to eq []
    end

    it "ignores rates of other locations, byoc rates and rates that are not active yet" do
      rates = [
        rate("byoh-2", "VmVCpu", "standard"),
        rate("byoh-1", "VmVCpu", "burstable", byoc: true),
        rate("byoh-1", "VmStorage", "standard", active_from: Time.now + 3600),
        rate("byoh-1", "VmStorage", "burstable"),
        rate("byoh-1", "IPAddress", "IPv4"),
        rate("byoh-1", "MachineImageStorage", "standard"),
      ]
      expect(described_class.missing_rates("byoh-1", rates)).to eq [%w[VmVCpu standard], %w[VmVCpu burstable], %w[VmStorage standard]]
    end

    it "reads the rate files by default" do
      expect(described_class.missing_rates("hetzner-fsn1")).to eq []
    end
  end

  describe ".warnings" do
    before do
      # Load the memoised rates before any example points the overlay
      # directory at its temporary files.
      BillingRate.rates
      allow(Config).to receive_messages(base_url: "https://cloud.example.com", control_plane_outbound_cidrs: ["198.51.100.7/32"])
    end

    it "is empty for a configured control plane without BYOH locations" do
      expect(described_class.warnings).to eq []
    end

    it "warns about a local BASE_URL" do
      ["http://localhost:9292", "http://127.0.0.1:3000", "http://[::1]:3000", "not a url", "relative/path"].each do |url|
        allow(Config).to receive(:base_url).and_return(url)
        expect(described_class.warnings).to eq ["BASE_URL is #{url}; set it to the URL customers use to reach this control plane"]
      end
    end

    it "warns about open CONTROL_PLANE_OUTBOUND_CIDRS" do
      allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["0.0.0.0/0", "::/0"])
      expect(described_class.warnings).to eq ["CONTROL_PLANE_OUTBOUND_CIDRS includes 0.0.0.0/0, ::/0, so Postgres and Kubernetes firewalls allow SSH from anywhere; set it to the control plane's source addresses"]
    end

    it "checks BYOH locations: the overlay directory, cp_source_cidrs and billing rates" do
      byoh_location("byoh-1", {"cp_source_cidrs" => ["198.51.100.7/32", "10.98.1.10/32"]})
      byoh_location("byoh-2")
      allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["198.51.100.0/24", "bad"])
      expect(described_class.warnings).to eq [
        "BILLING_RATES_EXTRA_DIR is unset, so web, respirate and monitor do not load the billing rates of BYOH locations",
        "location byoh-1: cp_source_cidrs 10.98.1.10/32 is not in CONTROL_PLANE_OUTBOUND_CIDRS",
        "location byoh-1: no billing rate for VmVCpu/standard, VmVCpu/burstable, VmStorage/standard, VmStorage/burstable, IPAddress/IPv4, MachineImageStorage/standard",
        "location byoh-2: no billing rate for VmVCpu/standard, VmVCpu/burstable, VmStorage/standard, VmStorage/burstable, IPAddress/IPv4, MachineImageStorage/standard",
      ]
    end

    it "is quiet for a BYOH location with an overlay directory and complete rates" do
      byoh_location("byoh-1", {"cp_source_cidrs" => ["198.51.100.7/32"]})
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "byoh-1.yml"), full_rates.to_yaml)
        allow(Config).to receive(:billing_rates_extra_dir).and_return(dir)
        expect(described_class.warnings).to eq []
      end
    end

    describe "for a location that offers Kubernetes" do
      let(:k8s_rates) { described_class::KUBERNETES_RATES.map { |type, family| rate("byoh-1", type, family) } }

      let(:location) { byoh_location("byoh-1", {"cp_source_cidrs" => ["198.51.100.7/32"]}) }

      before do
        location.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        allow(ByohK8sPins).to receive(:warnings).and_return([])
      end

      def add_pool(cidr, exposure)
        host = create_vm_host(location_id: location.id)
        Address.create(cidr:, routed_to_host_id: host.id, exposure:).populate_ipv4_addresses
      end

      def warnings_with(rates)
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "byoh-1.yml"), rates.to_yaml)
          allow(Config).to receive(:billing_rates_extra_dir).and_return(dir)
          described_class.warnings
        end
      end

      it "warns about the service project, the rates and the pinned versions" do
        allow(Config).to receive(:kubernetes_service_project_id).and_return(nil)
        pin_k8s_versions
        expect(warnings_with(full_rates)).to eq [
          "location byoh-1 offers Kubernetes, but KUBERNETES_SERVICE_PROJECT_ID is unset",
          "location byoh-1 offers Kubernetes, but has no billing rate for KubernetesControlPlaneVCpu/standard, KubernetesControlPlaneVCpu/burstable, KubernetesWorkerVCpu/standard, KubernetesWorkerVCpu/burstable, KubernetesWorkerStorage/standard",
          "location byoh-1 offers Kubernetes, but no host there has an unreserved public or nat IPv4 pool address, which every cluster node needs",
          "location byoh-1 offers Kubernetes, but no version in #{Option.selectable_kubernetes_versions.join(", ")} has pinned node packages (lib/byoh_k8s_pins.rb), so no cluster can be created there yet",
        ]
        allow(Config).to receive(:kubernetes_service_project_id).and_return("8dc4ea56-cf1f-4d8b-8b70-37b7d3a6e5d0")
        expect(warnings_with(full_rates).first).to eq "location byoh-1 offers Kubernetes, but KUBERNETES_SERVICE_PROJECT_ID names no project"
      end

      it "warns about pools and site networks that came after the opt-in" do
        allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "k8s-service").id)
        allow(ByohK8sPins).to receive(:pinned_versions).and_return([Option.selectable_kubernetes_versions.first])
        add_pool("10.98.2.0/30", "internal")
        location.update(byoh_network: Sequel.pg_jsonb(location.byoh_network.to_h.merge("underlay_cidrs" => ["10.98.0.0/16"])))
        expect(warnings_with(full_rates + k8s_rates)).to eq [
          "location byoh-1 offers Kubernetes, but no host there has an unreserved public or nat IPv4 pool address, which every cluster node needs",
          "location byoh-1 offers Kubernetes, but its service network 10.96.0.0/12 overlaps underlay_cidrs 10.98.0.0/16",
          "location byoh-1 offers Kubernetes, but its service network 10.96.0.0/12 overlaps an IPv4 pool 10.98.2.0/30",
        ]
      end

      it "warns about site networks that overlap the service networks existing clusters recorded" do
        allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "k8s-service").id)
        allow(ByohK8sPins).to receive(:pinned_versions).and_return([Option.selectable_kubernetes_versions.first])
        add_pool("192.168.2.0/30", "nat")
        project = Project.create(name: "kc-owner")
        location.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true, "service_cidr4" => "172.31.0.0/16"}),
          byoh_network: Sequel.pg_jsonb(location.byoh_network.to_h.merge("underlay_cidrs" => ["10.96.0.0/24", "172.31.0.0/24"])))
        ["10.96.0.0/16", "172.31.0.0/16"].each_with_index do |cidr, i|
          subnet = PrivateSubnet.create(name: "kc#{i}", location_id: location.id, net6: "fd10:9b0b:6b4b:8fb#{i}::/64", net4: "10.250.#{i}.0/24", state: "waiting", project_id: project.id)
          KubernetesCluster.dataset.insert(id: KubernetesCluster.generate_uuid, name: "kc#{i}", version: Option.selectable_kubernetes_versions.first, cp_node_count: 1,
            location_id: location.id, project_id: project.id, private_subnet_id: subnet.id, target_node_size: "standard-2", byoh_service_cidr4: cidr)
        end
        expect(warnings_with(full_rates + k8s_rates)).to eq [
          "location byoh-1 offers Kubernetes, but its service network 172.31.0.0/16 overlaps underlay_cidrs 172.31.0.0/24",
          "location byoh-1: existing Kubernetes clusters use the service network 10.96.0.0/16, which overlaps underlay_cidrs 10.96.0.0/24",
        ]
        location.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => false}))
        expect(warnings_with(full_rates)).to eq [
          "location byoh-1: existing Kubernetes clusters use the service network 10.96.0.0/16, which overlaps underlay_cidrs 10.96.0.0/24",
          "location byoh-1: existing Kubernetes clusters use the service network 172.31.0.0/16, which overlaps underlay_cidrs 172.31.0.0/24",
        ]
      end

      it "passes on what the pins say must be refreshed" do
        allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "k8s-service").id)
        add_pool("5.9.10.0/30", "public")
        allow(ByohK8sPins).to receive_messages(pinned_versions: [Option.selectable_kubernetes_versions.first], warnings: ["the signing key expires soon"])
        expect(warnings_with(full_rates + k8s_rates)).to eq ["location byoh-1 offers Kubernetes, but the signing key expires soon"]
      end

      it "is quiet with the service project, the rates and a pinned version" do
        allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "k8s-service").id)
        add_pool("5.9.10.0/30", "public")
        allow(ByohK8sPins).to receive(:pinned_versions).and_return([Option.selectable_kubernetes_versions.first])
        expect(warnings_with(full_rates + k8s_rates)).to eq []
      end
    end
  end

  describe ".missing_rates with required" do
    it "checks the given rates instead of the minimum ones" do
      expect(described_class.missing_rates("hetzner-fsn1", required: described_class::KUBERNETES_RATES)).to eq []
      expect(described_class.missing_rates("byoh-1", [], required: described_class::KUBERNETES_RATES)).to eq described_class::KUBERNETES_RATES
    end
  end
end
