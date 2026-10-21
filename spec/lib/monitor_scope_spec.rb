# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe MonitorScope do
  let(:vm_host_ds) { VmHost.exclude(allocation_state: "unprepared") }
  let(:node_ds) { KubernetesNode.eager(:vm, :kubernetes_cluster) }
  let(:node_export_ds) { KubernetesNode.eager(:vm, :kubernetes_cluster, :kubernetes_nodepool) }
  let(:vm_ds) { Vm.exclude(unix_user: "runneradmin") }
  let(:monitor_models) { [vm_host_ds, PostgresServer, LoadBalancerVmPort, KubernetesCluster, node_ds] }
  let(:host_attached_types) { [vm_ds, VmHostSlice] }
  let(:metric_export_models) { [PostgresServer, vm_host_ds, node_export_ds] }

  def apply(names)
    described_class.apply(names, monitor_models:, host_attached_types:, metric_export_models:)
  end

  it "returns the lists unchanged when no scope is set" do
    result = apply(nil)
    expect(result[0]).to equal(monitor_models)
    expect(result[1]).to equal(host_attached_types)
    expect(result[2]).to equal(metric_export_models)
  end

  it "keeps only the named types' pulse checks, datasets included" do
    expect(Clog).to receive(:emit).with("monitor scoped", {monitor_scope: {types: %w[LoadBalancerVmPort KubernetesCluster KubernetesNode], monitor: %w[LoadBalancerVmPort KubernetesCluster KubernetesNode], metric_export: []}})
    mon, attached, export = apply([" LoadBalancerVmPort", "KubernetesCluster", "KubernetesNode ", "", "KubernetesNode"])
    expect(mon).to eq([LoadBalancerVmPort, KubernetesCluster, node_ds])
    expect(mon[2]).to equal(node_ds)
    expect(attached).to eq([])
    expect(export).to eq([])
  end

  it "exports metrics only for types named with :metrics" do
    mon, attached, export = apply(%w[KubernetesNode:metrics])
    expect(mon).to eq([])
    expect(attached).to eq([])
    expect(export).to eq([node_export_ds])
    expect(export[0]).to equal(node_export_ds)

    mon, _, export = apply(%w[KubernetesNode KubernetesNode:metrics PostgresServer:metrics])
    expect(mon).to eq([node_ds])
    expect(export).to eq([PostgresServer, node_export_ds])
  end

  it "keeps host-attached types named together with VmHost" do
    mon, attached, export = apply(%w[VmHost Vm])
    expect(mon).to eq([vm_host_ds])
    expect(attached).to eq([vm_ds])
    expect(export).to eq([])
  end

  it "refuses host-attached types without VmHost" do
    expect { apply(%w[Vm VmHostSlice]) }.to raise_error(ArgumentError, "MONITOR_RESOURCE_TYPES names Vm, VmHostSlice, which bin/monitor checks only through VmHost; name VmHost too")
  end

  it "refuses unknown types and lists the known ones" do
    known = "KubernetesCluster, KubernetesNode, KubernetesNode:metrics, LoadBalancerVmPort, PostgresServer, PostgresServer:metrics, Vm, VmHost, VmHost:metrics, VmHostSlice"
    expect { apply(%w[KubernetesNode LoadBalancer Kubernetesnode]) }.to raise_error(ArgumentError, "MONITOR_RESOURCE_TYPES names unknown types LoadBalancer, Kubernetesnode; bin/monitor knows #{known}")
    expect { apply(%w[LoadBalancerVmPort:metrics Vm:metrics]) }.to raise_error(ArgumentError, "MONITOR_RESOURCE_TYPES names unknown types LoadBalancerVmPort:metrics, Vm:metrics; bin/monitor knows #{known}")
  end

  it "refuses a scope that names no type" do
    expect { apply([" ", ""]) }.to raise_error(ArgumentError, "MONITOR_RESOURCE_TYPES names no type")
    expect { apply([]) }.to raise_error(ArgumentError, "MONITOR_RESOURCE_TYPES names no type")
  end

  it "reads MONITOR_RESOURCE_TYPES as a comma-separated list, unset by default" do
    expect(Config.monitor_resource_types).to be_nil
    ENV["TEST_MONITOR_RESOURCE_TYPES"] = "LoadBalancerVmPort,KubernetesNode"
    Config.class_eval do
      optional :test_monitor_resource_types, array(string)
    end
    expect(Config.test_monitor_resource_types).to eq(%w[LoadBalancerVmPort KubernetesNode])
  ensure
    ENV.delete("TEST_MONITOR_RESOURCE_TYPES")
  end
end
