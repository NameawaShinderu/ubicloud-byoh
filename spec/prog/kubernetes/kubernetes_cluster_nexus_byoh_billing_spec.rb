# frozen_string_literal: true

require_relative "../../model/spec_helper"
require "stringio"
require "tmpdir"

# Billing of a managed Kubernetes cluster on a BYOH location, priced
# by the rates bin/byoh-location rates copies into the operator's
# overlay directory: the customer pays the three Kubernetes resource
# types, and the node VMs, which live in the non-billable service
# project, bill nothing of their own.
RSpec.describe Prog::Kubernetes::KubernetesClusterNexus do
  subject(:nx) { described_class.new(kubernetes_cluster.strand) }

  let(:dir) { Dir.mktmpdir }
  let(:service_project) { Project.create(name: "ubicloud-kubernetes-service", billable: false) }
  let(:customer_project) { Project.create(name: "customer") }
  let(:location) {
    create_byoh_location(name: "byoh-k", overlay_ipv4_cidrs: ["172.20.0.0/15"]).tap {
      it.update(visible: true, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true, "service_cidr4" => "172.30.0.0/16"}))
    }
  }
  let(:kubernetes_cluster) {
    described_class.assemble(name: "billed", project_id: customer_project.id, location_id: location.id, cp_node_count: 1).subject
  }
  let(:nodepool) {
    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "billed-np", node_count: 2, kubernetes_cluster_id: kubernetes_cluster.id, target_node_size: "standard-4").subject
  }

  before do
    allow(Config).to receive_messages(billing_rates_extra_dir: dir, kubernetes_service_project_id: service_project.id)
    out = StringIO.new
    err = StringIO.new
    expect(ByohLocationCli.new(out:, err:).run(["rates", "--location", location.name, "--rates-from", "hetzner-fsn1"])).to eq 0
    # What web, respirate and monitor load when restarted after the copy.
    rates = BillingRate.load_rates(BillingRate.rate_globs)
    allow(BillingRate).to receive(:rates).and_return(rates)
    pin_k8s_versions(*Option.selectable_kubernetes_versions)
  end

  after { FileUtils.rm_rf(dir) }

  def add_node(nodepool: nil, size: "standard-2", storage_gib: 40)
    Prog::Kubernetes::KubernetesNodeNexus.assemble(
      Config.kubernetes_service_project_id,
      sshable_unix_user: "ubi",
      name: "#{kubernetes_cluster.ubid}-#{SecureRandom.alphanumeric(5).downcase}",
      location_id: location.id,
      size:,
      storage_volumes: [{encrypted: true, size_gib: storage_gib}],
      boot_image: "ubuntu-noble",
      enable_ip4: true,
      kubernetes_cluster_id: kubernetes_cluster.id,
      kubernetes_nodepool_id: nodepool&.id,
    ).subject
  end

  def records
    # The prog's own cluster object, reloaded, as each strand run loads it.
    nx.kubernetes_cluster.reload.active_billing_records.map {
      rate = it.billing_rate
      [rate["resource_type"], rate["resource_family"], rate["location"], it.amount.to_i]
    }
  end

  it "takes the location: its rates are loaded" do
    expect(Option.kubernetes_rates_loaded?(location)).to be true
    expect(Option.kubernetes_locations(project: customer_project)).to include location
  end

  it "bills the customer for the control plane, the worker vCPUs and the worker storage at the copied rates" do
    add_node
    2.times { add_node(nodepool:, size: "standard-4", storage_gib: 80) }

    expect { nx.update_billing_records }.to hop("wait")

    expect(records).to contain_exactly(
      ["KubernetesControlPlaneVCpu", "standard", "byoh-k", 2],
      ["KubernetesWorkerVCpu", "standard", "byoh-k", 4],
      ["KubernetesWorkerVCpu", "standard", "byoh-k", 4],
      ["KubernetesWorkerStorage", "standard", "byoh-k", 80],
      ["KubernetesWorkerStorage", "standard", "byoh-k", 80],
    )
    billed = nx.kubernetes_cluster.active_billing_records
    expect(billed.map(&:project_id).uniq).to eq [customer_project.id]
    expect(billed.map(&:resource_id).uniq).to eq [kubernetes_cluster.id]
    expect(billed.map(&:resource_name).uniq).to eq ["billed"]

    # Each record is priced by the location's own copy of the rate
    # hetzner-fsn1 charges now, never by hetzner-fsn1's row itself.
    overlay_ids = YAML.load_file(File.join(dir, "byoh-k.yml"), permitted_classes: [Time]).map { it["id"] }
    expect(billed.map(&:billing_rate_id)).to all(satisfy { overlay_ids.include?(it) })
    billed.each do |record|
      rate = record.billing_rate
      upstream = BillingRate.unit_price_from_resource_properties(rate["resource_type"], rate["resource_family"], "hetzner-fsn1")
      expect(rate["unit_price"]).to eq upstream
    end
  end

  it "bills a burstable node pool at its own worker rate" do
    add_node
    burstable = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "burst-np", node_count: 1, kubernetes_cluster_id: kubernetes_cluster.id, target_node_size: "burstable-2").subject
    add_node(nodepool: burstable, size: "burstable-2")

    expect { nx.update_billing_records }.to hop("wait")
    expect(records).to include(["KubernetesWorkerVCpu", "burstable", "byoh-k", 2])
  end

  it "follows a scaled node pool and finalizes every record when the cluster is destroyed" do
    add_node
    workers = Array.new(2) { add_node(nodepool:, size: "standard-4", storage_gib: 80) }
    expect { nx.update_billing_records }.to hop("wait")
    expect(records.size).to eq 5
    # Start the records in the past, so that finalizing one leaves a
    # non-empty span.
    nx.kubernetes_cluster.active_billing_records_dataset.update(span: Sequel.lit("tstzrange(lower(span) - interval '10 seconds', NULL)"))

    # Scale down: the retiring node leaves the bill.
    workers.first.incr_retire
    nx.kubernetes_cluster.reload
    expect { nx.update_billing_records }.to hop("wait")
    expect(records.count { it.first == "KubernetesWorkerVCpu" }).to eq 1
    expect(records.size).to eq 3

    nx.before_destroy
    expect(records).to eq []
    expect(BillingRecord.where(resource_id: kubernetes_cluster.id).all.map { it.span.end }).to all(be_a(Time))
  end

  it "creates no billing record for node VMs in the service project" do
    nodes = [add_node, add_node(nodepool:, size: "standard-4", storage_gib: 80)]
    nodes.each do |node|
      expect(node.vm.project_id).to eq service_project.id
      expect { Prog::Vm::Metal::Nexus.new(node.vm.strand).create_billing_record }.to hop("prep")
    end

    expect(BillingRecord.where(project_id: service_project.id).count).to eq 0
    expect(BillingRecord.where(resource_id: nodes.map(&:vm_id)).count).to eq 0

    # The same VM in a billable project is billed at the location's VM
    # rates, so nothing but the project keeps the node VMs off the bill.
    service_project.update(billable: true)
    nodes.first.vm.update(ip4_enabled: false)
    expect { Prog::Vm::Metal::Nexus.new(nodes.first.vm.strand).create_billing_record }.to hop("prep")
    expect(BillingRecord.where(resource_id: nodes.first.vm_id).all.map { it.billing_rate["location"] }.uniq).to eq ["byoh-k"]
  end
end
