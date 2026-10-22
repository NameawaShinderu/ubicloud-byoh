# frozen_string_literal: true

Sequel.extension :migration

# rubocop:disable RSpec/DescribeClass
# There is no class in this case.
RSpec.describe "migrate/20261022_byoh_kubernetes_single_host.rb" do
  # rubocop:enable RSpec/DescribeClass
  let(:migration) {
    # Sequel.migration registers each migration it defines; take ours back out.
    load File.expand_path("../../migrate/20261022_byoh_kubernetes_single_host.rb", __dir__)
    Sequel::Migration.descendants.pop
  }

  let(:cluster) {
    project = Project.create(name: "k8s-single-host")
    subnet = PrivateSubnet.create(name: "ps", location_id: Location::HETZNER_FSN1_ID, net6: "fd10:9b0b:6b4b:8fbb::/64", net4: "10.0.0.0/16", state: "waiting", project_id: project.id)
    KubernetesCluster.create(name: "kc", version: "v1.37", cp_node_count: 1, location_id: Location::HETZNER_FSN1_ID, project_id: project.id, target_node_size: "standard-2", private_subnet_id: subnet.id)
  }

  it "migrates down and up again while no cluster is single-host" do
    DB[:kubernetes_cluster].where(id: cluster.id).update(byoh_single_host: false)
    migration.apply(DB, :down)
    expect(DB[:kubernetes_cluster].columns!).not_to include(:byoh_single_host)
    migration.apply(DB, :up)
    expect(DB[:kubernetes_cluster].columns!).to include(:byoh_single_host)
  end

  it "refuses to migrate down while a cluster is single-host" do
    DB[:kubernetes_cluster].where(id: cluster.id).update(byoh_single_host: true)
    expect { migration.apply(DB, :down) }.to raise_error(RuntimeError, /\Arefusing to migrate down: there are single-host BYOH Kubernetes clusters/)
  end
end
