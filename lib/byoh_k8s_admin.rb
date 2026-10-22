# frozen_string_literal: true

require "fileutils"
require "open3"
require "openssl"
require "optparse"

# bin/byoh-k8s: the control plane side of managed Kubernetes on a BYOH
# install (docs/byoh/KUBERNETES.md). enable creates or reuses the service
# project that owns every cluster's node VMs, load balancers and
# firewalls (KUBERNETES_SERVICE_PROJECT_ID) and prints the settings the
# services need; ubicloud-admin k8s writes them into /etc/ubicloud/env.
# status reports what a cluster still lacks, disable says whether the
# settings can go, dns prints the records of the hostname suffix mode,
# and etcd-snapshot copies a fresh etcd snapshot off a control-plane
# node.
class ByohK8sAdmin
  class Error < StandardError; end

  # A refused option or state that changed nothing; exits 2.
  class Refused < Error; end

  USAGE = <<~USAGE
    Usage: bin/byoh-k8s COMMAND [options]

    Commands:
      enable   [--format text|env|env-rb]
      status
      disable  [--format text|env|env-rb]
      dns      --cluster UBID [--format zone|json] [--ttl SECONDS]
      etcd-snapshot --cluster UBID --dir DIR [--keep N] [--max-bytes N]

    enable creates the service project ubicloud-kubernetes-service (not billable,
    no member accounts) or reuses the one KUBERNETES_SERVICE_PROJECT_ID
    names, and prints the settings web, respirate and monitor need.
    disable refuses while a cluster exists or a location offers
    Kubernetes, and prints the settings to remove; it keeps the project.
    etcd-snapshot takes a snapshot on the cluster's first active
    control-plane node and copies it to DIR/<cluster ubid>/, keeping the
    newest N (default 24); it refuses a snapshot above --max-bytes
    (default 8 GiB) or one DIR has no room for.
  USAGE

  PROJECT_NAME = "ubicloud-kubernetes-service"

  # The checks a cluster needs from bin/monitor (lib/monitor_scope.rb):
  # load balancer health, which puts node ports in and out of service,
  # and the cluster and node pulses, which sync Services and the
  # kubeconfig.
  MONITOR_TYPES = %w[LoadBalancerVmPort KubernetesCluster KubernetesNode].freeze

  # The MONITOR_TYPES disable removes. LoadBalancerVmPort stays: plain
  # load balancers need it for target health too (OPERATIONS.md §9.1).
  K8S_ONLY_MONITOR_TYPES = %w[KubernetesCluster KubernetesNode].freeze

  ENABLE_FORMATS = %w[text env env-rb].freeze
  DNS_FORMATS = %w[zone json].freeze

  def initialize(out: $stdout, err: $stderr)
    @out = out
    @err = err
  end

  # Returns the process exit status.
  def run(argv)
    argv = argv.dup
    command = argv.shift
    case command
    when "enable", "status", "disable", "dns", "etcd-snapshot"
      send(:"cmd_#{command.tr("-", "_")}", argv)
    when nil, "help", "-h", "--help"
      @out.puts USAGE
      0
    else
      raise Error, "unknown command #{command}\n#{USAGE}"
    end
  rescue Refused => e
    @err.puts "! #{e.message}"
    2
  rescue Error, OptionParser::ParseError => e
    @err.puts "! #{e.message}"
    1
  end

  private

  def parse(argv, banner)
    opts = {}
    parser = OptionParser.new do |o|
      o.banner = "Usage: bin/byoh-k8s #{banner}"
      yield o, opts
    end
    rest = parser.parse(argv)
    raise Error, "unexpected argument #{rest.first}" unless rest.empty?
    opts
  end

  def format_option(o, opts, formats, default)
    opts[:format] = default
    o.on("--format FORMAT", formats, "One of #{formats.join(", ")} (default #{default})") { opts[:format] = it }
  end

  def cmd_enable(argv)
    opts = parse(argv, "enable [--format text|env|env-rb]") { |o, h| format_option(o, h, ENABLE_FORMATS, "text") }
    project, how = DB.transaction do
      project, how = service_project!
      ByohOperatorLog.record(command: "byoh-k8s enable", target_id: project.id, args: {"project" => project.ubid}, result: how)
      [project, how]
    end
    # Each setting with whether the key already has a value.
    settings = [
      ["KUBERNETES_SERVICE_PROJECT_ID", project.id, !Config.kubernetes_service_project_id.nil?],
      ["KUBERNETES_BYOH_ONLY", Config.kubernetes_byoh_only.nil? ? "true" : Config.kubernetes_byoh_only.to_s, !Config.kubernetes_byoh_only.nil?],
      ["MONITOR_RESOURCE_TYPES", monitor_scope_with_k8s.join(","), !Config.monitor_resource_types.nil?],
    ]
    @err.puts "#{how} service project #{project.ubid} (#{project.name})"
    if Config.kubernetes_byoh_only == false
      @err.puts "note KUBERNETES_BYOH_ONLY=false is kept, so hetzner-fsn1 and leaseweb-wdc02 stay in the Kubernetes location lists"
    end
    print_settings(opts[:format], settings, [])
    0
  end

  # The service project and how it was found: the one the setting names,
  # else the only project named PROJECT_NAME that is not billable and has
  # no member account (one an earlier enable made), else a new one.
  def service_project!
    if (id = Config.kubernetes_service_project_id)
      project = Project[id] || raise(Refused, "KUBERNETES_SERVICE_PROJECT_ID names no project (#{id}); remove the setting (ubicloud-admin env unset KUBERNETES_SERVICE_PROJECT_ID) so that enable creates one")
      raise Refused, "KUBERNETES_SERVICE_PROJECT_ID names project #{project.ubid} (#{project.name}), which has member accounts; its members could change the node VMs of every cluster. Point the setting at a project of the control plane's own" if member_accounts?(project)
      if project.billable
        project.update(billable: false)
        return [project, "reused (made it not billable)"]
      end
      return [project, "reused"]
    end

    candidates = Project.where(name: PROJECT_NAME, billable: false).exclude(id: DB[:access_tag].select(:project_id)).order(:created_at).all
    if candidates.size > 1
      raise Refused, "#{candidates.size} projects could be the service project (#{candidates.map(&:ubid).join(", ")}); set KUBERNETES_SERVICE_PROJECT_ID to the one that holds the clusters' VMs"
    end
    return [candidates.first, "reused"] if candidates.first

    [Project.create(name: PROJECT_NAME, billable: false), "created"]
  end

  def member_accounts?(project)
    !DB[:access_tag].where(project_id: project.id).empty?
  end

  def monitor_scope
    (Config.monitor_resource_types || []).map(&:strip).reject(&:empty?)
  end

  # MONITOR_RESOURCE_TYPES with each of MONITOR_TYPES added that it does
  # not name plainly: "Type:metrics" turns on metric export only, not the
  # pulse checks (lib/monitor_scope.rb).
  def monitor_scope_with_k8s
    current = monitor_scope
    current + (MONITOR_TYPES - current)
  end

  # MONITOR_RESOURCE_TYPES without the plain K8S_ONLY_MONITOR_TYPES; a
  # "Type:metrics" entry is the operator's own opt-in and stays.
  def monitor_scope_without_k8s
    monitor_scope - K8S_ONLY_MONITOR_TYPES
  end

  # Prints what to set ([key, value, already set]) and to unset: as
  # KEY='value' and "unset KEY" lines (env, which ubicloud-admin applies
  # to /etc/ubicloud/env), as .env.rb lines (env-rb, the development
  # layout) or for a reader (text). A key that already has a value gets a
  # plain assignment in .env.rb, since a "||=" after the line that set it
  # would change nothing.
  def print_settings(format, set, unset)
    case format
    when "env"
      set.each { |key, value| @out.puts "#{key}='#{value}'" }
      unset.each { @out.puts "unset #{it}" }
    when "env-rb"
      unless set.empty?
        @out.puts "# Add to .env.rb (replacing a line that sets the same key), then restart puma, respirate and bin/monitor:"
        set.each { |key, value, present| @out.puts "ENV[#{key.dump}] #{present ? "=" : "||="} #{value.to_s.dump}" }
      end
      unless unset.empty?
        @out.puts "# Remove from .env.rb, then restart puma, respirate and bin/monitor:"
        unset.each { @out.puts "ENV[#{it.dump}]" }
      end
    else
      set.each { |key, value| @out.puts "set    #{key}=#{value}" }
      unset.each { @out.puts "unset  #{it}" }
      @out.puts "Write these into /etc/ubicloud/env and restart the services: ubicloud-admin k8s #{unset.empty? ? "enable" : "disable"} does both."
    end
  end

  def cmd_disable(argv)
    opts = parse(argv, "disable [--format text|env|env-rb]") { |o, h| format_option(o, h, ENABLE_FORMATS, "text") }
    clusters = KubernetesCluster.count
    raise Refused, "#{clusters} Kubernetes clusters exist; delete them first (their nodes live in the service project)" if clusters > 0

    offering = Location.exclude(byoh_kubernetes: nil).all.select(&:byoh_kubernetes?)
    unless offering.empty?
      raise Refused, "locations #{offering.map(&:name).join(", ")} offer Kubernetes; turn it off first: #{offering.map { "bin/byoh-location set #{it.name} --no-kubernetes" }.join("; ")}"
    end

    set = []
    unset = %w[KUBERNETES_SERVICE_PROJECT_ID KUBERNETES_BYOH_ONLY]
    rest = monitor_scope_without_k8s
    if rest.empty?
      unset << "MONITOR_RESOURCE_TYPES"
    else
      set << ["MONITOR_RESOURCE_TYPES", rest.join(","), true]
    end
    if rest.include?("LoadBalancerVmPort")
      @err.puts "kept LoadBalancerVmPort in MONITOR_RESOURCE_TYPES: target health of #{LoadBalancer.count} load balancers; remove it yourself if none needs it"
    end
    id = Config.kubernetes_service_project_id
    if (project = id && Project[id])
      @err.puts "kept service project #{project.ubid} (#{project.name}); a later enable reuses it"
    end
    print_settings(opts[:format], set, unset)
    0
  end

  REPORT = "%-7s %s"

  def cmd_status(argv)
    parse(argv, "status") { |_, _| }
    lines = []
    id = Config.kubernetes_service_project_id
    project = id && Project[id]
    if id.nil?
      lines << ["off", "service project: KUBERNETES_SERVICE_PROJECT_ID is unset (ubicloud-admin k8s enable)"]
    elsif project.nil?
      lines << ["fail", "service project: KUBERNETES_SERVICE_PROJECT_ID names no project (#{id}); clusters cannot be created"]
    else
      vms = Vm.where(project_id: project.id).count
      lines << ["ok", "service project: #{project.ubid} (#{project.name}), #{vms} VMs"]
      lines << ["warn", "service project #{project.ubid} is billable; ubicloud-admin k8s enable makes it not billable"] if project.billable
      lines << ["warn", "service project #{project.ubid} has member accounts, who can change every cluster's node VMs"] if member_accounts?(project)
    end

    if id
      lines << case Config.kubernetes_byoh_only
      when true then ["ok", "KUBERNETES_BYOH_ONLY: only BYOH locations that offer Kubernetes are listed"]
      when false then ["warn", "KUBERNETES_BYOH_ONLY=false: hetzner-fsn1 and leaseweb-wdc02 are listed too, and clusters there cannot be placed on this install"]
      else ["warn", "KUBERNETES_BYOH_ONLY is unset: hetzner-fsn1 and leaseweb-wdc02 are listed too (ubicloud-admin k8s enable sets it)"]
      end

      scope = Config.monitor_resource_types
      missing = MONITOR_TYPES - monitor_scope
      lines << if scope.nil?
        ["warn", "MONITOR_RESOURCE_TYPES is unset: load balancer health and the Service and kubeconfig syncs need a monitor scoped to #{MONITOR_TYPES.join(",")} (ubicloud-admin k8s enable)"]
      elsif missing.empty?
        ["ok", "MONITOR_RESOURCE_TYPES covers #{MONITOR_TYPES.join(", ")}"]
      else
        ["warn", "MONITOR_RESOURCE_TYPES lacks #{missing.join(", ")}, so load balancer health or the Service and kubeconfig syncs do not run (ubicloud-admin k8s enable adds them)"]
      end
    end

    offering = Location.exclude(byoh_kubernetes: nil).order(:name).all.select(&:byoh_kubernetes?)
    if offering.empty?
      lines << ["info", "no location offers Kubernetes (bin/byoh-location set NAME --kubernetes)"]
    else
      rates = BillingRate.load_rates(BillingRate.rate_globs)
      offering.each do |location|
        clusters = KubernetesCluster.where(location_id: location.id).count
        lines << ["ok", "location #{location.name}: #{location.byoh_kubernetes_profile.summary}, #{clusters} clusters"]
        ByohPreflightWarnings.kubernetes_warnings(location, rates).each { lines << ["warn", it] }
      end
    end
    lines << ["info", "#{KubernetesCluster.count} clusters in all"]

    lines.each { |status, text| @out.puts format(REPORT, status, text) }
    (lines.any? { it.first == "fail" }) ? 1 : 0
  end

  def cmd_dns(argv)
    opts = parse(argv, "dns --cluster UBID [--format zone|json] [--ttl SECONDS]") do |o, h|
      o.on("--cluster UBID", "KubernetesCluster ubid (kc...)") { h[:cluster] = it }
      format_option(o, h, DNS_FORMATS, "zone")
      h[:ttl] = 300
      o.on("--ttl SECONDS", Integer, "Record TTL (default 300)") { h[:ttl] = it }
    end
    key = opts[:cluster] || raise(Error, "--cluster is required")
    raise Error, "--ttl must be 30 to 86400" unless (30..86400).cover?(opts[:ttl])
    cluster = find_cluster(key)
    location = cluster.location
    raise Refused, "cluster #{cluster.ubid} is in #{location.name}, which is not a BYOH location; its records come from Ubicloud's DNS" unless location.byoh?
    profile = location.byoh_kubernetes_profile
    unless profile&.hostname_suffix
      raise Refused, "location #{location.name} has no Kubernetes hostname suffix, so cluster #{cluster.ubid} uses IP endpoints and needs no records (bin/byoh-location set #{location.name} --k8s-hostname-suffix NAME, before its first cluster)"
    end

    api = profile.apiserver_hostname(cluster)
    services = profile.services_hostname(cluster)
    cp_ips = cluster.cp_vms.filter_map { profile.client_ip4(it) }.uniq.sort
    worker_ips = cluster.nodepools.flat_map(&:vms).filter_map { profile.client_ip4(it) }.uniq.sort
    records = cp_ips.map { [api, it] } + worker_ips.flat_map { [[services, it], ["*.#{services}", it]] }

    if opts[:format] == "json"
      @out.puts JSON.generate({cluster: cluster.ubid, location: location.name, endpoint: profile.endpoint, ttl: opts[:ttl],
                               records: records.map { |name, ip| {name:, type: "A", data: ip} }})
    else
      @out.puts "; cluster #{cluster.ubid} (#{cluster.name}) in #{location.name}, endpoint #{profile.endpoint}"
      @out.puts "; no control-plane node has an address yet, so #{api} has no record" if cp_ips.empty?
      @out.puts "; no worker node has an address yet, so #{services} has no record" if worker_ips.empty?
      records.each { |name, ip| @out.puts "#{name}. #{opts[:ttl]} IN A #{ip}" }
    end
    0
  end

  def find_cluster(key)
    (KubernetesCluster[key] if key.match?(/\Akc[0-9a-z]{24}\z/)) || raise(Error, "no cluster #{key}")
  end

  # What rhizome/kubernetes/bin/etcd-snapshot save may print as the path.
  SNAPSHOT_PATH = %r{\A/var/lib/ubicloud-etcd-snapshots/etcd-snapshot-(\d{8}T\d{6}Z)\.db\z}
  SNAPSHOT_FILE = /\Aetcd-snapshot-\d{8}T\d{6}Z-vm[0-9a-z]{24}\.db\z/

  # etcd's largest backend quota: the default refusal for a bigger one.
  MAX_SNAPSHOT_BYTES = 8 * 1024**3
  # What the copy leaves free on DIR's file system beside the snapshot.
  FREE_SPACE_MARGIN = 64 * 1024**2
  COPY_TIMEOUT = 3600
  # On the node: only a regular file is sent, never a symlink or device.
  PULL_SCRIPT = 'test -f "$1" && ! test -L "$1" || { echo "$1 is not a regular file" >&2; exit 3; }; exec cat -- "$1"'

  # The node keeps its own hourly snapshots; this one is fresh, and the
  # copy outlives the node VM. The file holds every Secret of the
  # cluster, so it and its directory are only the caller's.
  #
  # The node VM is the tenant's, who may hold root on it, so nothing it
  # prints is trusted: the size it reports must be under --max-bytes and
  # fit in DIR's free space, and the copy streams to disk, hashed as it
  # comes, and stops past that size.
  def cmd_etcd_snapshot(argv)
    opts = parse(argv, "etcd-snapshot --cluster UBID --dir DIR [--keep N] [--max-bytes N]") do |o, h|
      o.on("--cluster UBID", "KubernetesCluster ubid (kc...)") { h[:cluster] = it }
      o.on("--dir DIR", "Directory for <cluster ubid>/etcd-snapshot-*.db") { h[:dir] = it }
      h[:keep] = 24
      o.on("--keep N", Integer, "Snapshots to keep for the cluster (default 24)") { h[:keep] = it }
      h[:max_bytes] = MAX_SNAPSHOT_BYTES
      o.on("--max-bytes N", Integer, "Largest snapshot to copy (default 8 GiB, etcd's largest quota)") { h[:max_bytes] = it }
    end
    key = opts[:cluster] || raise(Error, "--cluster is required")
    dir = opts[:dir] || raise(Error, "--dir is required")
    raise Error, "--keep must be 1 to 1000" unless (1..1000).cover?(opts[:keep])
    raise Error, "--max-bytes must be positive" unless opts[:max_bytes].positive?
    cluster = find_cluster(key)
    raise Refused, "cluster #{cluster.ubid} is in #{cluster.location.name}, which is not a BYOH location; its etcd backups go to blob storage" unless cluster.location.byoh?
    node = cluster.functional_nodes.first || raise(Refused, "cluster #{cluster.ubid} has no active control-plane node")
    vm = node.vm

    begin
      info = JSON.parse(node.sshable.cmd("sudo /home/ubi/kubernetes/bin/etcd-snapshot save").lines.last.to_s)
      stamp = SNAPSHOT_PATH.match(info["path"].to_s)&.[](1)
      unless stamp && /\A\h{64}\z/.match?(info["sha256"].to_s) && info["bytes"].is_a?(Integer) && info["bytes"] >= 0
        raise Error, "#{vm.name} printed an unexpected snapshot description: #{info.inspect}"
      end
    rescue Sshable::SshError => e
      raise Error, "etcd snapshot on #{vm.name} (#{vm.ubid}) failed: #{snapshot_error(e.stderr) || e.message}"
    rescue JSON::ParserError
      raise Error, "#{vm.name} printed no snapshot description"
    rescue *Sshable::SSH_CONNECTION_ERRORS => e
      raise Error, "cannot reach #{vm.name} (#{vm.ubid}) over SSH: #{e.message}"
    end
    bytes = info["bytes"]
    raise Refused, "#{vm.name} reports a #{bytes}-byte snapshot, above the limit of #{opts[:max_bytes]} (--max-bytes); nothing was copied" if bytes > opts[:max_bytes]

    cluster_dir = File.join(dir, cluster.ubid)
    FileUtils.mkdir_p(cluster_dir, mode: 0o700)
    File.chmod(0o700, cluster_dir)
    free = free_bytes(cluster_dir)
    if free < bytes + FREE_SPACE_MARGIN
      raise Refused, "#{cluster_dir} has #{free} bytes free, the #{bytes}-byte snapshot needs #{bytes + FREE_SPACE_MARGIN} with the margin; nothing was copied"
    end

    name = "etcd-snapshot-#{stamp}-#{vm.ubid}.db"
    path = File.join(cluster_dir, name)
    partial = "#{path}.partial"
    begin
      received, sha256 = File.open(partial, File::WRONLY | File::CREAT | File::TRUNC | File::BINARY, 0o600) do
        pull_snapshot(node.sshable, vm, info["path"], it, bytes)
      end
      unless received == bytes && sha256 == info["sha256"]
        raise Error, "the copy of #{info["path"]} from #{vm.name} has #{received} bytes and sha256 #{sha256}, the node reported #{bytes} and #{info["sha256"]}; nothing was kept"
      end
      File.write("#{partial}.sha256", "#{sha256}  #{name}\n", perm: 0o600)
      File.rename("#{partial}.sha256", "#{path}.sha256")
      File.rename(partial, path)
    rescue *Sshable::SSH_CONNECTION_ERRORS => e
      raise Error, "cannot reach #{vm.name} (#{vm.ubid}) over SSH: #{e.message}"
    ensure
      FileUtils.rm_f([partial, "#{partial}.sha256"])
    end

    snapshots = Dir.children(cluster_dir).select { SNAPSHOT_FILE.match?(it) }.sort
    pruned = snapshots.first([snapshots.size - opts[:keep], 0].max)
    pruned.each { |f| FileUtils.rm_f([File.join(cluster_dir, f), File.join(cluster_dir, "#{f}.sha256")]) }

    ByohOperatorLog.record(command: "byoh-k8s etcd-snapshot", target_id: cluster.id, args: {"node" => vm.ubid, "file" => name, "sha256" => sha256, "bytes" => bytes}, result: "pulled")
    @err.puts "pulled #{bytes} bytes from #{vm.name} (#{info["path"]}), sha256 #{sha256}#{", removed #{pruned.size} older" unless pruned.empty?}"
    @out.puts path
    0
  end

  # The line of a failed etcd-snapshot run that says why: its own
  # "etcd-snapshot: " line, or, from a node with older rhizome, the first
  # line of the uncaught error without Ruby's location and class.
  def snapshot_error(stderr)
    lines = stderr.lines.map(&:strip).reject { it.empty? || it.start_with?("from ") }
    return unless (line = lines.find { it.start_with?("etcd-snapshot: ") } || lines.first)

    line.delete_prefix("etcd-snapshot: ").sub(/\A\S+:\d+:in [`'][^']*': /, "").sub(/ \([A-Z]\w*(::\w+)*\)\z/, "")
  end

  def free_bytes(dir)
    out, _, status = Open3.capture3("df", "-Pk", dir)
    raise Error, "df #{dir} failed" unless status.success?

    out.lines.last.split[3].to_i * 1024
  end

  # Streams the node's file into io, at most bytes of it, and returns
  # what arrived: [byte count, sha256].
  def pull_snapshot(sshable, vm, remote, io, bytes)
    command = NetSsh.command("sudo sh -c :script etcd-snapshot :path", script: PULL_SCRIPT, path: remote)
    digest = OpenSSL::Digest.new("SHA256")
    received = 0
    stderr = +""
    exit_code = nil
    deadline = Time.now + COPY_TIMEOUT
    channel = sshable.connect.open_channel do |ch|
      ch.exec(command) do |ch2, _|
        ch2.on_data do |c, data|
          received += data.bytesize
          if received > bytes
            c.close
          else
            io.write(data)
            digest.update(data)
          end
        end
        ch2.on_extended_data { |_, _, data| stderr << data if stderr.bytesize < 4096 }
        ch2.on_request("exit-status") { |_, buf| exit_code = buf.read_long }
        ch2.eof!
      end
    end
    channel.connection.loop { channel.active? && Time.now < deadline }
    channel.close

    raise Error, "#{vm.name} sent more than the #{bytes} bytes it reported for #{remote}; nothing was kept" if received > bytes
    unless exit_code&.zero?
      detail = exit_code ? "exit #{exit_code} #{stderr.strip.lines.first.to_s.strip}".strip : "no exit status within #{COPY_TIMEOUT} s"
      raise Error, "copying #{remote} from #{vm.name} (#{vm.ubid}) failed: #{detail}; nothing was kept"
    end
    [received, digest.hexdigest]
  end
end
