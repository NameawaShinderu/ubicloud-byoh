# frozen_string_literal: true

Sequel.extension :migration

# rubocop:disable RSpec/DescribeClass
# There is no class in this case.
RSpec.describe "migrate/20261022_byoh_kubernetes_service_cidr.rb" do
  # rubocop:enable RSpec/DescribeClass
  let(:migration) {
    # Sequel.migration registers each migration it defines; take ours back out.
    load File.expand_path("../../migrate/20261022_byoh_kubernetes_service_cidr.rb", __dir__)
    Sequel::Migration.descendants.pop
  }

  let(:cluster) {
    project = Project.create(name: "k8s-cidr")
    subnet = PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "10.0.0.0/16", state: "waiting", project_id: project.id)
    KubernetesCluster.create(name: "kc", version: "v1.37", cp_node_count: 1, location_id: Location::HETZNER_FSN1_ID, project_id: project.id, target_node_size: "standard-2", private_subnet_id: subnet.id)
  }

  def set(value)
    DB.transaction(savepoint: true) { DB[:kubernetes_cluster].where(id: cluster.id).update(byoh_service_cidr4: value) }
  end

  it "migrates down and up again while no cluster has a service network" do
    cluster
    migration.apply(DB, :down)
    expect(DB[:kubernetes_cluster].columns!).not_to include(:byoh_service_cidr4)
    migration.apply(DB, :up)
    expect(DB[:kubernetes_cluster].columns!).to include(:byoh_service_cidr4)
  end

  it "refuses to migrate down while a cluster has a service network" do
    set("172.30.0.0/16")
    expect { migration.apply(DB, :down) }.to raise_error(RuntimeError, /\Arefusing to migrate down: there are Kubernetes clusters with a byoh_service_cidr4/)
  end

  it "accepts only an IPv4 network" do
    expect(set("172.30.0.0/16")).to eq 1
    expect(set(nil)).to eq 1
    expect { set("fd00::/108") }.to raise_error(Sequel::CheckConstraintViolation, /kubernetes_cluster_byoh_service_cidr4_check/)
  end
end
