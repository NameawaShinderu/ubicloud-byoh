# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "Kubernetes" do
  let(:user) { create_account }

  let(:project) { user.create_project_with_default_policy("project-1") }

  let(:project_wo_permissions) { user.create_project_with_default_policy("project-2", default_policy: nil) }

  let(:kc) do
    cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "myk8s",
      version: Option.selectable_kubernetes_versions.first,
      project_id: project.id,
      location_id: Location::HETZNER_FSN1_ID,
    ).subject

    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
      name: "kn",
      node_count: 2,
      kubernetes_cluster_id: cluster.id,
    ).subject

    services_lb = Prog::Vnet::LoadBalancerNexus.assemble(
      cluster.private_subnet_id,
      name: cluster.services_load_balancer_name,
      algorithm: "hash_based",
      # TODO: change the api to support LBs without ports
      # The next two fields will be later modified by the sync_kubernetes_services label
      # These are just set for passing the creation validations
      src_port: 443,
      dst_port: 6443,
      health_check_endpoint: "/",
      health_check_protocol: "tcp",
      stack: LoadBalancer::Stack::IPV4,
    ).subject

    cluster.update(services_lb_id: services_lb.id)
    cluster
  end

  let(:kc_no_perm) do
    kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name: "not-my-k8s",
      version: Option.selectable_kubernetes_versions.first,
      project_id: project_wo_permissions.id,
      location_id: Location::HETZNER_FSN1_ID,
    ).subject
    Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
      name: "np-no-perm",
      node_count: 2,
      kubernetes_cluster_id: kc.id,
    ).subject
    kc
  end

  before do
    allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "UbicloudKubernetesService").id)
  end

  def assemble_worker_node(cluster, name)
    Prog::Kubernetes::KubernetesNodeNexus.assemble(cluster.project_id, sshable_unix_user: "ubi", name:, location_id: cluster.location_id, size: "standard-2", storage_volumes: [{encrypted: true, size_gib: 40}], boot_image: "kubernetes-#{cluster.version.tr(".", "_")}", enable_ip4: true, kubernetes_cluster_id: cluster.id, kubernetes_nodepool_id: cluster.nodepools.first.id).subject
  end

  describe "unauthenticated" do
    it "can not list without login" do
      visit "#{project.path}/kubernetes-cluster"
      expect(page.title).to eq("Ubicloud - Login")
    end

    it "can not create without login" do
      visit "#{project.path}/kubernetes-cluster/create"

      expect(page.title).to eq("Ubicloud - Login")
    end
  end

  describe "authenticated" do
    before do
      login(user.email)
    end

    describe "list" do
      it "shows the creation form with 0 kubernetes clusters" do
        visit "#{project.path}/kubernetes-cluster"

        expect(page.title).to eq("Ubicloud - Create Kubernetes Cluster")
        expect(page).to have_field "Cluster Name"
        expect(page).to have_button "Create"
      end

      it "lists existing permissible clusters" do
        kc
        kc_no_perm

        visit "#{project.path}/kubernetes-cluster"

        expect(page).to have_content "myk8s"
        expect(page).to have_no_content "not-my-k8s"
        expect(page).to have_content "Create Kubernetes Cluster"
      end

      it "doesn't show the create button without permission" do
        project
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        expect(KubernetesCluster.count).to eq(0)

        visit "#{project.path}/kubernetes-cluster"

        expect(page).to have_content("No Kubernetes Clusters")
        expect(page).to have_no_content "Create Kubernetes Cluster"

        kc
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        expect(KubernetesCluster.count).to eq(1)
        visit "#{project.path}/kubernetes-cluster"

        expect(page).to have_content(kc.name)
        expect(page).to have_no_content "No Kubernetes Clusters"
        expect(page).to have_no_content "Create Kubernetes Cluster"
      end
    end

    describe "create" do
      before do
        kc
        visit "#{project.path}/kubernetes-cluster/create"
        expect(page.title).to eq("Ubicloud - Create Kubernetes Cluster")
      end

      it "cannot create kubernetes cluster when location does not exist" do
        fill_in "Cluster Name", with: "cannotcreate"
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option
        choose option: Location::LEASEWEB_WDC02_UBID
        Location[Location::LEASEWEB_WDC02_ID].destroy

        click_button "Create"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content("ResourceNotFound")
      end

      it "can not create cluster if project has no valid payment method" do
        expect(described_class).to receive(:authorized_project).with(user, project.id).and_return(project).at_least(:once)
        expect(Config).to receive(:stripe_secret_key).and_return("secret_key").at_least(:once)

        page.refresh

        expect(page).to have_content "Project doesn't have valid billing information"

        fill_in "Cluster Name", with: "dummyk8s"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option

        click_button "Create"

        expect(page.title).to eq("Ubicloud - Create Kubernetes Cluster")
        expect(page).to have_content "Project doesn't have valid billing information"
      end

      it "offers a BYOH location that has Kubernetes with its pinned versions only" do
        older = Option.selectable_kubernetes_versions[1]
        rows = ByohPreflightWarnings::KUBERNETES_RATES.map do |type, family|
          {"id" => SecureRandom.uuid, "resource_type" => type, "resource_family" => family, "location" => "byoh-1", "unit_price" => 0.0001, "billed_by" => "duration", "active_from" => Time.utc(2020, 1, 1), "byoc" => false}
        end
        rates = BillingRate.rates + rows
        byoh = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "BYOH One", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        Location.create(name: "byoh-2", display_name: "byoh-2", ui_name: "BYOH Two", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        pin_k8s_versions(older)

        # Without its rates loaded, and without a pinned version, a BYOH
        # location is left out.
        page.refresh
        expect(page).to have_no_content "BYOH One"
        allow(BillingRate).to receive(:rates).and_return(rates)
        page.refresh
        expect(page).to have_content "BYOH One"
        expect(page).to have_no_content "BYOH Two"
        versions = page.all("label.form_location_#{byoh.ubid} input[name=version]", visible: false).map(&:value)
        expect(versions).to eq [older]
        expect(page.all("label.form_location_#{Location::HETZNER_FSN1_UBID} input[name=version]", visible: false).map(&:value)).to eq Option.selectable_kubernetes_versions

        # A location that keeps each cluster on one host offers one
        # control-plane node.
        cp_nodes = -> { page.all("label.form_location_#{byoh.ubid} input[name=cp_nodes]", visible: false).map(&:value) }
        expect(cp_nodes.call).to eq ["1", "3"]
        host = create_byoh_vm_host(byoh, net6: "fd00:7::/64", total_cpus: 16, total_cores: 8, used_cores: 0, total_hugepages_1g: 60, used_hugepages_1g: 0)
        Address.create(cidr: "198.51.100.0/29", routed_to_host_id: host.id, exposure: "nat").populate_ipv4_addresses
        page.refresh
        expect(cp_nodes.call).to eq ["1"]
        expect(page.all("label.form_location_#{Location::HETZNER_FSN1_UBID} input[name=cp_nodes]", visible: false).map(&:value)).to eq ["1", "3"]

        # Without JavaScript only the first location's versions can be
        # picked, so offer the BYOH location alone.
        allow(Config).to receive(:kubernetes_byoh_only).and_return(true)
        page.refresh
        expect(page.all("input[name=location]", visible: false).map(&:value)).to eq [byoh.ubid]
        fill_in "Cluster Name", with: "byohk8s"
        choose option: 1
        find('select#worker_nodes option[value="1"]:not([disabled])').select_option
        click_button "Create"
        expect(page).to have_flash_notice("'byohk8s' will be ready in a few minutes")
        expect(KubernetesCluster[name: "byohk8s"].values.slice(:location_id, :version)).to eq(location_id: byoh.id, version: older)
      end

      it "can create new kubernetes cluster" do
        fill_in "Cluster Name", with: "k8stest"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option

        [1, 2, 4, 8].each do
          expect(page).to have_content "#{it * 2} vCPUs / #{it * 8} GB RAM / #{it * 40} GB NVMe Storage"
        end

        click_button "Create"
        expect(page.title).to eq("Ubicloud - k8stest")
        expect(page).to have_flash_notice("'k8stest' will be ready in a few minutes")
        expect(KubernetesCluster.count).to eq(2)

        new_kc = KubernetesCluster[name: "k8stest"]

        expect(new_kc.project_id).to eq(project.id)
        expect(new_kc.cp_node_count).to eq(3)
        expect(new_kc.nodepools.first.node_count).to eq(4)
        expect(new_kc.private_subnet.name).to eq("#{new_kc.ubid}-subnet")
      end

      it "cannot create kubernetes cluster if project has hit spending cutoff" do
        cutoff_project(project)
        fill_in "Cluster Name", with: "k8stest"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option

        click_button "Create"

        expect_cutoff_redirect(project)
        expect(KubernetesCluster[name: "k8stest"]).to be_nil
      end

      it "can not create kubernetes cluster with invalid name" do
        fill_in "Cluster Name", with: "invalid name"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option

        click_button "Create"
        expect(page.title).to eq("Ubicloud - Create Kubernetes Cluster")
        expect(page).to have_content "Kubernetes cluster name must only contain lowercase"
        expect((find_field name: "name")["value"]).to eq("invalid name")
      end

      it "can not create kubernetes cluster with same name in same project & location" do
        fill_in "Cluster Name", with: "myk8s"
        choose option: Location::HETZNER_FSN1_UBID
        choose option: 3
        find('select#worker_nodes option[value="4"]:not([disabled])').select_option

        click_button "Create"
        expect(page.title).to eq("Ubicloud - Create Kubernetes Cluster")
        expect(page).to have_flash_error("project_id and location_id and name is already taken")
      end

      it "can not select invisible location" do
        expect { choose option: Location::GITHUB_RUNNERS_UBID }.to raise_error Capybara::ElementNotFound
      end

      it "can not create kubernetes cluster in a project when does not have permissions" do
        visit "#{project_wo_permissions.path}/kubernetes-cluster/create"

        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end
    end

    describe "show" do
      it "can show kubernetes cluster details" do
        kc
        visit "#{project.path}/kubernetes-cluster"
        expect(page.title).to eq("Ubicloud - Kubernetes Clusters")

        expect(page).to have_content kc.name

        click_link kc.name, href: "#{project.path}#{kc.path}"

        expect(page.title).to eq("Ubicloud - #{kc.name}")
        expect(page).to have_content kc.name
        expect(page).to have_content kc.ubid
        expect(page).to have_content kc.display_location
        expect(page).to have_content kc.version

        KubernetesNode.create(vm_id: create_vm(name: "cp1").id, kubernetes_cluster_id: kc.id)
        KubernetesNode.create(vm_id: create_vm(name: "cp2").id, kubernetes_cluster_id: kc.id)

        kn = kc.nodepools.first

        assemble_worker_node(kc, "node1")

        kc.reload
        expect(kc.display_state).to eq("creating")
        expect(page.body).to include "auto-refresh hidden"
        expect(page.body).to include "creating"
        expect(page).to have_content "Waiting for cluster to be ready..."
        expect(page).to have_no_content "Download"

        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")
        kc.update(kubeconfig: "kubeconfig content")
        page.refresh
        expect(page.body).not_to include "auto-refresh hidden"
        expect(page.body).to include "running"
        expect(page).to have_no_content "Waiting for cluster to be ready..."
        expect(page).to have_content "Download"

        within("#kubernetes-cluster-submenu") { click_link "Nodepools" }

        expect(page).to have_content kn.name

        kc.incr_destroy
        kc.reload

        expect(kc.display_state).to eq("deleting")
        within("#kubernetes-cluster-submenu") { click_link "Overview" }
        expect(page.body).to include "deleting"
        expect(page.body).to include "auto-refresh hidden"
      end

      it "shows a BYOH cluster's endpoints and its nodes' public addresses" do
        location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "BYOH One", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}))
        load_k8s_rates("byoh-1")
        pin_k8s_versions(Option.selectable_kubernetes_versions.first)
        cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-k8s", version: Option.selectable_kubernetes_versions.first, project_id: project.id, location_id: location.id, cp_node_count: 1).subject
        kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "kn", node_count: 1, kubernetes_cluster_id: cluster.id).subject
        api_lb = LoadBalancer.create(private_subnet_id: cluster.private_subnet_id, name: cluster.apiserver_load_balancer_name, health_check_endpoint: "/healthz", project_id: project.id)
        services_lb = LoadBalancer.create(private_subnet_id: cluster.private_subnet_id, name: cluster.services_load_balancer_name, health_check_endpoint: "/", project_id: project.id)
        cluster.update(api_server_lb_id: api_lb.id, services_lb_id: services_lb.id, kubeconfig: "kubeconfig content")
        cluster.strand.update(label: "wait")

        visit "#{project.path}#{cluster.path}"
        expect(page).to have_content "Waiting for a control plane address..."
        expect(page).to have_content "Waiting for a worker address..."
        expect(page).to have_no_content "Service URL"

        cp = create_vm(name: "cp1", project_id: project.id, location_id: location.id)
        KubernetesNode.create(vm_id: cp.id, kubernetes_cluster_id: cluster.id)
        AssignedVmAddress.create(dst_vm_id: cp.id, ip: "10.98.1.5", external_ip: "198.51.100.5")
        worker = create_vm(name: "node1", project_id: project.id, location_id: location.id)
        KubernetesNode.create(vm_id: worker.id, kubernetes_cluster_id: cluster.id, kubernetes_nodepool_id: kn.id)
        AssignedVmAddress.create(dst_vm_id: worker.id, ip: "10.98.1.9", external_ip: "203.0.113.9")
        page.refresh
        expect(page).to have_content "https://198.51.100.5:443"
        expect(page).to have_content "203.0.113.9"

        visit "#{project.path}#{kn.path}/nodes"
        expect(page).to have_content "node1"
        expect(page).to have_content "203.0.113.9"
        expect(page).to have_no_content "10.98.1.9"
      end

      it "shows a BYOH node's pool address on the nodes tab with endpoint pool" do
        location = Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "BYOH One", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true, "endpoint" => "pool"}))
        load_k8s_rates("byoh-1")
        pin_k8s_versions(Option.selectable_kubernetes_versions.first)
        cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "byoh-k8s", version: Option.selectable_kubernetes_versions.first, project_id: project.id, location_id: location.id, cp_node_count: 1).subject
        kn = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "kn", node_count: 1, kubernetes_cluster_id: cluster.id).subject
        worker = create_vm(name: "node1", project_id: project.id, location_id: location.id)
        KubernetesNode.create(vm_id: worker.id, kubernetes_cluster_id: cluster.id, kubernetes_nodepool_id: kn.id)
        AssignedVmAddress.create(dst_vm_id: worker.id, ip: "10.98.1.9", external_ip: "203.0.113.9")
        expect(cluster.byoh_services_endpoints).to eq []

        visit "#{project.path}#{kn.path}/nodes"
        expect(page).to have_content "10.98.1.9"
        expect(page).to have_no_content "203.0.113.9"

        location.update(byoh_kubernetes: nil)
        page.refresh
        expect(page).to have_content "203.0.113.9"
        expect(page).to have_no_content "10.98.1.9"
      end

      it "shows up on customer private subnet vms page" do
        visit "#{project.path}/location/#{kc.display_location}/private-subnet/#{kc.private_subnet.ubid}/vms"
        expect(page.title).to eq "Ubicloud - #{kc.private_subnet.name}"
        expect(page.all("#private-subnet-nics h3").map(&:text)).to eq ["Attached VMs", "Other Attached Resources"]
        expect(page.all("#private-subnet-nics td").map(&:text)).to eq ["No VM attached", "Kubernetes Cluster", kc.name, kc.ubid]
        click_link kc.name
        expect(page.title).to eq "Ubicloud - #{kc.name}"
      end

      it "works with ubid" do
        visit "#{project.path}/location/#{kc.display_location}/kubernetes-cluster/#{kc.ubid}"

        expect(page.title).to eq("Ubicloud - #{kc.name}")
        expect(page).to have_content kc.name
      end

      it "does not show delete option without permissions" do
        kc
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        visit "#{project.path}#{kc.path}"

        expect(page.title).to eq("Ubicloud - #{kc.name}")
        expect(page).to have_content kc.name
        expect(page).to have_content kc.ubid
        expect(page).to have_content kc.display_location

        expect(page).to have_no_content "Danger Zone"
      end

      it "raises forbidden when does not have permissions" do
        visit "#{project_wo_permissions.path}#{kc_no_perm.path}"
        expect(page.title).to eq("Ubicloud - Forbidden")
        expect(page.status_code).to eq(403)
        expect(page).to have_content "Forbidden"
      end

      it "raises not found when kubernetes cluster does not exist" do
        visit "#{project.path}/location/eu-central-h1/kubernetes-cluster/blabla"

        expect(page.title).to eq("Ubicloud - ResourceNotFound")
        expect(page.status_code).to eq(404)
        expect(page).to have_content "ResourceNotFound"
      end
    end

    describe "kubeconfig" do
      before do
        kc
      end

      it "returns kubeconfig content for authorized users" do
        kc.update(kubeconfig: "kubeconfig content")

        visit "#{project.path}#{kc.path}/kubeconfig"

        expect(page.response_headers["Content-Type"]).to eq("text/yaml")
        expect(page.response_headers["Content-Disposition"]).to include("attachment; filename=\"#{kc.name}-kubeconfig.yaml\"")
        expect(page.body).to eq("kubeconfig content")
      end

      it "shows error page if the kubeconfig has not been populated yet" do
        kc.update(kubeconfig: nil)

        visit "#{project.path}#{kc.path}/kubeconfig"

        expect(page.status_code).to eq(422)
        expect(page.response_headers["Content-Type"]).to include("text/html")
        expect(page.response_headers["Content-Disposition"]).to be_nil
        expect(page.title).to eq "Ubicloud - myk8s"
        expect(page).to have_flash_error("Cluster is not ready, kubeconfig is not available yet")
      end

      it "raises forbidden error when user does not have permission" do
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        visit "#{project.path}#{kc.path}/kubeconfig"
        expect(page.status_code).to eq(403)
        expect(page).to have_content("Forbidden")
      end

      it "raises not found when Kubernetes cluster does not exist" do
        visit "#{project.path}/kubernetes-cluster/_nonexistent/kubeconfig"

        expect(page.status_code).to eq(404)
        expect(page).to have_content("ResourceNotFound")
      end

      it "returns proper content headers and content" do
        kc.update(kubeconfig: "mocked kubeconfig content")

        visit "#{project.path}#{kc.path}/kubeconfig"
        expect(page.response_headers["Content-Type"]).to eq("text/yaml")
        expect(page.response_headers["Content-Disposition"]).to include("attachment; filename=\"#{kc.name}-kubeconfig.yaml\"")
        expect(page.body).to eq("mocked kubeconfig content")
      end

      it "does not allow unauthorized access" do
        AccessControlEntry.dataset.destroy
        visit "#{project.path}#{kc.path}/kubeconfig"

        expect(page.status_code).to eq(403)
        expect(page).to have_content("Forbidden")
      end
    end

    describe "rename" do
      it "can rename kubernetes cluster" do
        old_name = kc.name
        visit "#{project.path}#{kc.path}/settings"
        fill_in "name", with: "new-name%"
        click_button "Rename"
        expect(page).to have_flash_error("Validation failed for following fields: name")
        expect(page).to have_content("Kubernetes cluster name must only contain lowercase letters, numbers, and hyphens and have max length 40.")
        expect(kc.reload.name).to eq old_name

        fill_in "name", with: "new-name"
        click_button "Rename"
        expect(page).to have_flash_notice("Name updated")
        expect(kc.reload.name).to eq "new-name"
        expect(page).to have_content("new-name")
      end

      it "does not show rename option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        visit "#{project_wo_permissions.path}#{kc_no_perm.path}/settings"
        expect(page).to have_no_content("Rename")
      end
    end

    describe "resize" do
      it "can resize a nodepool from its settings page" do
        kn = kc.nodepools.first
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")
        visit "#{project.path}#{kn.path}/settings"
        expect(kn.reload.node_count).not_to eq(4)
        find('select#node_count option[value="4"]:not([disabled])').select_option
        click_button "Resize"

        expect(page).to have_flash_notice("myk8s node pool kn will be resized")
        expect(page).to have_current_path("#{project.path}#{kn.path}/settings")
        expect(kn.reload.node_count).to eq(4)
      end

      it "cannot resize a nodepool if project has hit spending cutoff" do
        kn = kc.nodepools.first
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")
        node_count = kn.node_count
        visit "#{project.path}#{kn.path}/settings"
        cutoff_project(project)
        find('select#node_count option[value="4"]:not([disabled])').select_option
        click_button "Resize"

        expect_cutoff_redirect(project)
        expect(kn.reload.node_count).to eq(node_count)
      end

      it "shows a message instead of the resize form while the nodepool is busy" do
        visit "#{project.path}#{kc.nodepools.first.path}/settings"

        expect(page).to have_content("The nodepool is not ready to be resized. Please wait for ongoing operations to complete.")
        expect(page).to have_no_button("Resize")
      end

      it "does not show resize option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        visit "#{project_wo_permissions.path}#{kc_no_perm.nodepools.first.path}/settings"
        expect(page).to have_no_content("Resize")
      end
    end

    describe "charts" do
      it "shows a chart for every kubernetes metric once the cluster is running" do
        kc.strand.update(label: "wait")
        kc.update(kubeconfig: "stored")

        visit "#{project.path}#{kc.path}/charts"

        expect(page.title).to eq "Ubicloud - #{kc.name}"
        Metrics::KUBERNETES_METRICS.each_value do |metric|
          expect(page).to have_content metric.name
        end
      end

      it "offers a node filter listing the control plane and worker nodes" do
        kc.strand.update(label: "wait")
        kc.update(kubeconfig: "stored")
        Prog::Kubernetes::KubernetesNodeNexus.assemble(kc.project_id, sshable_unix_user: "ubi", name: "cp1", location_id: kc.location_id, size: "standard-2", storage_volumes: [{encrypted: true, size_gib: 40}], boot_image: "kubernetes-#{kc.version.tr(".", "_")}", enable_ip4: true, kubernetes_cluster_id: kc.id)
        assemble_worker_node(kc, "worker1")

        visit "#{project.path}#{kc.path}/charts"

        options = find_by_id("node-filter").all("option").map(&:value)
        expect(options).to eq ["all", "cp1", "worker1"]
      end

      it "tells the user metrics are unavailable while the cluster is creating" do
        visit "#{project.path}#{kc.path}/charts"

        expect(page).to have_content "No metrics available"
      end

      it "tells the user a BYOH site without a metrics store has no metrics" do
        kc.strand.update(label: "wait")
        kc.update(location_id: Location.create(name: "byoh-1", display_name: "byoh-1", ui_name: "byoh-1", visible: true, provider: HostProvider::GENERIC_PROVIDER_NAME,
          byoh_network: {}, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true})).id)
        visit "#{project.path}#{kc.path}/charts"

        expect(page).to have_content "Metrics are not available on this site"
        expect(page).to have_no_css "#metrics-container"
      end
    end

    describe "nodepools" do
      it "lists nodepools with a link to their overview page" do
        kn = kc.nodepools.first
        visit "#{project.path}#{kc.path}/nodepools"

        within("#nodepool-#{kn.ubid}") do
          expect(page).to have_content(kn.target_node_size)
          expect(page).to have_content(kn.version)
          click_link kn.name
        end

        expect(page).to have_current_path("#{project.path}#{kn.path}/overview")
        expect(page).to have_link(kc.name, href: "#{project.path}#{kc.path}/overview")
        expect(page).to have_link("Nodepools", href: "#{project.path}#{kc.path}/nodepools")
        expect(page).to have_content(kn.ubid)
        expect(page).to have_content(kn.node_count)
        expect(page).to have_content(kn.target_node_size)
        expect(page).to have_content(kn.version)
        expect(page).to have_css(".auto-refresh", visible: :all)

        kn.strand.update(label: "wait")
        page.refresh
        expect(page).to have_content(kn.ubid)
        expect(page).to have_no_css(".auto-refresh", visible: :all)
      end

      it "can rename a nodepool" do
        kn = kc.nodepools.first
        visit "#{project.path}#{kn.path}/settings"
        fill_in "name", with: "kn-renamed"
        click_button "Rename"

        expect(page).to have_flash_notice("Name updated")
        expect(kn.reload.name).to eq("kn-renamed")
      end

      it "shows an error when renaming to an existing nodepool name" do
        kn = kc.nodepools.first
        Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "kn2", node_count: 1, kubernetes_cluster_id: kc.id)
        visit "#{project.path}#{kn.path}/settings"
        fill_in "name", with: "kn2"
        click_button "Rename"

        expect(page).to have_content("kubernetes_cluster_id and name is already taken")
        expect(kn.reload.name).to eq("kn")
      end

      it "can delete a nodepool" do
        kn2 = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "kn2", node_count: 1, kubernetes_cluster_id: kc.id).subject
        visit "#{project.path}#{kn2.path}/settings"

        within("#kn-delete-#{kn2.ubid}") do
          click_button "Delete"
        end

        expect(page).to have_flash_notice("kn2 nodepool is scheduled for deletion")
        expect(page).to have_current_path("#{project.path}#{kc.path}/nodepools")
        expect(kn2.destroy_set?).to be true
      end

      it "does not show the deletion section for the last nodepool" do
        kn = kc.nodepools.first
        visit "#{project.path}#{kn.path}/settings"

        expect(page).to have_no_content("Danger Zone")
        expect(page).to have_no_button("Delete")
      end

      it "can create a nodepool from the nodepools page" do
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")
        visit "#{project.path}#{kc.path}/nodepools"

        fill_in "name", with: "kn2"
        find('select#node_count option[value="3"]:not([disabled])').select_option
        click_button "Create"

        expect(page).to have_flash_notice("'kn2' nodepool will be added to the cluster")
        kn2 = kc.nodepools_dataset.first(name: "kn2")
        expect(page).to have_current_path("#{project.path}#{kn2.path}/overview")
        expect(kn2.node_count).to eq(3)
        expect(kn2.target_node_size).to eq("standard-2")
        expect(kn2.start_bootstrapping_set?).to be true
      end

      it "shows an error when creating a nodepool with a taken name" do
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")
        visit "#{project.path}#{kc.path}/nodepools"

        fill_in "name", with: "kn"
        find('select#node_count option[value="1"]:not([disabled])').select_option
        click_button "Create"

        expect(page).to have_content("A nodepool with the name \"kn\" already exists in this cluster")
        expect(kc.nodepools_dataset.count).to eq(1)
      end

      it "shows a message instead of the create form while the cluster is busy" do
        visit "#{project.path}#{kc.path}/nodepools"

        expect(page).to have_content("The cluster is not ready to add a nodepool. Please wait for ongoing operations to complete.")
        expect(page).to have_no_button("Create")
      end

      it "does not show the create nodepool form without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        visit "#{project_wo_permissions.path}#{kc_no_perm.path}/nodepools"

        expect(page).to have_content(kc_no_perm.nodepools.first.name)
        expect(page).to have_no_button("Create")
      end

      it "can upgrade a nodepool from its settings page" do
        kn = kc.nodepools.first
        kn.update(version: Option.kubernetes_versions[1])
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kn.path}/settings"
        expect(page).to have_content "can be upgraded to version"
        click_button "Upgrade"

        expect(page).to have_flash_notice("myk8s node pool kn will be upgraded to #{Option.kubernetes_versions[0]}")
        expect(page).to have_current_path("#{project.path}#{kn.path}/settings")
        expect(page).to have_content "is currently in progress"
        expect(kn.reload.version).to eq(Option.kubernetes_versions[0])
        expect(kn.upgrade_requested_set?).to be true
        expect(kc.upgrade_nodepools_set?).to be true
      end

      it "shows upgrading in progress while the nodepool strand is upgrading" do
        kn = kc.nodepools.first
        kn.strand.update(label: "upgrade")

        visit "#{project.path}#{kn.path}/settings"
        expect(page).to have_content "is currently in progress"
      end

      it "shows not ready when an upgrade is available but the cluster is busy" do
        kn = kc.nodepools.first
        kn.update(version: Option.kubernetes_versions[1])
        kc.strand.update(label: "upgrade")
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kn.path}/settings"
        expect(page).to have_content "Nodepool is not ready for upgrade"
        expect(page).to have_no_button "Upgrade"
      end

      it "shows up to date when the nodepool matches the cluster version" do
        kn = kc.nodepools.first
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kn.path}/settings"
        expect(page).to have_content "Your nodepool is up to date on version"
        expect(page).to have_content kn.version
      end

      it "points to the control plane upgrade when the nodepool matches a cluster that can be upgraded" do
        kn = kc.nodepools.first
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kn.update(version: Option.selectable_kubernetes_versions[1])
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kn.path}/settings"
        expect(page).to have_content "A newer kubernetes version becomes available for the nodepool once the control plane is upgraded."
        expect(page).to have_no_button "Upgrade"
      end
    end

    describe "retire node" do
      it "can retire a worker node from the nodepool nodes tab" do
        node = assemble_worker_node(kc, "node1")
        kn = kc.nodepools.first
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kn.path}/nodes"
        expect(page).to have_content("node1")

        click_button "Retire"

        expect(page).to have_flash_notice("Node node1 is scheduled to be retired")
        expect(page).to have_current_path("#{project.path}#{kn.path}/nodes")
        expect(node.retire_set?(cached: false)).to be true
        expect(kn.reload.node_count).to eq(1)
      end

      it "does not show a retire button until the nodepool finishes bootstrapping" do
        assemble_worker_node(kc, "node1")

        visit "#{project.path}#{kc.nodepools.first.path}/nodes"
        expect(page).to have_content("node1")
        expect(page).to have_no_button("Retire")
      end

      it "does not show a retire button when the nodepool has a single node" do
        kc.nodepools.first.update(node_count: 1)
        assemble_worker_node(kc, "node1")
        kc.nodepools.first.strand.update(label: "wait")

        visit "#{project.path}#{kc.nodepools.first.path}/nodes"
        expect(page).to have_content("node1")
        expect(page).to have_no_button("Retire")
      end

      it "shows the retiring state for a node that is already retiring" do
        assemble_worker_node(kc, "node1").update(state: "draining")

        visit "#{project.path}#{kc.nodepools.first.path}/nodes"
        expect(page).to have_content("Retiring...")
        expect(page).to have_no_button("Retire")
      end

      it "does not show retire option without permissions" do
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        assemble_worker_node(kc_no_perm, "node1")

        visit "#{project_wo_permissions.path}#{kc_no_perm.nodepools.first.path}/nodes"
        expect(page).to have_content("node1")
        expect(page).to have_no_button("Retire")
      end
    end

    describe "upgrade" do
      it "shows upgrade button when upgrade is available and cluster is ready" do
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "Upgrade Control Plane"
        expect(page).to have_content "can be upgraded to version"
        expect(page).to have_content Option.selectable_kubernetes_versions.first
        expect(page).to have_button "Upgrade"
      end

      it "shows upgrading in progress when cluster strand is upgrading" do
        kc.strand.update(label: "upgrade")
        kc.nodepools.first.strand.update(label: "wait")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "Upgrade Control Plane"
        expect(page).to have_content "is currently in progress"
      end

      it "shows upgrading in progress when nodepools are being upgraded" do
        kc.strand.update(label: "wait")
        kc.incr_upgrade_nodepools
        kc.nodepools.first.strand.update(label: "wait_upgrade")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "is currently in progress"
      end

      it "shows a nodepool skew warning when a nodepool is more than two minor versions behind" do
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kn = kc.nodepools.first
        kn.update(version: "v1.#{Option.kubernetes_minor_version(kc.version) - 3}")
        kc.strand.update(label: "wait")
        kn.strand.update(label: "wait")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "all nodepools must be upgraded to within two minor versions of the cluster first"
        expect(page).to have_no_button "Upgrade"
      end

      it "shows not ready when upgrade is available but strands are busy" do
        kc.update(version: Option.selectable_kubernetes_versions.last)
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "bootstrap_worker_nodes")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "Cluster is not ready for upgrade"
        expect(page).to have_no_button "Upgrade"
      end

      it "shows up to date when no upgrade is available" do
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")

        visit "#{project.path}#{kc.path}/settings"
        expect(page).to have_content "Your cluster is up to date on version"
        expect(page).to have_content Option.selectable_kubernetes_versions.first
      end

      it "can upgrade kubernetes cluster" do
        kc.update(version: Option.selectable_kubernetes_versions[1])
        kc.strand.update(label: "wait")
        kc.nodepools.first.strand.update(label: "wait")

        visit "#{project.path}#{kc.path}/settings"
        click_button "Upgrade"

        expect(page).to have_flash_notice("myk8s will be upgraded to #{Option.selectable_kubernetes_versions.first}")
        expect(kc.reload.version).to eq Option.selectable_kubernetes_versions.first
        expect(kc.upgrade_set?).to be true
      end
    end

    describe "networking" do
      let(:kc_ps) { kc.private_subnet }

      let(:pg_subnet) {
        Prog::Vnet::SubnetNexus.assemble(project.id, name: "pg-subnet", location_id: Location::HETZNER_FSN1_ID).subject
      }

      let(:pg) {
        resource = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
        resource.update(private_subnet_id: pg_subnet.id)
        resource.reload
      }

      before do
        kc
      end

      it "can navigate to networking page via tab" do
        visit "#{project.path}#{kc.path}"
        within("#kubernetes-cluster-submenu") { click_link "Networking" }
        expect(page.title).to eq("Ubicloud - #{kc.name}")
        expect(page).to have_content kc_ps.name
      end

      it "shows private subnet with networking link when user has PrivateSubnet:view" do
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_link(kc_ps.name, href: "#{project.path}#{kc_ps.path}/networking")
      end

      it "shows private subnet without link when user lacks PrivateSubnet:view" do
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content kc_ps.name
        expect(page).to have_no_link(kc_ps.name)
      end

      it "shows attached firewall with networking link when user has Firewall:view" do
        fw = Firewall.create(name: "kc-fw", description: "kc firewall", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)
        fw.associate_with_private_subnet(kc_ps)

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_link(fw.name, href: "#{project.path}#{fw.path}/networking")
      end

      it "shows attached firewall without link when user lacks Firewall:view" do
        fw = Firewall.create(name: "kc-fw", description: "kc firewall", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)
        fw.associate_with_private_subnet(kc_ps)

        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content fw.name
        expect(page).to have_no_link(fw.name)
      end

      it "shows no firewall section content when no firewalls attached" do
        kc.private_subnet.remove_all_firewalls
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content "No firewall attached"
      end

      it "does not show postgres section when no postgres databases exist" do
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_no_content "PostgreSQL Databases"
      end

      it "shows postgres databases when user has Postgres:view" do
        pg
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content "PostgreSQL Databases"
        expect(page).to have_content pg.name
        expect(page).to have_content "Not connected"
      end

      it "does not show postgres databases when user lacks Postgres:view" do
        pg
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_no_content "PostgreSQL Databases"
        expect(page).to have_no_content pg.name
      end

      it "shows connect button when subnets are not connected and user has admin permissions" do
        pg
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_button("Connect")
      end

      it "does not shows connect button when all of the subnet's firewalls are connected to other subnets" do
        ps = PrivateSubnet.create(net6: "1::0", net4: "128.0.0.1", name: "mysubnet2", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)
        ps.add_firewall(pg.private_subnet.firewalls.first)
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_no_button("Connect")
      end

      it "does not shows connect button when the postgres subnet does not have a firewall" do
        pg.private_subnet.remove_all_firewalls
        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_no_button("Connect")
      end

      it "does not show connect button when user lacks PrivateSubnet:connect" do
        pg
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content pg.name
        expect(page).to have_no_button("Connect")
      end

      it "does not show connect button when user lacks Firewall:edit on postgres subnet firewalls" do
        pg
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:connect"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content pg.name
        expect(page).to have_no_button("Connect")
      end

      it "shows connect button when user has all necessary permissions" do
        pg
        AccessControlEntry.dataset.destroy
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:connect"])
        AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:edit"])

        visit "#{project.path}#{kc.path}/networking"
        expect(page).to have_content pg.name
        expect(page).to have_button("Connect")
      end

      context "when subnets are already connected" do
        before do
          @kc_connected = Prog::Kubernetes::KubernetesClusterNexus.assemble(
            name: "kc-connected",
            version: Option.kubernetes_versions.first,
            project_id: project.id,
            location_id: Location::HETZNER_FSN1_ID,
          ).subject
          pg
          @kc_connected.private_subnet.connect_subnet(pg_subnet)
        end

        it "shows Connected status with links to postgres subnet and firewalls when user has all permissions" do
          visit "#{project.path}#{@kc_connected.path}/networking"
          expect(page).to have_content pg.name
          expect(page).to have_link("Connected", href: "#{project.path}#{pg_subnet.path}/networking")

          pg_fw = pg_subnet.firewalls.first
          expect(page).to have_link(pg_fw.name, href: "#{project.path}#{pg_fw.path}/networking")
        end

        it "shows Connected status without links when user lacks PrivateSubnet:view on postgres subnet" do
          AccessControlEntry.dataset.destroy
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:view"])

          visit "#{project.path}#{@kc_connected.path}/networking"
          expect(page).to have_content pg.name
          expect(page).to have_content "Connected"
          expect(page).to have_no_link("Connected")
        end

        it "shows Connected status without firewall links when user lacks Firewall:view on postgres subnet firewalls" do
          AccessControlEntry.dataset.destroy
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:view"])

          visit "#{project.path}#{@kc_connected.path}/networking"
          expect(page).to have_content pg.name
          expect(page).to have_link("Connected", href: "#{project.path}#{pg_subnet.path}/networking")
          pg_fw = pg_subnet.firewalls.first
          expect(page).to have_no_link(pg_fw.name)
        end
      end

      context "when connecting postgres subnet" do
        before do
          @kc_connectable = Prog::Kubernetes::KubernetesClusterNexus.assemble(
            name: "kc-connectable",
            version: Option.kubernetes_versions.first,
            project_id: project.id,
            location_id: Location::HETZNER_FSN1_ID,
          ).subject
          pg
        end

        it "connects the private subnets and adds firewall rules when button is clicked" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          expect(page).to have_content pg.name
          expect(page).to have_button("Connect")

          expect(DB[:audit_log].count).to eq 0
          click_button "Connect"

          expect(page).to have_flash_notice("Connecting to #{pg.name}. Firewall rules will be updated in a few seconds.")
          expect(page).to have_current_path("#{project.path}#{@kc_connectable.path}/networking", ignore_query: true)
          expect(DB[:audit_log].count).to eq 2

          @kc_connectable.private_subnet.reload
          expect(@kc_connectable.private_subnet.connected_subnets.map(&:id)).to include pg_subnet.id

          pg_fw = pg_subnet.firewalls.first
          pg_fw.reload
          kc_cidr4 = @kc_connectable.private_subnet.net4.to_s
          kc_cidr6 = @kc_connectable.private_subnet.net6.to_s
          rule_summaries = pg_fw.firewall_rules.map { |r| [r.cidr.to_s, r.display_port_range] }
          expect(rule_summaries).to include([kc_cidr4, "5432"])
          expect(rule_summaries).to include([kc_cidr4, "6432"])
          expect(rule_summaries).to include([kc_cidr6, "5432"])
          expect(rule_summaries).to include([kc_cidr6, "6432"])

          # Check that connection works even if some firewall rules already exist
          path = page.current_path
          click_link "Connected"
          click_button "Disconnect"
          expect(DB[:audit_log].count).to eq 3
          visit path
          click_button "Connect"
          expect(page).to have_flash_notice("Connecting to #{pg.name}. Firewall rules will be updated in a few seconds.")
          expect(DB[:audit_log].count).to eq 4
        end

        it "shows error if firewall used is associated with more than one subnet" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          ps = PrivateSubnet.create(net6: "1::0", net4: "128.0.0.1", name: "mysubnet2", location_id: Location::HETZNER_FSN1_ID, project_id: project.id)
          ps.add_firewall(pg.private_subnet.firewalls.first)
          click_button "Connect"
          expect(page).to have_flash_error("Unable to connect to #{pg.name} as the requested firewall is used by other subnets.")
        end

        it "returns forbidden when user lacks KubernetesCluster:view" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          AccessControlEntry.dataset.destroy
          click_button "Connect"
          expect(page.status_code).to eq(403)
          expect(page).to have_no_button("Connect")
        end

        it "returns forbidden when user lacks Postgres:view" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          AccessControlEntry.dataset.destroy
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:connect"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:edit"])
          click_button "Connect"
          expect(page.status_code).to eq(403)
          expect(page).to have_no_button("Connect")
        end

        it "returns forbidden when user lacks PrivateSubnet:connect" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          AccessControlEntry.dataset.destroy
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Firewall:edit"])
          click_button "Connect"
          expect(page.status_code).to eq(403)
          expect(page).to have_no_button("Connect")
        end

        it "returns forbidden when user lacks Firewall:edit on postgres subnet firewalls" do
          visit "#{project.path}#{@kc_connectable.path}/networking"
          AccessControlEntry.dataset.destroy
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["Postgres:view"])
          AccessControlEntry.create(project_id: project.id, subject_id: user.id, action_id: ActionType::NAME_MAP["PrivateSubnet:connect"])
          click_button "Connect"
          expect(page.status_code).to eq(403)
          expect(page).to have_no_button("Connect")
        end
      end
    end

    describe "delete" do
      it "can delete kubernetes cluster" do
        visit "#{project.path}#{kc.path}"
        within("#kubernetes-cluster-submenu") { click_link "Settings" }

        within("#kc-delete-#{kc.ubid}") do
          click_button "Delete"
        end
        expect(page).to have_flash_notice("Kubernetes cluster scheduled for deletion.")

        expect(kc.destroy_set?).to be true
      end

      it "can not delete kubernetes cluster when does not have permissions" do
        # Give permission to view, so we can see the detail page
        AccessControlEntry.create(project_id: project_wo_permissions.id, subject_id: user.id, action_id: ActionType::NAME_MAP["KubernetesCluster:view"])

        visit "#{project_wo_permissions.path}#{kc_no_perm.path}/settings"
        expect(page.title).to eq "Ubicloud - not-my-k8s"

        expect { find ".delete-btn" }.to raise_error Capybara::ElementNotFound
      end
    end
  end
end
