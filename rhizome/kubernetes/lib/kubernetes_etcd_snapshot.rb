# frozen_string_literal: true

require "fileutils"
require "json"
require "openssl"
require_relative "../../common/lib/util"

# Local etcd snapshots on a BYOH control-plane node, which has no blob
# storage for EtcdBackupNexus (docs/byoh/KUBERNETES.md). An hourly timer
# runs bin/etcd-snapshot save; bin/byoh-k8s etcd-snapshot runs it over
# SSH and copies the snapshot to the control plane. Every BYOH node gets
# the timer from bin/etcd-snapshot install-timer
# (Prog::Kubernetes::ProvisionKubernetesNode), whatever image it booted.
#
# etcdctl is the one in the running etcd container, so its version is the
# one kubeadm pulled for the pinned Kubernetes version. It writes into
# /var/lib/etcd, the only host directory that container mounts read and
# write, and the snapshot then moves to DIR.
class KubernetesEtcdSnapshot
  DIR = "/var/lib/ubicloud-etcd-snapshots"
  KEEP = 24
  ETCD_DATA = "/var/lib/etcd"
  STAGING_PREFIX = "ubicloud-snapshot-"
  MANIFEST = "/etc/kubernetes/manifests/etcd.yaml"
  LOCK = "/run/ubicloud-etcd-snapshot.lock"
  PKI = "/etc/kubernetes/pki/etcd"
  NAME = /\Aetcd-snapshot-\d{8}T\d{6}Z\.db\z/

  SERVICE = "ubicloud-etcd-snapshot.service"
  TIMER = "ubicloud-etcd-snapshot.timer"
  UNIT_DIR = "/etc/systemd/system"

  # A worker node gets the units too: the condition skips the run on any
  # node without the kubeadm etcd static pod, so a node that never
  # became, or no longer is, a control-plane node takes no snapshot.
  SERVICE_UNIT = <<~UNIT
    [Unit]
    Description=Local etcd snapshot into #{DIR}
    ConditionPathExists=#{MANIFEST}

    [Service]
    Type=oneshot
    ExecStart=/home/ubi/kubernetes/bin/etcd-snapshot save
  UNIT

  TIMER_UNIT = <<~UNIT
    [Unit]
    Description=Hourly local etcd snapshot

    [Timer]
    OnCalendar=hourly
    RandomizedDelaySec=300
    Persistent=true

    [Install]
    WantedBy=timers.target
  UNIT

  def self.install_timer
    r "tee :path > /dev/null", path: File.join(UNIT_DIR, SERVICE), stdin: SERVICE_UNIT
    r "tee :path > /dev/null", path: File.join(UNIT_DIR, TIMER), stdin: TIMER_UNIT
    r "systemctl daemon-reload"
    r "systemctl enable --now :timer", timer: TIMER
  end

  def initialize(dir: DIR, etcd_data: ETCD_DATA, manifest: MANIFEST, lock: LOCK, keep: KEEP)
    @dir = dir
    @etcd_data = etcd_data
    @manifest = manifest
    @lock = lock
    @keep = keep
  end

  # Takes a snapshot, keeps the newest @keep and returns what the caller
  # needs to copy it: {"path", "sha256", "bytes"}. Runs one at a time.
  def take(now: Time.now)
    fail "#{@manifest} does not exist: this node runs no kubeadm etcd" unless File.exist?(@manifest)

    File.open(@lock, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      Dir.glob(File.join(@etcd_data, "#{STAGING_PREFIX}*")).each { |f| FileUtils.rm_f(f) }

      container = r("crictl", "ps", "--name", "etcd", "--state", "Running", "-q").split.first
      fail "no running etcd container" unless container

      stamp = now.utc.strftime("%Y%m%dT%H%M%SZ")
      staging = File.join(@etcd_data, "#{STAGING_PREFIX}#{stamp}.db")
      r "crictl", "exec", container, "etcdctl", "snapshot", "save", staging,
        "--cacert=#{PKI}/ca.crt", "--cert=#{PKI}/server.crt", "--key=#{PKI}/server.key"
      bytes = File.size?(staging)
      fail "etcdctl wrote no snapshot to #{staging}" unless bytes

      FileUtils.mkdir_p(@dir)
      File.chmod(0o700, @dir)
      path = File.join(@dir, "etcd-snapshot-#{stamp}.db")
      FileUtils.mv(staging, path)
      File.chmod(0o600, path)
      prune
      {"path" => path, "sha256" => OpenSSL::Digest::SHA256.file(path).hexdigest, "bytes" => bytes}
    end
  end

  def prune
    snapshots = Dir.children(@dir).select { |f| NAME.match?(f) }.sort
    snapshots.first([snapshots.size - @keep, 0].max).each { |f| File.delete(File.join(@dir, f)) }
  end

  # Any failure ends in one line on stderr, which bin/byoh-k8s shows the
  # operator: an uncaught error would end in backtrace lines instead, and
  # a CommandFail's message leaves out the command's own stderr.
  def run(argv)
    case argv
    when ["save"] then puts JSON.generate(take)
    when ["install-timer"] then self.class.install_timer
    else fail "usage: etcd-snapshot save|install-timer"
    end
  rescue => e
    warn "etcd-snapshot: #{error_line(e)}"
    exit 1
  end

  def error_line(e)
    return e.message unless e.is_a?(CommandFail)

    detail = e.stderr.to_s.lines.map(&:strip).reject(&:empty?).last
    message = RuntimeError.instance_method(:to_s).bind_call(e)
    detail ? "#{message}: #{detail}" : message
  end
end
