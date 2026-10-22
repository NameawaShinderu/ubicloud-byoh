# frozen_string_literal: true

require_relative "../spec_helper"
require "open3"
require "tmpdir"

# The Kubernetes real-run script, scripts/byoh/test/real/k8s-e2e.sh (the
# Kubernetes plan's WP13), runs only against a real site on AWS, so these
# checks guard what can drift without running it. Its flow is run against
# a fake world by scripts/byoh/test/k8s-e2e-stubs.sh.
RSpec.describe "scripts/byoh/test/real/k8s-e2e.sh" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../..", __dir__) }
  let(:path) { File.join(root, "scripts/byoh/test/real/k8s-e2e.sh") }
  let(:script) { File.read(path) }
  let(:gate) { File.read(File.join(root, "lib/byoh_gate_checks.rb")) }
  let(:phases) { script[/^PHASES=\(([^)]*)\)$/m, 1].split }

  it "runs its phases in the order the plan gives" do
    expect(phases).to eq %w[preflight k8s-enable location create wait-running kubeconfig show nodes-ready deploy service-lb pvc upgrade scale
      etcd-snapshot billing destroy teardown]
  end

  it "has a function for every phase, and lists each in its header" do
    phases.each do |phase|
      expect(script).to include("\nphase_#{phase.tr("-", "_")}() {\n")
      expect(script).to match(/^#   #{Regexp.escape(phase)} /)
    end
  end

  it "lists the same phases in the AWS run's README" do
    readme = File.read(File.join(root, "scripts/byoh/test/aws-e2e/README.md"))
    listed = readme[/Phases of `k8s-e2e\.sh`, in order:(.*?)\. The report/m, 1]
    expect(listed.scan(/`([a-z0-9-]+)`/).flatten).to eq phases
  end

  it "names only the m2-checks commands that exist" do
    commands = script.scan(/\bchecks ([a-z0-9-]+) ["-]/).flatten.uniq
    expect(commands).to contain_exactly("k8s-site", "k8s-cluster")
    expect(commands - ByohGateChecks::COMMANDS).to eq []
  end

  it "reads only keys that m2-checks prints" do
    keys = script.scan(/\bkv (\w+)/).flatten.uniq - %w[KEY]
    expect(keys).to include("display_state", "api_server_url", "services_endpoints", "pinned", "held", "leftover_lbs", "node_vm_billing_open")
    keys.each { expect(gate).to match(/^ +#{it}: /) }
  end

  it "parses the line formats m2-checks prints" do
    # rubocop:disable Lint/InterpolationCheck -- the Ruby source text itself
    expect(gate).to include('"node=#{fields.map { it || "-" }.join(" ")}"')
    expect(gate).to include("node.ubid, roles.fetch(node.kubernetes_nodepool_id, \"cp\"), node.state, vm.ubid, vm.display_state, vm.vm_host&.ubid, vm.ip4&.to_s, vm.public_ip4&.to_s")
    expect(gate).to include('"nodepool=#{np.ubid} #{np.name} #{np.node_count} #{np.version} #{np.strand.label}"')
    expect(gate).to include('"host=#{host.ubid} #{host.allocation_state} #{host.virt_tier} #{cores || "-"} #{hugepages} #{free_ip4}"')
    expect(gate).to include('"version=#{minor} #{ByohK8sPins::PINS[minor]["kubernetes_version"]} #{pinned.include?(candidate) ? candidate : "-"}"')
    # rubocop:enable Lint/InterpolationCheck
    # The kubeconfig server and the services endpoints, as the script
    # compares them with what kubectl and ubi kc show print.
    expect(script).to include("server=$(kubeconfig_field server)", 'grep -qxF "api-server-endpoint: $(kv api_server_url)"')
  end

  it "uses the nodepool name and the ubi commands the API creates and serves" do
    expect(File.read(File.join(root, "helpers/kubernetes_cluster.rb"))).to include('name: name + "-np"')
    expect(script).to include("NP_NAME=$CLUSTER-np")
    %w[create kubeconfig show upgrade upgrade-nodepool resize-nodepool].each do |command|
      expect(File).to exist(File.join(root, "cli-commands/kc/post/#{command}.rb"))
      expect(script).to include(" #{command}")
    end
    expect(script).to include('ubicli kc "$(kc_ref)" destroy -f')
  end

  it "never passes a phase whose checks it skipped, and always lists what it never covers" do
    expect(script).to include('log "== $phase: NOT RUN (UNVERIFIED)', 'log "== summary: no phase failed, but not every check ran:')
    expect(script).not_to match(/info .*NOT RUN/)
    after_summary = script[/log "== never run by this script.*\z/m]
    %w[multi-host 3-node\ control\ plane node\ failure etcd\ restore public\ endpoint upgrade].each do |item|
      expect(after_summary).to include("  #{item}:")
    end
  end

  it "has an aws-e2e k8s role with an EIP per secondary IP, and opens the data plane only on request" do
    lib = File.read(File.join(root, "scripts/byoh/test/aws-e2e/lib.sh"))
    expect(lib).to include('"k8s:m8i.4xlarge:160:yes:5:secondary:80:data:5"')
    up = File.read(File.join(root, "scripts/byoh/test/aws-e2e/up.sh"))
    opened = up.scan(/allow "\$SG_DATA" .*/)
    expect(opened.size).to eq 2
    expect(up[/^if \[\[ \$\{K8S_E2E_PUBLIC:-0\} == 1 .*?^fi$/m]).to include(opened.last)
    expect(up).to include('srcs=("$E2E_OPERATOR_CIDR")', 'srcs+=("$ctrl_pub/32")')
    expect(up).to include('write_pools "$role" "$secs" "$eips"')
    expect(script).to include("SERVICE_PORT=${K8S_E2E_SERVICE_PORT:-8080}")
    expect(up).to include("port=${K8S_E2E_SERVICE_PORT:-8080}")
  end

  it "reads m2-checks inside a phase only where a failure becomes a FAIL line" do
    expect(script.scan(/^ +(?:site_kv|cluster_kv)$/)).to eq []
    expect(script).to include("set -Eeuo pipefail", %(trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR))
    expect(script[/^on_err\(\) \{.*?^\}$/m]).to include("never_run", 'log "== $phase: FAIL (an unexpected error)')
  end

  it "undoes in teardown only what the run turned on" do
    %w[k8s_was_enabled k8s_was_on k8s_old_endpoint grant_existed].each { expect(script).to include("state_once #{it} ") }
    teardown = script[/^phase_teardown\(\) \{.*?^\}$/m]
    expect(teardown).to include("case $(state_get k8s_was_on) in", "[[ $(state_get granted) == 1 ]]", "[[ $(state_get k8s_was_enabled) != 0 ]]")
  end

  it "leaves the k8s role out of the default aws-e2e roles and checks the EIP quota first" do
    lib = File.read(File.join(root, "scripts/byoh/test/aws-e2e/lib.sh"))
    up = File.read(File.join(root, "scripts/byoh/test/aws-e2e/up.sh"))
    expect(lib).to include("OPT_IN_ROLES=(k8s)")
    expect(up).to include("mapfile -t roles < <(default_roles)", "--quota-code L-0263D0A3")
    expect(up.index("--quota-code L-0263D0A3")).to be < up.index("SG_CTRL=$(ensure_sg ctrl)")
  end

  # These run the script, which needs bash. The alpine test image has
  # none unless the run adds it, so they skip there instead of failing.
  context "when run by bash" do
    let(:bash) { ENV.fetch("PATH", "").split(":").map { File.join(it, "bash") }.find { File.executable?(it) } }

    before { skip "bash is not installed" unless bash }

    def run(env, *args)
      Open3.capture2e({"BYOH_REAL_E2E" => nil, "K8S_E2E_SITE" => nil, "K8S_E2E_PROJECT" => nil, "UBI_TOKEN" => nil, "UBI_URL" => nil}.merge(env), bash, path, *args, chdir: root)
    end

    it "refuses to do anything without BYOH_REAL_E2E=1" do
      out, status = run({}, "all")
      expect(status.exitstatus).to eq 2
      expect(out).to include("refusing: this creates and deletes Kubernetes clusters")
    end

    it "refuses unknown phases and missing settings" do
      out, status = run({"BYOH_REAL_E2E" => "1"}, "frob")
      expect([status.exitstatus, out]).to match [2, /unknown phase frob/]
      out, status = run({"BYOH_REAL_E2E" => "1"}, "preflight")
      expect([status.exitstatus, out]).to match [2, /K8S_E2E_SITE is not set/]
    end

    it "writes, in up.sh, a pools.yaml that host add reads" do
      up = File.read(File.join(root, "scripts/byoh/test/aws-e2e/up.sh"))
      function = up[/^write_pools\(\) \{\n.*?^\}\n/m]
      Dir.mktmpdir do |dir|
        out, status = Open3.capture2e(bash, "-c", "#{function}STATE_DIR=$1\nwrite_pools k8s 10.98.0.6,10.98.0.7 10.98.0.6=3.6.1.1", "_", dir)
        expect([status.exitstatus, out]).to eq [0, ""]
        document = ByohPoolDeclaration.parse_yaml(File.read(File.join(dir, "k8s-pools.yaml")))
        expect(document.ipv6_mode).to eq "ula"
        expect(document.entries.map { [it.cidr.to_s, it.delivery, it.exposure, it.external.to_h { |k, v| [k.to_s, v.to_s] }] }).to eq [
          ["10.98.0.6/32", "fabric", "nat", {"10.98.0.6" => "3.6.1.1"}],
          ["10.98.0.7/32", "fabric", "internal", {}],
        ]
        expect { ByohPoolDeclaration.validate_set!(document.entries, main_ip: "10.98.0.5", location: create_byoh_location(ula48: "fd00:1:2::/48")) }.not_to raise_error
      end
    end

    it "prints its header as help" do
      out, status = run({}, "--help")
      expect(status.exitstatus).to eq 0
      expect(out).to start_with("The BYOH Kubernetes phase 1 end to end")
      expect(out).to include("UNVERIFIED: this script has never run against a real site")
    end
  end
end
