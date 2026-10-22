# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Clover, "cli kc show" do
  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "UbicloudKubernetesService").id)
  end

  it "shows the BYOH endpoint fields only for a cluster in a BYOH location, unless asked for" do
    kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "test-kc", version: Option.selectable_kubernetes_versions.first, project_id: @project.id, location_id: Location::HETZNER_FSN1_ID).subject
    expect(cli(%w[kc eu-central-h1/test-kc show])).not_to include("endpoint")
    expect(cli(%w[kc eu-central-h1/test-kc show -f id])).to eq "id: #{kc.ubid}\n"
    expect(cli(%w[kc eu-central-h1/test-kc show -f id,api-server-endpoint,services-endpoints], status: 400)).to start_with "! Invalid field(s) given in kc show -f option: api-server-endpoint,services-endpoints\n"

    location = create_byoh_location(name: "byoh-1")
    location.update(visible: true, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
    load_k8s_rates("byoh-1")
    pin_k8s_versions(Option.selectable_kubernetes_versions.first)
    byoh_kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-kc", version: Option.selectable_kubernetes_versions.first, project_id: @project.id, location_id: location.id, cp_node_count: 1).subject
    api_lb = LoadBalancer.create(private_subnet_id: byoh_kc.private_subnet_id, name: byoh_kc.apiserver_load_balancer_name, health_check_endpoint: "/healthz", project_id: @project.id, custom_hostname: "byoh-kc-apiserver-abcde.k8s.example.com")
    services_lb = LoadBalancer.create(private_subnet_id: byoh_kc.private_subnet_id, name: byoh_kc.services_load_balancer_name, health_check_endpoint: "/", project_id: @project.id)
    byoh_kc.update(api_server_lb_id: api_lb.id, services_lb_id: services_lb.id)
    np = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 2, kubernetes_cluster_id: byoh_kc.id).subject
    {"10.98.1.20" => "203.0.113.20", "10.98.1.30" => "203.0.113.30"}.each do |ip, external_ip|
      vm = create_vm(project_id: @project.id, location_id: location.id, name: "w-#{ip.tr(".", "-")}")
      KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: byoh_kc.id, kubernetes_nodepool_id: np.id)
      AssignedVmAddress.create(dst_vm_id: vm.id, ip:, external_ip:)
    end

    expect(cli(%w[kc byoh-1/byoh-kc show])).to include("version: #{byoh_kc.version}\napi-server-endpoint: https://byoh-kc-apiserver-abcde.k8s.example.com:443\nservices-endpoints: 203.0.113.20, 203.0.113.30\nnodepool 1:")
    expect(cli(%w[kc byoh-1/byoh-kc show -f services-endpoints])).to eq "services-endpoints: 203.0.113.20, 203.0.113.30\n"
  end
end
