# frozen_string_literal: true

require "stringio"
require "tmpdir"

RSpec.describe ByohK8sAdmin do
  # Runs one command; returns its exit status, stdout and stderr.
  def cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(out:, err:).run(argv)
    [status, out.string, err.string]
  end

  def audit_rows
    DB[:byoh_operator_action].where(command: "byoh-k8s enable").order(:created_at).all
  end

  def service_project = Project.first(name: described_class::PROJECT_NAME)

  def opted_in_location(name = "byoh-k8s", **k8s)
    create_byoh_location(name:, ula48: "fd00:1:2::/48").tap do
      it.update(visible: true, byoh_kubernetes: Sequel.pg_jsonb({"enabled" => true}.merge(k8s.transform_keys(&:to_s))))
    end
  end

  # Created in hetzner-fsn1 and moved, so that the BYOH location needs
  # no pins or loaded rates.
  def byoh_cluster(location, name: "kc1")
    Prog::Kubernetes::KubernetesClusterNexus.assemble(
      name:, version: Option.selectable_kubernetes_versions.first, location_id: Location::HETZNER_FSN1_ID,
      cp_node_count: 1, project_id: Project.create(name: "customer").id, target_node_size: "standard-2",
    ).subject.tap { it.update(location_id: location.id) }
  end

  before do
    allow(Config).to receive_messages(kubernetes_service_project_id: nil, kubernetes_byoh_only: nil, monitor_resource_types: nil)
  end

  describe "#run" do
    it "prints the usage and refuses unknown commands, options and arguments" do
      expect(cli).to eq [0, described_class::USAGE, ""]
      expect(cli("--help")[0]).to eq 0
      status, _, err = cli("frobnicate")
      expect(status).to eq 1
      expect(err).to start_with "! unknown command frobnicate\nUsage:"
      expect(cli("status", "--bogus")).to eq [1, "", "! invalid option: --bogus\n"]
      expect(cli("status", "extra")).to eq [1, "", "! unexpected argument extra\n"]
      expect(cli("enable", "--format", "yaml")).to eq [1, "", "! invalid argument: --format yaml\n"]
    end
  end

  describe "enable" do
    it "creates a service project that is not billable and prints the settings" do
      status, out, err = cli("enable", "--format", "env")
      expect(status).to eq 0
      project = service_project
      expect(project.billable).to be false
      expect(out).to eq "KUBERNETES_SERVICE_PROJECT_ID='#{project.id}'\nKUBERNETES_BYOH_ONLY='true'\nMONITOR_RESOURCE_TYPES='LoadBalancerVmPort,KubernetesCluster,KubernetesNode'\n"
      expect(err).to eq "created service project #{project.ubid} (ubicloud-kubernetes-service)\n"
      expect(audit_rows.map { [it[:target_id], it[:result], it[:args].to_h] }).to eq [[project.id, "created", {"project" => project.ubid}]]
    end

    it "reuses the project an earlier run made, but not a customer's of the same name" do
      cli("enable")
      first = service_project
      Account.create(email: "user@example.com").add_project(Project.create(name: described_class::PROJECT_NAME, billable: false))
      Project.create(name: described_class::PROJECT_NAME)
      expect { expect(cli("enable")[0]).to eq 0 }.not_to change(Project, :count)
      expect(audit_rows.last[:target_id]).to eq first.id
      expect(audit_rows.last[:result]).to eq "reused"
    end

    it "refuses when two projects could be the service project" do
      2.times { Project.create(name: described_class::PROJECT_NAME, billable: false) }
      status, out, err = cli("enable")
      expect([status, out]).to eq [2, ""]
      expect(err).to start_with "! 2 projects could be the service project (pj"
      expect(audit_rows).to be_empty
    end

    it "keeps the configured project, makes it not billable and keeps the other settings" do
      project = Project.create(name: "k8s-service")
      allow(Config).to receive_messages(kubernetes_service_project_id: project.id, kubernetes_byoh_only: false, monitor_resource_types: ["KubernetesNode:metrics", " LoadBalancerVmPort", ""])
      status, out, err = cli("enable", "--format", "env")
      expect(status).to eq 0
      expect(project.reload.billable).to be false
      expect(out).to eq "KUBERNETES_SERVICE_PROJECT_ID='#{project.id}'\nKUBERNETES_BYOH_ONLY='false'\nMONITOR_RESOURCE_TYPES='KubernetesNode:metrics,LoadBalancerVmPort,KubernetesCluster,KubernetesNode'\n"
      expect(err).to eq "reused (made it not billable) service project #{project.ubid} (k8s-service)\nnote KUBERNETES_BYOH_ONLY=false is kept, so hetzner-fsn1 and leaseweb-wdc02 stay in the Kubernetes location lists\n"

      allow(Config).to receive(:kubernetes_byoh_only).and_return(true)
      expect(cli("enable", "--format", "env")[2]).to eq "reused service project #{project.ubid} (k8s-service)\n"
    end

    it "refuses a configured project that is missing or has members" do
      allow(Config).to receive(:kubernetes_service_project_id).and_return("8dc4ea56-cf1f-4d8b-8b70-37b7d3a6e5d0")
      status, _, err = cli("enable")
      expect(status).to eq 2
      expect(err).to include "KUBERNETES_SERVICE_PROJECT_ID names no project (8dc4ea56-cf1f-4d8b-8b70-37b7d3a6e5d0)"

      project = Project.create(name: "customer")
      Account.create(email: "user@example.com").add_project(project)
      allow(Config).to receive(:kubernetes_service_project_id).and_return(project.id)
      status, _, err = cli("enable")
      expect(status).to eq 2
      expect(err).to include "which has member accounts"
      expect(project.reload.billable).to be true
    end

    it "prints .env.rb lines and a text summary" do
      _, out, = cli("enable", "--format", "env-rb")
      id = service_project.id
      expect(out).to eq <<~OUT
        # Add to .env.rb (replacing a line that sets the same key), then restart puma, respirate and bin/monitor:
        ENV["KUBERNETES_SERVICE_PROJECT_ID"] ||= "#{id}"
        ENV["KUBERNETES_BYOH_ONLY"] ||= "true"
        ENV["MONITOR_RESOURCE_TYPES"] ||= "LoadBalancerVmPort,KubernetesCluster,KubernetesNode"
      OUT
      _, out, = cli("enable")
      expect(out).to eq <<~OUT
        set    KUBERNETES_SERVICE_PROJECT_ID=#{id}
        set    KUBERNETES_BYOH_ONLY=true
        set    MONITOR_RESOURCE_TYPES=LoadBalancerVmPort,KubernetesCluster,KubernetesNode
        Write these into /etc/ubicloud/env and restart the services: ubicloud-admin k8s enable does both.
      OUT
    end

    it "assigns the keys that already have a value in .env.rb, since a ||= after their line changes nothing" do
      project = Project.create(name: "k8s-service", billable: false)
      allow(Config).to receive_messages(kubernetes_service_project_id: project.id, kubernetes_byoh_only: true, monitor_resource_types: ["PostgresServer"])
      _, out, = cli("enable", "--format", "env-rb")
      expect(out).to eq <<~OUT
        # Add to .env.rb (replacing a line that sets the same key), then restart puma, respirate and bin/monitor:
        ENV["KUBERNETES_SERVICE_PROJECT_ID"] = "#{project.id}"
        ENV["KUBERNETES_BYOH_ONLY"] = "true"
        ENV["MONITOR_RESOURCE_TYPES"] = "PostgresServer,LoadBalancerVmPort,KubernetesCluster,KubernetesNode"
      OUT
    end
  end

  describe "disable" do
    it "prints the settings to remove and keeps the project" do
      project = Project.create(name: described_class::PROJECT_NAME, billable: false)
      allow(Config).to receive_messages(kubernetes_service_project_id: project.id, monitor_resource_types: ["KubernetesCluster", "KubernetesNode"])
      status, out, err = cli("disable", "--format", "env")
      expect(status).to eq 0
      expect(out).to eq "unset KUBERNETES_SERVICE_PROJECT_ID\nunset KUBERNETES_BYOH_ONLY\nunset MONITOR_RESOURCE_TYPES\n"
      expect(err).to eq "kept service project #{project.ubid} (#{project.name}); a later enable reuses it\n"
      expect(Project[project.id]).not_to be_nil
    end

    it "keeps LoadBalancerVmPort, which plain load balancers need, and the operator's metric export" do
      allow(Config).to receive(:monitor_resource_types).and_return(["LoadBalancerVmPort", "KubernetesCluster", "KubernetesNode", "KubernetesNode:metrics"])
      expect(cli("disable", "--format", "env")).to eq [0, "MONITOR_RESOURCE_TYPES='LoadBalancerVmPort,KubernetesNode:metrics'\nunset KUBERNETES_SERVICE_PROJECT_ID\nunset KUBERNETES_BYOH_ONLY\n",
        "kept LoadBalancerVmPort in MONITOR_RESOURCE_TYPES: target health of 0 load balancers; remove it yourself if none needs it\n"]
    end

    it "keeps the monitor types of other checks" do
      allow(Config).to receive(:monitor_resource_types).and_return(["KubernetesCluster", "PostgresServer"])
      expect(cli("disable", "--format", "env")).to eq [0, "MONITOR_RESOURCE_TYPES='PostgresServer'\nunset KUBERNETES_SERVICE_PROJECT_ID\nunset KUBERNETES_BYOH_ONLY\n", ""]
      _, out, = cli("disable", "--format", "env-rb")
      expect(out).to eq <<~OUT
        # Add to .env.rb (replacing a line that sets the same key), then restart puma, respirate and bin/monitor:
        ENV["MONITOR_RESOURCE_TYPES"] = "PostgresServer"
        # Remove from .env.rb, then restart puma, respirate and bin/monitor:
        ENV["KUBERNETES_SERVICE_PROJECT_ID"]
        ENV["KUBERNETES_BYOH_ONLY"]
      OUT
      allow(Config).to receive(:monitor_resource_types).and_return(nil)
      _, out, = cli("disable", "--format", "env-rb")
      expect(out).to eq <<~OUT
        # Remove from .env.rb, then restart puma, respirate and bin/monitor:
        ENV["KUBERNETES_SERVICE_PROJECT_ID"]
        ENV["KUBERNETES_BYOH_ONLY"]
        ENV["MONITOR_RESOURCE_TYPES"]
      OUT
      _, out, = cli("disable")
      expect(out).to end_with "unset  MONITOR_RESOURCE_TYPES\nWrite these into /etc/ubicloud/env and restart the services: ubicloud-admin k8s disable does both.\n"
    end

    it "refuses while a location offers Kubernetes or a cluster exists" do
      opted_in_location
      create_byoh_location(name: "byoh-off").update(byoh_kubernetes: Sequel.pg_jsonb({"enabled" => false}))
      expect(cli("disable")).to eq [2, "", "! locations byoh-k8s offer Kubernetes; turn it off first: bin/byoh-location set byoh-k8s --no-kubernetes\n"]

      allow(Config).to receive(:kubernetes_service_project_id).and_return(Project.create(name: "svc").id)
      Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "kc1", version: Option.selectable_kubernetes_versions.first, location_id: Location::HETZNER_FSN1_ID, cp_node_count: 1, project_id: Project.create(name: "c").id, target_node_size: "standard-2")
      expect(cli("disable")).to eq [2, "", "! 1 Kubernetes clusters exist; delete them first (their nodes live in the service project)\n"]
    end
  end

  describe "status" do
    it "reports a feature that is off" do
      expect(cli("status")).to eq [0, <<~OUT, ""]
        off     service project: KUBERNETES_SERVICE_PROJECT_ID is unset (ubicloud-admin k8s enable)
        info    no location offers Kubernetes (bin/byoh-location set NAME --kubernetes)
        info    0 clusters in all
      OUT
    end

    it "fails on a missing project and warns about the settings" do
      allow(Config).to receive(:kubernetes_service_project_id).and_return("8dc4ea56-cf1f-4d8b-8b70-37b7d3a6e5d0")
      status, out, = cli("status")
      expect(status).to eq 1
      expect(out.lines.first(4)).to eq [
        "fail    service project: KUBERNETES_SERVICE_PROJECT_ID names no project (8dc4ea56-cf1f-4d8b-8b70-37b7d3a6e5d0); clusters cannot be created\n",
        "warn    KUBERNETES_BYOH_ONLY is unset: hetzner-fsn1 and leaseweb-wdc02 are listed too (ubicloud-admin k8s enable sets it)\n",
        "warn    MONITOR_RESOURCE_TYPES is unset: load balancer health and the Service and kubeconfig syncs need a monitor scoped to LoadBalancerVmPort,KubernetesCluster,KubernetesNode (ubicloud-admin k8s enable)\n",
        "info    no location offers Kubernetes (bin/byoh-location set NAME --kubernetes)\n",
      ]
    end

    it "warns about a billable project with members, the location list and a partial monitor scope" do
      project = Project.create(name: "k8s-service")
      Account.create(email: "user@example.com").add_project(project)
      allow(Config).to receive_messages(kubernetes_service_project_id: project.id, kubernetes_byoh_only: false, monitor_resource_types: ["KubernetesNode:metrics"])
      status, out, = cli("status")
      expect(status).to eq 0
      expect(out.lines.first(5)).to eq [
        "ok      service project: #{project.ubid} (k8s-service), 0 VMs\n",
        "warn    service project #{project.ubid} is billable; ubicloud-admin k8s enable makes it not billable\n",
        "warn    service project #{project.ubid} has member accounts, who can change every cluster's node VMs\n",
        "warn    KUBERNETES_BYOH_ONLY=false: hetzner-fsn1 and leaseweb-wdc02 are listed too, and clusters there cannot be placed on this install\n",
        "warn    MONITOR_RESOURCE_TYPES lacks LoadBalancerVmPort, KubernetesCluster, KubernetesNode, so load balancer health or the Service and kubeconfig syncs do not run (ubicloud-admin k8s enable adds them)\n",
      ]
    end

    it "reports an enabled install with its locations and their warnings" do
      project = Project.create(name: described_class::PROJECT_NAME, billable: false)
      allow(Config).to receive_messages(kubernetes_service_project_id: project.id, kubernetes_byoh_only: true, monitor_resource_types: described_class::MONITOR_TYPES)
      opted_in_location(endpoint: "pool")
      status, out, = cli("status")
      expect(status).to eq 0
      expect(out.lines.first(4)).to eq [
        "ok      service project: #{project.ubid} (ubicloud-kubernetes-service), 0 VMs\n",
        "ok      KUBERNETES_BYOH_ONLY: only BYOH locations that offer Kubernetes are listed\n",
        "ok      MONITOR_RESOURCE_TYPES covers LoadBalancerVmPort, KubernetesCluster, KubernetesNode\n",
        "ok      location byoh-k8s: on (endpoint pool, service CIDR 10.96.0.0/12 (default), hostname suffix none (IP endpoints)), 0 clusters\n",
      ]
      expect(out).to include "warn    location byoh-k8s offers Kubernetes, but no host there has an unreserved public or nat IPv4 pool address"
      expect(out).to end_with "info    0 clusters in all\n"
    end
  end

  describe "dns" do
    let(:service) { Project.create(name: described_class::PROJECT_NAME, billable: false) }

    before { allow(Config).to receive(:kubernetes_service_project_id).and_return(service.id) }

    it "refuses a missing or malformed cluster, a bad ttl, a non-BYOH cluster and a location without suffix" do
      expect(cli("dns")).to eq [1, "", "! --cluster is required\n"]
      expect(cli("dns", "--cluster", "nope")).to eq [1, "", "! no cluster nope\n"]
      expect(cli("dns", "--cluster", KubernetesCluster.generate_ubid.to_s)[0]).to eq 1
      expect(cli("dns", "--cluster", "x", "--ttl", "5")).to eq [1, "", "! --ttl must be 30 to 86400\n"]

      kc = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "kc1", version: Option.selectable_kubernetes_versions.first, location_id: Location::HETZNER_FSN1_ID, cp_node_count: 1, project_id: Project.create(name: "c").id, target_node_size: "standard-2").subject
      status, _, err = cli("dns", "--cluster", kc.ubid)
      expect(status).to eq 2
      expect(err).to include "which is not a BYOH location"

      kc = byoh_cluster(opted_in_location)
      status, _, err = cli("dns", "--cluster", kc.ubid)
      expect(status).to eq 2
      expect(err).to include "location byoh-k8s has no Kubernetes hostname suffix"
      kc.location.update(byoh_kubernetes: nil)
      expect(cli("dns", "--cluster", kc.ubid)[2]).to include "location byoh-k8s has no Kubernetes hostname suffix"
    end

    it "prints the A records of the suffix names, from public or pool addresses" do
      location = opted_in_location(hostname_suffix: "k8s.example.com")
      host = create_byoh_vm_host(location)
      kc = byoh_cluster(location)
      np = Prog::Kubernetes::KubernetesNodepoolNexus.assemble(name: "np", node_count: 1, kubernetes_cluster_id: kc.id).subject
      suffix = kc.ubid[-5..]

      _, out, = cli("dns", "--cluster", kc.ubid)
      expect(out).to eq <<~OUT
        ; cluster #{kc.ubid} (kc1) in byoh-k8s, endpoint public
        ; no control-plane node has an address yet, so kc1-apiserver-#{suffix}.k8s.example.com has no record
        ; no worker node has an address yet, so kc1-services-#{suffix}.k8s.example.com has no record
      OUT

      cp = create_vm(project_id: service.id, name: "cp1")
      add_byoh_ipv4_to_vm(cp, host, "10.98.1.10", exposure: "nat", external_ip: "203.0.113.10")
      KubernetesNode.create(vm_id: cp.id, kubernetes_cluster_id: kc.id)
      worker = create_vm(project_id: service.id, name: "w1")
      add_byoh_ipv4_to_vm(worker, host, "10.98.1.11", exposure: "nat", external_ip: "203.0.113.11")
      KubernetesNode.create(vm_id: worker.id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np.id)
      KubernetesNode.create(vm_id: create_vm(project_id: service.id, name: "w2").id, kubernetes_cluster_id: kc.id, kubernetes_nodepool_id: np.id)

      expect(cli("dns", "--cluster", kc.ubid, "--ttl", "60")).to eq [0, <<~OUT, ""]
        ; cluster #{kc.ubid} (kc1) in byoh-k8s, endpoint public
        kc1-apiserver-#{suffix}.k8s.example.com. 60 IN A 203.0.113.10
        kc1-services-#{suffix}.k8s.example.com. 60 IN A 203.0.113.11
        *.kc1-services-#{suffix}.k8s.example.com. 60 IN A 203.0.113.11
      OUT

      location.update(byoh_kubernetes: Sequel.pg_jsonb(location.byoh_kubernetes.to_h.merge("endpoint" => "pool")))
      status, out, = cli("dns", "--cluster", kc.ubid, "--format", "json")
      expect(status).to eq 0
      expect(JSON.parse(out)).to eq(
        "cluster" => kc.ubid, "location" => "byoh-k8s", "endpoint" => "pool", "ttl" => 300,
        "records" => [
          {"name" => "kc1-apiserver-#{suffix}.k8s.example.com", "type" => "A", "data" => "10.98.1.10"},
          {"name" => "kc1-services-#{suffix}.k8s.example.com", "type" => "A", "data" => "10.98.1.11"},
          {"name" => "*.kc1-services-#{suffix}.k8s.example.com", "type" => "A", "data" => "10.98.1.11"},
        ],
      )
    end
  end

  describe "etcd-snapshot" do
    let(:service) { Project.create(name: described_class::PROJECT_NAME, billable: false) }
    let(:dir) { Dir.mktmpdir }
    let(:data) { "etcd\xffsnapshot".b }
    let(:remote) { "/var/lib/ubicloud-etcd-snapshots/etcd-snapshot-20261022T130509Z.db" }
    let(:sha) { OpenSSL::Digest::SHA256.hexdigest(data) }
    let(:sshable) { Sshable.new }
    let(:kc) { byoh_cluster(opted_in_location) }
    let(:vm) { create_vm(project_id: service.id, name: "cp1") }
    let(:pull_command) { NetSsh.command("sudo sh -c :script etcd-snapshot :path", script: described_class::PULL_SCRIPT, path: remote) }

    before { allow(Config).to receive(:kubernetes_service_project_id).and_return(service.id) }

    after { FileUtils.rm_rf(dir) }

    # The cluster with one active control-plane node whose SSH is sshable.
    def with_node
      node = KubernetesNode.create(vm_id: vm.id, kubernetes_cluster_id: kc.id, state: "active")
      allow(KubernetesCluster).to receive(:[]).with(kc.ubid).and_return(kc)
      allow(kc).to receive(:functional_nodes).and_return([node])
      allow(node).to receive(:sshable).and_return(sshable)
      node
    end

    def expect_save(output)
      expect(sshable).to receive(:_cmd).with("sudo /home/ubi/kubernetes/bin/etcd-snapshot save").and_return(output)
    end

    # The streamed copy: one channel that sends chunks, stderr and an exit
    # status (none: it never finished), as Net::SSH calls the handlers.
    def expect_pull(chunks = [data], exit_code: 0, stderr: "")
      session = instance_double(Net::SSH::Connection::Session)
      ch = instance_double(Net::SSH::Connection::Channel)
      handlers = {}
      closed = false
      expect(sshable).to receive(:connect).and_return(session)
      expect(session).to receive(:open_channel) do |&blk|
        blk.call(ch)
        ch
      end
      expect(ch).to receive(:exec).with(pull_command) { |_, &blk| blk.call(ch, true) }
      expect(ch).to receive(:on_data) { |&blk| handlers[:data] = blk }
      expect(ch).to receive(:on_extended_data) { |&blk| handlers[:err] = blk }
      expect(ch).to receive(:on_request).with("exit-status") { |&blk| handlers[:exit] = blk }
      expect(ch).to receive(:eof!)
      allow(ch).to receive(:connection).and_return(session)
      allow(ch).to receive(:active?) { !closed }
      allow(ch).to receive(:close) { closed = true }
      expect(session).to receive(:loop) do |&cond|
        chunks.each { handlers[:data].call(ch, it) }
        stderr.each_char.each_slice(4096) { handlers[:err].call(ch, 1, it.join) }
        handlers[:exit].call(ch, instance_double(Net::SSH::Buffer, read_long: exit_code)) if exit_code
        cond.call
      end
    end

    def saved(bytes: data.bytesize, sha256: sha)
      "Snapshot saved\n" + JSON.generate({"path" => remote, "sha256" => sha256, "bytes" => bytes}) + "\n"
    end

    it "refuses missing options, a bad keep, a non-BYOH cluster and a cluster without an active control-plane node" do
      expect(cli("etcd-snapshot")).to eq [1, "", "! --cluster is required\n"]
      expect(cli("etcd-snapshot", "--cluster", "x")).to eq [1, "", "! --dir is required\n"]
      expect(cli("etcd-snapshot", "--cluster", "x", "--dir", dir, "--keep", "0")).to eq [1, "", "! --keep must be 1 to 1000\n"]
      expect(cli("etcd-snapshot", "--cluster", "x", "--dir", dir)).to eq [1, "", "! no cluster x\n"]

      upstream = Prog::Kubernetes::KubernetesClusterNexus.assemble(name: "kc1", version: Option.selectable_kubernetes_versions.first, location_id: Location::HETZNER_FSN1_ID, cp_node_count: 1, project_id: Project.create(name: "c").id, target_node_size: "standard-2").subject
      status, _, err = cli("etcd-snapshot", "--cluster", upstream.ubid, "--dir", dir)
      expect(status).to eq 2
      expect(err).to include "which is not a BYOH location; its etcd backups go to blob storage"

      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [2, "", "! cluster #{kc.ubid} has no active control-plane node\n"]
    end

    it "copies a fresh snapshot with its sha256, only for the caller, and keeps the newest" do
      with_node
      cluster_dir = File.join(dir, kc.ubid)
      FileUtils.mkdir_p(cluster_dir)
      older = %w[20261022T100000Z 20261022T110000Z 20261022T120000Z].map { "etcd-snapshot-#{it}-#{vm.ubid}.db" }
      older.each do
        File.write(File.join(cluster_dir, it), "old")
        File.write(File.join(cluster_dir, "#{it}.sha256"), "x")
      end
      File.write(File.join(cluster_dir, "README"), "kept")
      expect_save(saved)
      expect_pull

      name = "etcd-snapshot-20261022T130509Z-#{vm.ubid}.db"
      path = File.join(cluster_dir, name)
      status, out, err = cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir, "--keep", "2")
      expect([status, out]).to eq [0, "#{path}\n"]
      expect(err).to eq "pulled #{data.bytesize} bytes from cp1 (#{remote}), sha256 #{sha}, removed 2 older\n"
      expect(File.binread(path)).to eq data
      expect(File.read("#{path}.sha256")).to eq "#{sha}  #{name}\n"
      expect(File.stat(path).mode & 0o777).to eq 0o600
      expect(File.stat(cluster_dir).mode & 0o777).to eq 0o700
      expect(Dir.children(cluster_dir).sort).to eq ["README", older.last, "#{older.last}.sha256", name, "#{name}.sha256"].sort
      row = DB[:byoh_operator_action].first(command: "byoh-k8s etcd-snapshot")
      expect(row[:target_id]).to eq kc.id
      expect(row[:args].to_h).to eq("node" => vm.ubid, "file" => name, "sha256" => sha, "bytes" => data.bytesize)
    end

    it "keeps 24 by default and says nothing of pruning when none was removed" do
      with_node
      expect_save(saved)
      expect_pull
      status, _, err = cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)
      expect(status).to eq 0
      expect(err).to eq "pulled #{data.bytesize} bytes from cp1 (#{remote}), sha256 #{sha}\n"
    end

    it "keeps nothing when the copy differs from what the node reported" do
      with_node
      expect_save(saved(bytes: data.bytesize + 1))
      expect_pull
      status, _, err = cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)
      expect(status).to eq 1
      expect(err).to include "has #{data.bytesize} bytes and sha256 #{sha}, the node reported #{data.bytesize + 1} and #{sha}; nothing was kept"
      expect(Dir.children(File.join(dir, kc.ubid))).to eq []

      expect_save(saved(sha256: "0" * 64))
      expect_pull
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to include "the node reported #{data.bytesize} and #{"0" * 64}"
    end

    it "refuses an unexpected or missing description" do
      with_node
      expect_save(JSON.generate({"path" => "/etc/shadow", "sha256" => sha, "bytes" => 1}))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to start_with "! cp1 printed an unexpected snapshot description: "
      expect_save(JSON.generate({"path" => remote, "sha256" => "nope", "bytes" => 1}))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to start_with "! cp1 printed an unexpected snapshot description: "
      expect_save(JSON.generate({"path" => remote, "sha256" => sha, "bytes" => "1"}))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[0]).to eq 1
      expect_save("")
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! cp1 printed no snapshot description\n"]
    end

    it "reports a failed snapshot and an unreachable node" do
      with_node
      expect(sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("save", "", "etcd-snapshot: no running etcd container\n", 1, nil))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! etcd snapshot on cp1 (#{vm.ubid}) failed: no running etcd container\n"]
      # A node with rhizome from before the one-line errors.
      old_rhizome = "/home/ubi/kubernetes/lib/kubernetes_etcd_snapshot.rb:83:in 'block in KubernetesEtcdSnapshot#take': no running etcd container (RuntimeError)\n" \
        "\tfrom /home/ubi/kubernetes/lib/kubernetes_etcd_snapshot.rb:77:in 'File.open'\n\tfrom /home/ubi/kubernetes/bin/etcd-snapshot:13:in '<main>'\n"
      expect(sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("save", "", old_rhizome, 1, nil))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! etcd snapshot on cp1 (#{vm.ubid}) failed: no running etcd container\n"]
      expect(sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("save", "", "", 1, nil))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to start_with "! etcd snapshot on cp1 (#{vm.ubid}) failed: "
      expect(sshable).to receive(:_cmd).and_raise(Net::SSH::ConnectionTimeout, "timed out")
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! cannot reach cp1 (#{vm.ubid}) over SSH: timed out\n"]
    end

    it "refuses a snapshot above --max-bytes or without room in DIR, before copying" do
      with_node
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir, "--max-bytes", "0")).to eq [1, "", "! --max-bytes must be positive\n"]
      expect_save(saved(bytes: 8 * 1024**3 + 1))
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [2, "", "! cp1 reports a #{8 * 1024**3 + 1}-byte snapshot, above the limit of #{8 * 1024**3} (--max-bytes); nothing was copied\n"]
      expect_save(saved)
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir, "--max-bytes", "5")[2]).to include "above the limit of 5 (--max-bytes)"
      expect(Dir.children(dir)).to eq []

      err = StringIO.new
      admin = described_class.new(out: StringIO.new, err:)
      expect(admin).to receive(:free_bytes).with(File.join(dir, kc.ubid)).and_return(64 * 1024**2)
      expect_save(saved)
      expect(admin.run(["etcd-snapshot", "--cluster", kc.ubid, "--dir", dir])).to eq 2
      expect(err.string).to eq "! #{dir}/#{kc.ubid} has #{64 * 1024**2} bytes free, the #{data.bytesize}-byte snapshot needs #{64 * 1024**2 + data.bytesize} with the margin; nothing was copied\n"
    end

    it "reads free space with df" do
      admin = described_class.new
      expect(admin.send(:free_bytes, dir)).to be > 0
      expect { admin.send(:free_bytes, File.join(dir, "missing")) }.to raise_error described_class::Error, "df #{dir}/missing failed"
    end

    it "stops a copy that runs past the reported size and keeps nothing" do
      with_node
      expect_save(saved)
      expect_pull([data, "more", "and more"])
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! cp1 sent more than the #{data.bytesize} bytes it reported for #{remote}; nothing was kept\n"]
      expect(Dir.children(File.join(dir, kc.ubid))).to eq []
    end

    it "streams the copy in chunks" do
      with_node
      expect_save(saved)
      expect_pull([data[0, 4], data[4..]])
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[0]).to eq 0
      expect(File.binread(File.join(dir, kc.ubid, "etcd-snapshot-20261022T130509Z-#{vm.ubid}.db"))).to eq data
    end

    it "keeps nothing when the copy fails, never finishes or loses SSH" do
      with_node
      expect_save(saved)
      expect_pull([], exit_code: 3, stderr: "#{remote} is not a regular file\n" + "x" * 5000)
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)).to eq [1, "", "! copying #{remote} from cp1 (#{vm.ubid}) failed: exit 3 #{remote} is not a regular file; nothing was kept\n"]
      expect_save(saved)
      expect_pull([data[0, 3]], exit_code: 1)
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to eq "! copying #{remote} from cp1 (#{vm.ubid}) failed: exit 1; nothing was kept\n"
      expect_save(saved)
      expect_pull([data], exit_code: nil)
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to eq "! copying #{remote} from cp1 (#{vm.ubid}) failed: no exit status within 3600 s; nothing was kept\n"
      expect_save(saved)
      expect(sshable).to receive(:connect).and_raise(Errno::ECONNRESET)
      expect(cli("etcd-snapshot", "--cluster", kc.ubid, "--dir", dir)[2]).to eq "! cannot reach cp1 (#{vm.ubid}) over SSH: Connection reset by peer\n"
      expect(Dir.children(File.join(dir, kc.ubid))).to eq []
    end
  end
end
