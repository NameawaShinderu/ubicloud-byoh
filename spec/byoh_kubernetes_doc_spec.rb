# frozen_string_literal: true

require_relative "spec_helper"

# rubocop:disable RSpec/DescribeClass
# The subject is the BYOH Kubernetes documentation: docs/byoh/KUBERNETES.md
# and the other pages that name its commands. Every command, flag, page
# tag and pinned value they give is read from the code here, so the
# docs cannot name a command that does not exist or a value that
# changed (the Kubernetes plan's WP14).
RSpec.describe "BYOH Kubernetes docs" do
  # rubocop:enable RSpec/DescribeClass

  def read(path)
    File.read(File.join(Config.root, path))
  end

  # Every inline code span and every line of a fenced block: the places
  # a command is written.
  def snippets_of(text)
    fenced = text.scan(/^```[a-z]*\n(.*?)^```/m).flatten.flat_map(&:lines)
    inline = text.gsub(/^```[a-z]*\n.*?^```/m, "").scan(/`([^`\n]+)`/).flatten
    (fenced + inline).map { it.strip.gsub("\\|", "|") }
  end

  def flags(text)
    text.scan(/(?<![\w-])--[a-z][a-z0-9-]*/)
  end

  let(:docs) do
    %w[
      docs/byoh/KUBERNETES.md docs/byoh/TROUBLESHOOTING.md docs/byoh/OPERATIONS.md docs/byoh/INSTALL.md
      docs/byoh/QUICKSTART.md docs/byoh/README.md docs/byoh/NETWORKING.md docs/byoh/ROADMAP.md CLAUDE.md
    ]
  end
  let(:doc) { read("docs/byoh/KUBERNETES.md") }
  let(:admin_script) { read("packaging/bin/ubicloud-admin") }
  let(:location_cli) { read("lib/byoh_location_cli.rb") }
  let(:snippets) { docs.flat_map { snippets_of(read(it)) } }
  # The flags of each bin/byoh-k8s command, from its usage text.
  let(:byoh_k8s_flags) do
    ByohK8sAdmin::USAGE[/Commands:\n(.*?)\n\n/m, 1].lines.to_h do |line|
      command, rest = line.strip.split(/\s+/, 2)
      [command, flags(rest.to_s)]
    end
  end

  it "names only bin/byoh-k8s commands and options that exist" do
    used = snippets.select { it.include?("bin/byoh-k8s ") }
    expect(used).not_to be_empty
    used.each do |snippet|
      command, rest = snippet.split("bin/byoh-k8s ", 2).last.split(/\s+/, 2)
      expect(byoh_k8s_flags).to have_key(command), snippet
      expect(flags(rest.to_s) - byoh_k8s_flags[command]).to eq([]), snippet
    end
  end

  it "names only ubicloud-admin k8s verbs and options that exist" do
    verbs = admin_script[/^readonly K8S_VERBS=\(([^)]*)\)$/, 1].split
    expect(verbs).to match_array(byoh_k8s_flags.keys)
    used = snippets.select { it.match?(/ubicloud-admin(?: --dev)? k8s [a-z]/) }
    expect(used.map { it[/ k8s ([a-z-]+)/, 1] }.uniq).to match_array(verbs)
    used.each do |snippet|
      verb, rest = snippet.split(" k8s ", 2).last.split(/\s+/, 2)
      expect(verbs).to include(verb), snippet
      allowed = case verb
      when "enable", "disable" then ["--no-restart"]
      when "etcd-snapshot" then byoh_k8s_flags[verb] - (snippet.include?("--dev") ? [] : ["--dir"])
      else byoh_k8s_flags[verb]
      end
      expect(flags(rest.to_s) - allowed).to eq([]), snippet
    end
    expect(admin_script).to include('usage_die "--no-restart goes with k8s enable and disable"')
    expect(admin_script).to include('usage_die "k8s etcd-snapshot writes into $STATE/etcd-snapshots; it takes no --dir"')
  end

  # The guide's own site and bin/byoh-location commands, every flag; the
  # Kubernetes flags wherever the docs use them.
  it "names only bin/byoh-location options that exist" do
    literal = location_cli.scan(/"(--(?:\[no-\])?[a-z0-9-]+)/).flatten.flat_map do |flag|
      flag.include?("[no-]") ? [flag.sub("[no-]", ""), flag.sub("[no-]", "no-")] : [flag]
    end
    dynamic = (ByohLocationCli::LIST_FLAGS.keys + ByohLocationCli::CHOICE_FLAGS.keys).map { "--#{it}" }
    known = literal + dynamic
    location_command = /(?:ubicloud-admin(?: --dev)? site|bin\/byoh-location) [a-z]/
    used = snippets_of(doc).select { it.match?(location_command) }
    expect(used).not_to be_empty
    used.each { expect(flags(it) - known - ["--dev"]).to eq([]), it }
    snippets.select { it.match?(location_command) }.each do |snippet|
      expect(flags(snippet).grep(/\A--(?:no-)?(?:kubernetes|k8s-)/) - known).to eq([]), snippet
    end

    # The Kubernetes flags the guide's table explains.
    %w[--kubernetes --no-kubernetes --k8s-endpoint --k8s-hostname-suffix --k8s-service-cidr --strict].each do |flag|
      expect(known).to include(flag)
      expect(doc).to include("`#{flag}")
    end
  end

  it "names only ubi kc commands and create options that exist" do
    used = snippets.select { it.include?("ubi kc ") }
    expect(used).not_to be_empty
    create = read("cli-commands/kc/post/create.rb")
    used.each do |snippet|
      words = snippet.split("ubi kc ", 2).last.split
      command = (words.first == "list" || words.length == 1) ? words.first : words[1]
      path = (command == "list") ? "cli-commands/kc/list.rb" : "cli-commands/kc/post/#{command}.rb"
      expect(File.exist?(File.join(Config.root, path))).to be(true), snippet
      next unless command == "create"

      snippet.scan(/(?<=\s)-[a-z](?=\s)/).each { expect(create).to include("on(\"#{it}\""), snippet }
    end
  end

  it "names only m2-checks commands and options that exist" do
    used = snippets.select { it.include?("m2-checks k8s-") }
    expect(used).not_to be_empty
    usage = ByohGateChecks::USAGE
    used.each do |snippet|
      command, rest = snippet.split("m2-checks ", 2).last.split(/\s+/, 2)
      expect(ByohGateChecks::COMMANDS).to include(command), snippet
      expect(flags(rest.to_s) - flags(usage[/^\s*#{command}\s.*$/])).to eq([]), snippet
    end
  end

  it "names the install.sh flag that runs k8s enable" do
    install = read("scripts/byoh/install.sh")
    expect(install).to include("      --kubernetes) KUBERNETES=1 ;;")
    expect(install).to match(/^step_kubernetes\(\) \{\n.*?args=\(k8s enable\)/m)
    expect(read("docs/byoh/INSTALL.md")).to include("| `--kubernetes` |")
    expect(doc).to include("`install.sh --kubernetes`")
  end

  it "names only page tags the code raises" do
    sources = Dir[File.join(Config.root, "{prog,model}/**/*.rb")].map { File.read(it) }.join
    # ByohK8sPins and the like are modules, not page tags.
    tags = docs.flat_map { read(it).scan(/\b(ByohK8s[A-Z][A-Za-z]+|Kubernetes(?:Node|Cluster)[A-Za-z]*(?:Failed|Stuck))\b/).flatten }.uniq
      .reject { Object.const_defined?(it) }
    expect(tags).to include("ByohK8sNodeInstall", "ByohK8sClusterHost")
    tags.each { expect(sources).to include("\"#{it}\"") }
  end

  it "lists the real-run script's phases in its order" do
    phases = read("scripts/byoh/test/real/k8s-e2e.sh")[/^PHASES=\(([^)]*)\)$/m, 1].split
    listed = doc[/\*\*Phases\.\*\* In order: (.*?)\.\n/, 1].split(/, (?:and )?| and /)
    expect(listed).to eq phases
    expect(doc).to include("`var/k8s-e2e/k8s-e2e-report.txt`")
  end

  it "gives the pin table as lib/byoh_k8s_pins.rb has it" do
    tools = %w[kubelet kubeadm kubectl]
    ByohK8sPins::PINS.each do |minor, set|
      packages = set["packages"]
      kube = tools.map { packages[it].first }.uniq
      expect(kube.length).to eq 1
      expect(doc).to include("| `#{minor}` | `#{set["kubernetes_version"]}` | `#{kube.first}` | `#{packages["cri-tools"].first}` | `#{packages["kubernetes-cni"].first}` |")
    end
    expect(doc.scan(/^\| `v1\.\d+` \| `v/).length).to eq ByohK8sPins::PINS.size

    noble = ByohK8sPins::NOBLE
    expect(doc).to include("containerd `#{noble["packages"]["containerd"].first}`")
    expect(doc).to include("the kernel `#{noble["kernel"]}`")
    kernel_version = noble["packages"]["linux-image-#{noble["kernel"]}"].first
    expect(noble["packages"].select { it.start_with?("linux-") }.values.map(&:first).uniq).to eq [kernel_version]
    expect(doc).to include("at `#{kernel_version}`")
    expect(doc).to include("fetched on #{ByohK8sPins::FETCHED_ON}")
  end

  it "states the signing key's fingerprint, expiry and warning windows" do
    key = ByohK8sPins::KEY
    expect(doc).to include("fingerprint `#{key["fingerprint"]}`")
    expect(doc).to include("expires on **#{key["expires"]}**")
    expect(doc).to include("The warnings start #{ByohK8sPins::KEY_WARN_DAYS} days before")
    expect(doc).to include("more than #{ByohK8sPins::ARCHIVE_WARN_DAYS} days old")
    dates = docs.flat_map { read(it).scan(/expires on \**(\d{4}-\d{2}-\d{2})/).flatten }
    expect(dates).not_to be_empty
    expect(dates).to all(eq(key["expires"]))
  end

  it "lists the digest-pinned CSI images and the tag-only metrics-server" do
    ByohK8sPins::IMAGE_DIGESTS.each_key { expect(doc).to include("`#{it}`") }
    metrics = read("rhizome/kubernetes/lib/metrics-server.yaml")[/^\s*image: (\S+)$/, 1]
    expect(ByohK8sPins::IMAGE_DIGESTS).not_to have_key(metrics)
    expect(doc).to include("`#{metrics}`")
  end

  it "states the node install's deadline and the apiserver ports" do
    provision = read("prog/kubernetes/provision_kubernetes_node.rb")
    expect(provision).to include("register_deadline(nil, 45 * 60, allow_extension: true,")
    expect(doc).to include("The node prog allows 45 minutes")
    expect(KubernetesCluster::BYOH_APISERVER_PORT).to eq 6443
    expect(doc).to include("forwards to 6443")
    expect(read("prog/kubernetes/kubernetes_cluster_nexus.rb")).to include("dst_port: 6443")
  end

  it "states what k8s enable writes and what disable keeps" do
    expect(doc).to include("`#{ByohK8sAdmin::PROJECT_NAME}`")
    expect(doc).to include("`#{ByohK8sAdmin::MONITOR_TYPES.join(",")}`")
    expect(ByohK8sAdmin::MONITOR_TYPES - ByohK8sAdmin::K8S_ONLY_MONITOR_TYPES).to eq ["LoadBalancerVmPort"]
    expect(doc).to include("the monitor types `#{ByohK8sAdmin::K8S_ONLY_MONITOR_TYPES.join("` and `")}`")
    expect(admin_script).to match(/^readonly K8S_KEY_RE='\^\(KUBERNETES_SERVICE_PROJECT_ID\|KUBERNETES_BYOH_ONLY\|MONITOR_RESOURCE_TYPES\)\$'$/)
  end

  it "states the Service network rules of the location profile" do
    ranges = ByohKubernetesProfile::SERVICE_SEARCH_RANGES.map { "`#{it}`" }
    expect(doc).to include("The search order is #{ranges[0..-2].join(", ")}, #{ranges.last}.")
    expect(ByohKubernetesProfile::SERVICE_SEARCH_RANGES.first).to eq ByohKubernetesProfile::DEFAULT_SERVICE_CIDR4
    prefixes = ByohKubernetesProfile::SERVICE_PREFIXES
    expect(doc).to include("an RFC 1918 /#{prefixes.first} to /#{prefixes.last}")
    expect(doc).to include("the node's public address (`#{ByohKubernetesProfile::ENDPOINTS.first}`, the default")
    expect(ByohKubernetesPlacement::CLUSTER_SUBNET_PREFIX).to eq 16
    expect(doc).to include("A /14 overlay holds four cluster /16s per project per site.")
  end

  it "states the etcd snapshot locations, retention and limit" do
    snapshot = read("rhizome/kubernetes/lib/kubernetes_etcd_snapshot.rb")
    expect(doc).to include("`#{snapshot[/^\s*DIR = "([^"]+)"/, 1]}`")
    expect(doc).to include("keeps the newest #{snapshot[/^\s*KEEP = (\d+)/, 1]}")
    expect(doc).to include("`#{snapshot[/^\s*TIMER = "([^"]+)"/, 1]}`")
    expect(snapshot).to include("OnCalendar=hourly")
    expect(ByohK8sAdmin::MAX_SNAPSHOT_BYTES).to eq 8 * 1024**3
    expect(doc).to include("A snapshot above 8 GiB is refused")
    expect(admin_script).to include('tool_run byoh-k8s etcd-snapshot "$@" --dir "$STATE/etcd-snapshots"')
    expect(doc).to include("`/var/lib/ubicloud/etcd-snapshots/<cluster ubid>/")
  end

  it "quotes the messages customers and operators see" do
    helper = read("helpers/kubernetes_cluster.rb")
    metrics = helper[/BYOH_KUBERNETES_METRICS_UNAVAILABLE = "([^"]+)"/, 1]
    expect(doc).to include("\"#{metrics}\"")
    placement = read("lib/byoh_kubernetes_placement.rb")
    expect(placement).to include("so \#{count} control-plane nodes give no high availability; use 1")
    expect(doc).to include("so 3 control-plane nodes give no high availability; use 1")
    expect(read("lib/validation.rb")).to include("Kubernetes clusters are not supported in this location. Available locations: ")
    expect(doc).to include("\"Kubernetes clusters are not supported in this location. Available locations: ...\"")
  end

  # Every quoted message in TROUBLESHOOTING.md §9 is read from the code:
  # the quote is cut at its placeholders ("...", N, kn..., <state>, a
  # version, a CIDR, a type/family pair) and at punctuation, and each
  # piece of 10 or more characters must appear in a source file, with
  # Ruby's escaped quotes and split literals joined. A quote after "row"
  # names another table row, not a message.
  it "quotes TROUBLESHOOTING.md's Kubernetes messages as the code writes them" do
    text = read("docs/byoh/TROUBLESHOOTING.md")
    section = text[/^## 9\. Managed Kubernetes\n.*?(?=^## |\z)/m]
    sources = Dir[File.join(Config.root, "{lib,prog,routes,helpers,model}/**/*.rb"), File.join(Config.root, "{rhizome/kubernetes,kubernetes/csi/lib}/**/*.rb")]
      .map { File.read(it) }.join.gsub(/" \\\n\s*"/, "").gsub('\"', '"')
    placeholders = %r{\b(?:kn|kc|vh|pj)\.\.\.|\.\.\.|<[^>]+>|\bN \w+|\b[NXY]\b|[\d.:a-f]*/\d+|\bv?\d[\w.-]*|\b\w+/\w+\b|[:;,()]}
    pieces = section.scan(/(row )?"((?:\\"|[^"|])+)"/).filter_map { |row, quote| quote.gsub('\"', '"') unless row }
      .flat_map { |quote| quote.split(placeholders).map { it.strip.delete_prefix("-").delete_suffix(".").strip }.select { it.length >= 10 }.map { [quote, it] } }
    expect(pieces.map(&:last)).to include("whose nodes need the kvm tier", "has no active control-plane node", "uses IP endpoints and needs no records", "has no pinned node packages in this location", "Cluster is not ready")
    pieces.each { |quote, piece| expect(sources.include?(piece)).to be(true), "#{quote.inspect}: #{piece.inspect}" }
  end

  it "gives the host's sshd MaxStartups as bootstrap_rhizome writes it" do
    value = read("prog/bootstrap_rhizome.rb")[/^MaxStartups (\S+)$/, 1]
    expect(read("prog/bootstrap_rhizome.rb")).to include("sudo tee /etc/ssh/sshd_config.d/10-clover.conf")
    [doc, read("docs/byoh/TROUBLESHOOTING.md")].each do |text|
      expect(text).to include("`#{value}`")
      expect(text).not_to include("10:30:100")
      dropins = text.scan(%r{/etc/ssh/sshd_config\.d/(\d\d-[a-z-]+\.conf)}).flatten.uniq - ["10-clover.conf"]
      expect(dropins).to eq ["05-ubicloud-maxstartups.conf"]
      expect(dropins.first).to be < "10-clover.conf"
    end
  end

  it "states when a node's billing stops" do
    callers = Dir[File.join(Config.root, "{prog,model,lib,routes}/**/*.rb")].select { File.read(it).match?(/\b(?:kubernetes_)?cluster\.incr_update_billing_records\b/) }
    expect(callers.map { it.delete_prefix("#{Config.root}/") }).to contain_exactly("prog/kubernetes/provision_kubernetes_node.rb", "prog/kubernetes/kubernetes_node_nexus.rb")
    expect(read("prog/kubernetes/kubernetes_node_nexus.rb")[/^  label def destroy\n.*?^  end\n/m]).to include("cluster.incr_update_billing_records")
    expect(doc).to include("the records are rewritten only when a node finishes provisioning or is destroyed")
  end

  it "states upstream's Kubernetes vCPU quota" do
    quota = YAML.load_file(File.join(Config.root, "config/default_quotas.yml")).find { it["resource_type"] == "KubernetesVCpu" }
    expect(doc).to include("#{quota["limited_value"]}, #{quota["new_value"]} for a new project, #{quota["verified_value"]} for a verified one")
  end
end
