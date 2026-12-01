# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "kubernetes-cluster" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }
  let(:k8s_project) { Project.create(name: "UbicloudKubernetesService") }
  let(:kc) {
    kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "cluster",
      version: Option.selectable_kubernetes_versions.first,
      cp_node_count: 3,
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
      target_node_size: "standard-2",
    ).subject
    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
      name: "np",
      node_count: 2,
      kubernetes_cluster_id: kc.id,
    ).subject
    kc
  }

  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(k8s_project.id)
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      [
        [:get, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/nodepool"],
        [:delete, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/nodepool/bar_name"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/nodepool/bar_name/rename"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/nodepool/bar_name/resize"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/nodepool/bar_name/upgrade"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/foo_name/node/baz_name/retire"],
        [:delete, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}"],
        [:delete, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}"],
        [:get, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}"],
        [:get, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}"],
        [:post, "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}/upgrade"],
      ].each do |method, path|
        send method, path

        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
    end

    describe "metrics" do
      let(:tsdb_client) { instance_double(VictoriaMetrics::Client) }

      it "queries every kubernetes metric against the cluster ubid" do
        allow(VictoriaMetricsResource).to receive(:client_for_project).with(k8s_project.id).and_return(tsdb_client)
        queries = []
        expect(tsdb_client).to receive(:query_range).exactly(Metrics::KUBERNETES_METRICS.values.sum { it.series.count }).times do |query:, **|
          queries << query
          [{"values" => [[1619712000, "1.5"]], "labels" => {"instance" => "kn1"}}]
        end

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/metrics"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["metrics"].size).to eq(Metrics::KUBERNETES_METRICS.size)
        expect(queries).to all(include(kc.ubid))
      end

      it "returns 404 when no victoria metrics resource is configured" do
        allow(VictoriaMetricsResource).to receive(:client_for_project).with(k8s_project.id).and_return(nil)

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/metrics"

        expect(last_response).to have_api_error(404, "Metrics are not configured for this instance")
      end

      describe "on a BYOH location" do
        let(:byoh) {
          Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
            byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        }
        let(:path) { "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/#{kc.name}/metrics" }

        before { kc.update(location_id: byoh.id) }

        it "says metrics are not available when the site runs no metrics store" do
          expect(VictoriaMetricsResource).not_to receive(:client_for_project)
          get path
          expect(last_response).to have_api_error(404, Clover::BYOH_KUBERNETES_METRICS_UNAVAILABLE)
        end

        it "queries the operator's metrics store, set by endpoint or as a resource" do
          allow(VictoriaMetricsResource).to receive(:client_for_project).with(k8s_project.id).and_return(nil)
          allow(Config).to receive(:victoria_metrics_endpoint_override).and_return("http://metrics.example:8428")
          get path
          expect(last_response).to have_api_error(404, "Metrics are not configured for this instance")

          allow(Config).to receive(:victoria_metrics_endpoint_override).and_return(nil)
          VictoriaMetricsResource.create(project_id: k8s_project.id, location_id: byoh.id, name: "vmr", admin_user: "admin", admin_password: "pass",
            target_vm_size: "standard-2", target_storage_size_gib: 100, root_cert_1: "cert")
          get path
          expect(last_response).to have_api_error(404, "Metrics are not configured for this instance")
        end
      end

      it "fails when the metric name is invalid" do
        allow(VictoriaMetricsResource).to receive(:client_for_project).with(k8s_project.id).and_return(tsdb_client)

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/metrics?key=nope"

        expect(last_response).to have_api_error(400, "Invalid metric name")
      end
    end

    describe "list" do
      it "success list" do
        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster"

        expect(last_response.status).to eq(200)
        parsed_body = JSON.parse(last_response.body)
        expect(parsed_body["items"].length).to eq(1)
        expect(parsed_body["count"]).to eq(1)
        expect(parsed_body["items"][0]["name"]).to eq("cluster")
        expect(parsed_body["items"][0]["version"]).to eq(Option.selectable_kubernetes_versions.first)
      end
    end

    describe "create" do
      it "success" do
        version = Option.selectable_kubernetes_versions.last
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/kubernetes-cluster/test-cluster", {
          version:,
          worker_size: "standard-2",
          worker_nodes: 2,
          cp_nodes: 1,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-cluster")
        expect(JSON.parse(last_response.body)["version"]).to eq(version)
        expect(KubernetesCluster[name: "test-cluster"]).not_to be_nil
      end

      it "fails if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/kubernetes-cluster/test-cluster", {
          version: Option.selectable_kubernetes_versions.last,
          worker_size: "standard-2",
          worker_nodes: 2,
          cp_nodes: 1,
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(KubernetesCluster[name: "test-cluster"]).to be_nil
      end

      it "returns 400 for invalid kubernetes version" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/kubernetes-cluster/test-cluster", {
          version: "v1.30",
          worker_size: "standard-2",
          worker_nodes: 2,
          cp_nodes: 1,
        }.to_json

        expect(last_response.status).to eq(400)
        expect(last_response).to have_api_error(400, "Validation failed for following fields: version")
        parsed_body = JSON.parse(last_response.body)
        expect(parsed_body["error"]["details"]["version"]).to include("Kubernetes version \"v1.30\" is not supported")
        expect(parsed_body["error"]["details"]["version"]).to include("Available versions:")
      end

      it "returns 400 for a supported kubernetes version that is not selectable" do
        version = (Option.kubernetes_versions - Option.selectable_kubernetes_versions).first
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/kubernetes-cluster/test-cluster", {
          version:,
          worker_size: "standard-2",
          worker_nodes: 2,
          cp_nodes: 1,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: version")
        expect(KubernetesCluster[name: "test-cluster"]).to be_nil
      end
    end

    describe "show" do
      it "success" do
        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(kc.name)
      end

      it "success ubid" do
        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(kc.name)
      end

      it "shows the endpoints of a BYOH cluster" do
        location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        load_k8s_rates("byoh-1")
        pin_k8s_versions(Option.selectable_kubernetes_versions.first)
        byoh_kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-kc", version: Option.selectable_kubernetes_versions.first, cp_node_count: 1, project_id: project.id, location_id: location.id).subject

        get "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-kc"
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("api_server_endpoint", "services_endpoints")).to eq("api_server_endpoint" => nil, "services_endpoints" => [])

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}"
        expect(JSON.parse(last_response.body).keys).not_to include("api_server_endpoint", "services_endpoints")
        expect(byoh_kc.byoh_services_endpoints).to eq []
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/not-exists-cluster"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end
    end

    describe "kubeconfig" do
      it "success" do
        kc.update(kubeconfig: "kubeconfig content")

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/kubeconfig"

        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("kubeconfig content")
      end

      it "fails when the cluster has not generated a kubeconfig yet" do
        kc.update(kubeconfig: nil)

        get "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/kubeconfig"

        expect(last_response).to have_api_error(422, "Cluster is not ready, kubeconfig is not available yet")
      end
    end

    describe "delete" do
      it "success" do
        delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}"

        expect(last_response.status).to eq(204)
        expect(kc.destroy_set?).to be true
      end

      it "success ubid" do
        delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}"

        expect(last_response.status).to eq(204)
        expect(kc.destroy_set?).to be true
      end
    end

    describe "nodepool" do
      let(:kn) { kc.nodepools.first }

      describe "create" do
        it "creates a nodepool and requests bootstrapping" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: "np2", node_size: "standard-2", node_count: 2}.to_json

          expect(last_response.status).to eq(200)
          body = JSON.parse(last_response.body)
          expect(body["name"]).to eq("np2")
          expect(body["node_count"]).to eq(2)
          expect(body["node_size"]).to eq("standard-2")
          expect(body["version"]).to eq(kc.version)
          expect(kc.nodepools_dataset.first(name: "np2").start_bootstrapping_set?).to be true
        end

        it "fails if project has hit spending cutoff" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          project.update(cutoff_at: Time.now)

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: "np2", node_size: "standard-2", node_count: 2}.to_json

          expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
          expect(kc.nodepools_dataset.first(name: "np2")).to be_nil
        end

        it "returns an error while the cluster is not in wait" do
          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: "np2", node_size: "standard-2", node_count: 1}.to_json

          expect(last_response).to have_api_error(422, "Cluster is not ready to add a nodepool")
          expect(kc.nodepools_dataset.count).to eq(1)
        end

        it "returns an error while the cluster has an upgrade pending" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          kc.incr_upgrade

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: "np2", node_size: "standard-2", node_count: 1}.to_json

          expect(last_response).to have_api_error(422, "Cluster is not ready to add a nodepool")
          expect(kc.nodepools_dataset.count).to eq(1)
        end

        it "returns an error when the nodepool name is taken" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: kn.name, node_size: "standard-2", node_count: 1}.to_json

          expect(last_response).to have_api_error(400, "Validation failed for following fields: name")
          expect(kc.nodepools_dataset.count).to eq(1)
        end

        it "checks vCPU quota" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          project.add_quota(quota_id: ProjectQuota.default_quotas["KubernetesVCpu"]["id"], value: 10)

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool", {name: "np2", node_size: "standard-4", node_count: 3}.to_json

          expect(last_response).to have_api_error(400, "Validation failed for following fields: node_count")
          expect(JSON.parse(last_response.body)["error"]["details"]["node_count"]).to eq("Insufficient quota for requested size. Requested vCPU count: 12, currently used vCPU count: 10, maximum allowed vCPU count: 10, remaining vCPU count: 0")
          expect(kc.nodepools_dataset.count).to eq(1)
        end
      end

      describe "delete" do
        it "deletes a nodepool by name or ubid" do
          kn2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id).subject

          [kn2.name, kn2.ubid].each do |identifier|
            delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{identifier}"

            expect(last_response.status).to eq(204)
            expect(kn2.destroy_set?).to be true
          end
        end

        it "does not allow deleting the last nodepool of a cluster" do
          delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}"

          expect(last_response).to have_api_error(422, "You cannot delete the last nodepool of a cluster")
          expect(kn.destroy_set?).to be false
        end

        it "does not allow deleting the last nodepool that is not already being destroyed" do
          kn2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id).subject

          delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn2.name}"
          expect(last_response.status).to eq(204)

          delete "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}"

          expect(last_response).to have_api_error(422, "You cannot delete the last nodepool of a cluster")
          expect(kn.destroy_set?).to be false
        end
      end

      describe "rename" do
        it "renames the nodepool" do
          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/rename", {name: "np-renamed"}.to_json

          expect(last_response.status).to eq(200)
          expect(JSON.parse(last_response.body)["name"]).to eq("np-renamed")
          expect(kn.reload.name).to eq("np-renamed")
        end

        it "returns an error when the new name is taken" do
          Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np2", node_count: 1, kubernetes_cluster_id: kc.id)

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/rename", {name: "np2"}.to_json

          expect(last_response).to have_api_error(400, "kubernetes_cluster_id and name is already taken")
          expect(kn.reload.name).to eq("np")
        end

        it "returns an error for an invalid name" do
          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/rename", {name: "INVALID_NAME"}.to_json

          expect(last_response).to have_api_error(400, "Validation failed for following fields: name")
          expect(kn.reload.name).to eq("np")
        end
      end

      describe "resize" do
        it "success" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          [kn.name, kn.ubid].each do |identifier|
            new_count = rand(1..10)
            kn.strand.prog_class.new(kn.strand).decr_scale_worker_count
            post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{identifier}/resize", {node_count: new_count}.to_json

            expect(last_response.status).to eq(200)
            body = JSON.parse(last_response.body)
            expect(body["node_count"]).to eq(new_count)
            expect(kn.reload.node_count).to eq(new_count)
            expect(kn.scale_worker_count_set?).to be true
          end
        end

        it "fails if project has hit spending cutoff" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          project.update(cutoff_at: Time.now)
          node_count = kn.node_count

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: node_count + 1}.to_json

          expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
          expect(kn.reload.node_count).to eq(node_count)
        end

        it "returns validation error for bad input" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 0}.to_json

          expect(last_response.status).to eq(400)
        end

        it "returns an error while the cluster is not in wait" do
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 4}.to_json

          expect(last_response).to have_api_error(422, "Cluster is not ready to resize a nodepool")
          expect(kn.reload.node_count).to eq(2)
        end

        it "returns an error while the cluster has an upgrade pending" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          kc.incr_upgrade

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 4}.to_json

          expect(last_response).to have_api_error(422, "Cluster is not ready to resize a nodepool")
          expect(kn.reload.node_count).to eq(2)
        end

        it "returns an error while the nodepool is not in wait" do
          kc.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 4}.to_json

          expect(last_response).to have_api_error(422, "Nodepool is not ready to be resized")
          expect(kn.reload.node_count).to eq(2)
        end

        it "returns an error while the nodepool has an upgrade pending" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          kn.incr_upgrade

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 4}.to_json

          expect(last_response).to have_api_error(422, "Nodepool is not ready to be resized")
          expect(kn.reload.node_count).to eq(2)
        end

        it "checks vCPU quota when scaling up" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          kn.update(target_node_size: "standard-4", node_count: 5)
          expect(project.reload.current_resource_usage("KubernetesVCpu")).to eq 26 # cp: 3*2 + workers: 5*4

          project.add_quota(quota_id: ProjectQuota.default_quotas["KubernetesVCpu"]["id"], value: 15)
          expect(project.reload.effective_quota_value("KubernetesVCpu")).to eq 15

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 10}.to_json
          expect(last_response.status).to eq(400)
          expect(last_response.body).to include("Insufficient quota for requested size")

          # Allows downsizing, even though the new quota is still not enough
          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/resize", {node_count: 4}.to_json
          expect(last_response.status).to eq(200)
          expect(kn.reload.node_count).to eq(4)
        end
      end

      describe "upgrade" do
        it "upgrades the nodepool to the cluster version" do
          kn.update(version: Option.kubernetes_versions[2])
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/upgrade"

          expect(last_response.status).to eq(200)
          expect(JSON.parse(last_response.body)["version"]).to eq(kc.version)
          expect(kn.reload.version).to eq(kc.version)
          expect(kn.upgrade_requested_set?).to be true
          expect(kn.upgrade_set?).to be false
          expect(kc.upgrade_nodepools_set?).to be true
        end

        it "returns an error when the nodepool is at the cluster version" do
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/upgrade"

          expect(last_response).to have_api_error(422, "Nodepool is not ready to be upgraded")
          expect(kn.reload.version).to eq(kc.version)
          expect(kn.upgrade_requested_set?).to be false
        end

        it "returns an error when the cluster is not idle" do
          kn.update(version: Option.kubernetes_versions[1])
          kc.strand.update(label: "upgrade")
          kn.strand.update(label: "wait")

          post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/nodepool/#{kn.name}/upgrade"

          expect(last_response).to have_api_error(422, "Nodepool is not ready to be upgraded")
          expect(kn.reload.version).to eq(Option.kubernetes_versions[1])
          expect(kn.upgrade_requested_set?).to be false
        end
      end
    end

    describe "retire node" do
      let(:kn) { kc.nodepools.first }

      def assemble_worker_node(name)
        Prog::Kubernetes::KubernetesNodeNexus.assemble(k8s_project.id, sshable_unix_user: "ubi", name:, location_id: Location::HETZNER_FSN1_ID, size: "standard-2", storage_volumes: [{encrypted: true, size_gib: 40}], boot_image: "kubernetes-#{kc.version.tr(".", "_")}", enable_ip4: true, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: kn.id).subject
      end

      it "retires a worker node by name and decrements node_count" do
        node = assemble_worker_node("worker-by-name")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/node/#{node.name}/retire"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["node_count"]).to eq(1)
        expect(node.retire_set?).to be true
        expect(kn.reload.node_count).to eq(1)
      end

      it "returns 404 when the node does not exist in the cluster" do
        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/node/missing-node/retire"

        expect(last_response.status).to eq(404)
        expect(kn.reload.node_count).to eq(2)
      end

      it "does not allow retiring the last node of a nodepool" do
        kn.update(node_count: 1)
        node = assemble_worker_node("last-node")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/node/#{node.name}/retire"

        expect(last_response).to have_api_error(422, "You cannot retire the last node of a nodepool")
        expect(node.retire_set?).to be false
        expect(kn.reload.node_count).to eq(1)
      end

      it "does not allow retiring a node that is already being retired" do
        node = assemble_worker_node("retiring-node")
        node.incr_retire

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.name}/node/#{node.name}/retire"

        expect(last_response).to have_api_error(422, "Node retiring-node is already being retired")
        expect(kn.reload.node_count).to eq(2)
      end
    end

    describe "on a BYOH location" do
      let(:newer) { Option.selectable_kubernetes_versions[0] }
      let(:older) { Option.selectable_kubernetes_versions[1] }
      let(:byoh) {
        Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
      }

      def create_cluster(version)
        post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster", {version:, worker_size: "standard-2", worker_nodes: 1, cp_nodes: 1}.to_json
      end

      it "refuses a location without Kubernetes before the version" do
        byoh.update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => false}))
        create_cluster("v0.1")
        expect(last_response).to have_api_error(400, "Validation failed for following fields: location")
        expect(JSON.parse(last_response.body)["error"]["details"]["location"]).not_to include("byoh-1")
      end

      it "refuses the location until this process has loaded its Kubernetes rates" do
        byoh
        pin_k8s_versions(older)
        create_cluster(older)
        expect(last_response).to have_api_error(400, "Validation failed for following fields: location")
        expect(KubernetesCluster[name: "byoh-cluster"]).to be_nil
        load_k8s_rates("byoh-1")
        create_cluster(older)
        expect(last_response.status).to eq(200)
      end

      it "creates a cluster only with a pinned version" do
        byoh
        load_k8s_rates("byoh-1")
        pin_k8s_versions
        create_cluster(older)
        expect(last_response).to have_api_error(400, "Validation failed for following fields: version")
        pin_k8s_versions(older)
        create_cluster(older)
        expect(last_response.status).to eq(200)
        expect(KubernetesCluster[name: "byoh-cluster"].location_id).to eq byoh.id
      end

      describe "that keeps each cluster on one host" do
        # 4 cores and 26 GiB: one standard-2 control-plane node, one
        # standard-2 worker and one node of upgrade headroom fit.
        let(:host) { create_byoh_vm_host(byoh, net6: "fd00:7::/64", total_cpus: 8, total_cores: 4, used_cores: 0, total_hugepages_1g: 26, used_hugepages_1g: 0) }

        before do
          host
          # Eight nat pool addresses, one for each node.
          Address.create(cidr: "198.51.100.0/29", routed_to_host_id: host.id, exposure: "nat").populate_ipv4_addresses
          load_k8s_rates("byoh-1")
          pin_k8s_versions(older)
        end

        def error_details
          JSON.parse(last_response.body)["error"]["details"]
        end

        it "refuses three control-plane nodes" do
          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster", {version: older, worker_size: "standard-2", worker_nodes: 1, cp_nodes: 3}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: cp_nodes")
          expect(KubernetesCluster[name: "byoh-cluster"]).to be_nil
        end

        it "refuses nodes no host has room for, with one node of upgrade headroom" do
          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster", {version: older, worker_size: "standard-2", worker_nodes: 2, cp_nodes: 1}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: worker_nodes")
          expect(error_details["worker_nodes"]).to eq "This location keeps every node of a cluster on one host, and any host of this location lacks room for 3 nodes plus one for upgrades: they need 4 cores, 32 GiB and 4 public or nat IPv4 addresses, it has 4 cores, 26 GiB and 8 addresses free"

          create_cluster(older)
          expect(last_response.status).to eq(200)
          expect(KubernetesCluster[name: "byoh-cluster"].byoh_service_cidr4.to_s).to eq "10.96.0.0/12"
        end

        it "checks the cluster's host when a nodepool is added or grown" do
          create_cluster(older)
          kc = KubernetesCluster[name: "byoh-cluster"]
          kn = kc.nodepools.first
          kc.strand.update(label: "wait")
          kn.strand.update(label: "wait")
          vm = create_vm(vm_host_id: host.id)
          KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: kc.id)
          host.update(used_cores: 3, used_hugepages_1g: 24)

          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster/nodepool", {name: "np2", node_size: "standard-2", node_count: 1}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: node_count")
          expect(error_details["node_count"]).to start_with "This location keeps every node of a cluster on one host, and the cluster's host lacks room for 1 node plus one for upgrades"

          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster/nodepool/#{kn.name}/resize", {node_count: 2}.to_json
          expect(last_response).to have_api_error(400, "Validation failed for following fields: node_count")
          expect(kn.reload.node_count).to eq 1

          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster/nodepool/#{kn.name}/resize", {node_count: 1}.to_json
          expect(last_response.status).to eq(200)
          Semaphore.where(strand_id: kn.id).destroy

          host.update(used_cores: 0, used_hugepages_1g: 0)
          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster/nodepool/#{kn.name}/resize", {node_count: 2}.to_json
          expect(last_response.status).to eq(200)
          kn.strand.update(label: "wait")
          Semaphore.where(strand_id: kn.id).destroy
          post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/byoh-cluster/nodepool", {name: "np2", node_size: "standard-2", node_count: 1}.to_json
          expect(last_response.status).to eq(200)
        end
      end

      it "refuses to upgrade the cluster or a nodepool to a version without a pin" do
        pin_k8s_versions(older, newer)
        load_k8s_rates("byoh-1")
        kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-cluster", version: older, cp_node_count: 1, project_id: project.id, location_id: byoh.id).subject
        kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: kc.id).subject
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")
        pin_k8s_versions(older)

        post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/#{kc.ubid}/upgrade"
        expect(last_response).to have_api_error(422, "Kubernetes #{newer} has no pinned node packages in this location")
        expect(kc.reload.version).to eq older

        kc.this.update(version: newer)
        post "/project/#{project.ubid}/location/byoh-1/kubernetes-cluster/#{kc.ubid}/nodepool/#{kn.ubid}/upgrade"
        expect(last_response).to have_api_error(422, "Kubernetes #{newer} has no pinned node packages in this location")
        expect(kn.reload.version).to eq older
      end
    end

    describe "upgrade" do
      it "upgrades only the control plane when upgrade is available" do
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kn = kc.nodepools.first
        kn.update(version: Option.selectable_kubernetes_versions[1])
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}/upgrade"

        expect(last_response.status).to eq(200)
        expect(kc.reload.version).to eq(Option.selectable_kubernetes_versions.first)
        expect(kc.upgrade_set?).to be true
        expect(kc.upgrade_nodepools_set?).to be false
        expect(kn.reload.version).to eq(Option.selectable_kubernetes_versions[1])
        expect(kn.upgrade_requested_set?).to be false
        expect(kn.upgrade_set?).to be false
      end

      it "returns an error when no upgrade is available" do
        original_version = kc.version
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}/upgrade"

        expect(last_response).to have_api_error(422, "Cluster is not ready to be upgraded")
        expect(kc.reload.version).to eq(original_version)
      end

      it "returns an error when a nodepool is more than two minor versions behind" do
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kn = kc.nodepools.first
        kn.update(version: "v1.#{Option.kubernetes_minor_version(kc.version) - 3}")
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}/upgrade"

        expect(last_response).to have_api_error(422, "All nodepools must be upgraded to within two minor versions of the cluster first")
        expect(kc.reload.version).to eq(Option.selectable_kubernetes_versions[1])
        expect(kc.upgrade_set?).to be false
      end

      it "returns an error when the cluster is not idle" do
        original_version = Option.selectable_kubernetes_versions[1]
        kc.update(version: original_version)
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "bootstrap_worker_nodes")

        post "/project/#{project.ubid}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}/upgrade"

        expect(last_response).to have_api_error(422, "Cluster is not ready to be upgraded")
        expect(kc.reload.version).to eq(original_version)
        expect(kc.upgrade_set?).to be false
      end
    end
  end
end
