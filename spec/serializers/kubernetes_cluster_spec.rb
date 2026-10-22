# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Serializers::KubernetesCluster do
  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "UbicloudKubernetesService").id)
  end

  describe ".serialize_internal" do
    it "serializes a KubernetesCluster without the detailed option" do
      project = Project.create(name: "default")
      kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "cluster", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, version: Option.selectable_kubernetes_versions.first).subject
      kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "nodepool", node_count: 2, kubernetes_cluster_id: kc.id, target_node_size: "standard-2").subject
      KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: kn.id)

      expected_result = {
        id: kc.ubid,
        name: "cluster",
        location: "eu-central-h1",
        display_state: "creating",
        cp_node_count: 3,
        node_size: "standard-2",
        version: Option.selectable_kubernetes_versions.first,
      }

      expect(described_class.serialize_internal(kc)).to eq(expected_result)
    end

    it "serializes a KubernetesCluster with the detailed option" do
      project = Project.create(name: "default")
      kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "cluster", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, version: Option.selectable_kubernetes_versions.first).subject
      kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "nodepool", node_count: 2, kubernetes_cluster_id: kc.id, target_node_size: "standard-2").subject
      cp_vm = create_vm
      KubernetesNode.create(vm_id: cp_vm.id, kubernetes_cluster_id: kc.id)
      KubernetesNode.create(vm_id: create_vm.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: kn.id)

      expected_result = {
        id: kc.ubid,
        name: "cluster",
        location: "eu-central-h1",
        display_state: "creating",
        cp_node_count: 3,
        node_size: "standard-2",
        version: Option.selectable_kubernetes_versions.first,
        cp_vms: Serializers::Vm.serialize([cp_vm]),
        nodepools: Serializers::KubernetesNodepool.serialize([kn], {detailed: true}),
      }

      expect(described_class.serialize_internal(kc, {detailed: true})).to eq(expected_result)
    end

    it "says where a BYOH cluster's apiserver and services are reached" do
      location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
        byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
      load_k8s_rates("byoh-1")
      pin_k8s_versions(Option.selectable_kubernetes_versions.first)
      kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "cluster", project_id: Project.create(name: "default").id, location_id: location.id, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first).subject
      expect(kc).to receive_messages(byoh_api_server_url: "https://198.51.100.5:443", byoh_services_endpoints: ["203.0.113.20"])

      expect(described_class.serialize_internal(kc)).not_to include(:api_server_endpoint, :services_endpoints)
      expect(described_class.serialize_internal(kc, {detailed: true})).to include(api_server_endpoint: "https://198.51.100.5:443", services_endpoints: ["203.0.113.20"])
    end
  end
end
