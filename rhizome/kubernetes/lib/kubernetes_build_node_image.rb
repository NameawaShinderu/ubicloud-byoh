# frozen_string_literal: true

require "json"
require "openssl"
require_relative "../../common/lib/util"

class KubernetesBuildNodeImage
  VERSION_PATTERN = /\Av\d+\.\d+\z/
  KEYRING = "/etc/apt/keyrings/kubernetes-apt-keyring.gpg"
  KEY_PATH = "/tmp/kubernetes-release.key"

  SYSCTL_CONF = <<~CONF
    net.ipv6.conf.all.forwarding=1
    net.ipv6.conf.all.proxy_ndp=1
    net.ipv4.conf.all.forwarding=1
    net.ipv4.ip_forward=1
  CONF

  NETWORKD_CONF = <<~CONF
    [Network]
    ManageForeignRoutingPolicyRules=no
    ManageForeignRoutes=no
    ManageForeignNextHops=no
  CONF

  FIRST_BOOT = "--first-boot"
  KEYS_DIR = File.expand_path("../keys", __dir__)
  APT_ARCHIVES = "/var/cache/apt/archives"
  KUBERNETES_PACKAGES = %w[kubelet kubeadm kubectl cri-tools kubernetes-cni].freeze
  KERNEL_HOLD_PATTERN = /\Alinux-(image|headers|modules|generic|virtual)/
  PACKAGE_VERSION_PATTERN = /\A[0-9][0-9A-Za-z.+~:-]*\z/
  KERNEL_PATTERN = /\A(\d+\.\d+\.\d+)-(\d+)-generic\z/

  # The default form builds upstream's node image for one minor version.
  # With --first-boot (BYOH nodes, docs/byoh/KUBERNETES.md) the pin set
  # comes on stdin (lib/byoh_k8s_pins.rb on the control plane) and the
  # install runs on a node booted from ubuntu-noble.
  def self.from_argv(argv, input)
    (argv.first == FIRST_BOOT) ? new(argv, pins: JSON.parse(input.read)) : new(argv)
  end

  def initialize(argv, pins: nil, keys_dir: KEYS_DIR, apt_archives: APT_ARCHIVES)
    if pins
      fail "expected #{FIRST_BOOT} alone, got #{argv.inspect}" unless argv == [FIRST_BOOT]
      @pins = validate_pins(pins)
      @kubernetes_version = pins["minor"]
      @keys_dir = keys_dir
      @apt_archives = apt_archives
      return
    end

    fail "expected a single argument, a kubernetes version like v1.35, got #{argv.length}" unless argv.length == 1
    fail "expected a kubernetes version like v1.35, got #{argv[0].inspect}" unless VERSION_PATTERN.match?(argv[0])

    @kubernetes_version = argv[0]
  end

  def validate_pins(pins)
    fail "pins: expected a JSON object" unless pins.is_a?(Hash)
    fail "pins: bad minor #{pins["minor"].inspect}" unless VERSION_PATTERN.match?(pins["minor"].to_s)
    fail "pins: kubernetes_version #{pins["kubernetes_version"].inspect} is not a patch of #{pins["minor"]}" unless /\A#{Regexp.escape(pins["minor"])}\.\d+\z/.match?(pins["kubernetes_version"].to_s)
    fail "pins: bad arch #{pins["arch"].inspect}" unless %w[amd64 arm64].include?(pins["arch"])
    fail "pins: bad kernel #{pins["kernel"].inspect}" unless KERNEL_PATTERN.match?(pins["kernel"].to_s)

    key = pins["key"]
    fail "pins: bad key #{key.inspect}" unless key.is_a?(Hash) && /\Av\d+\.\d+\.asc\z/.match?(key["file"].to_s) &&
      /\A\h{64}\z/.match?(key["sha256"].to_s) && /\A\h{40}\z/.match?(key["fingerprint"].to_s)

    packages = pins["packages"]
    fail "pins: packages must be an object" unless packages.is_a?(Hash)
    required = KUBERNETES_PACKAGES + ["containerd"] + kernel_packages(pins["kernel"])
    missing = required - packages.keys
    fail "pins: no pin for #{missing.join(", ")}" unless missing.empty?
    packages.each do |name, pin|
      fail "pins: #{name} needs a version and a sha256" unless pin.is_a?(Hash) && PACKAGE_VERSION_PATTERN.match?(pin["version"].to_s) && /\A\h{64}\z/.match?(pin["sha256"].to_s)
    end
    pins
  end

  def kernel_packages(kernel)
    %w[linux-image linux-modules linux-modules-extra].map { |prefix| "#{prefix}-#{kernel}" }
  end

  def repo_url
    "https://pkgs.k8s.io/core:/stable:/#{@kubernetes_version}/deb/"
  end

  def run
    return run_first_boot if @pins

    ENV["DEBIAN_FRONTEND"] = "noninteractive"

    r "tee /etc/sysctl.d/72-clover-forward-packets.conf > /dev/null", stdin: SYSCTL_CONF
    r "mkdir -p /etc/systemd/networkd.conf.d"
    r "tee /etc/systemd/networkd.conf.d/90-clover-keep-foreign.conf > /dev/null", stdin: NETWORKD_CONF

    r "apt-get update"
    r "apt-get full-upgrade -y"
    r "apt-get install -y ca-certificates curl gpg"

    r "install -m 0755 -d /etc/apt/keyrings"
    r "curl -fsSL :url -o :path", url: "#{repo_url}Release.key", path: KEY_PATH
    r "gpg --batch --yes --dearmor -o :keyring :path", keyring: KEYRING, path: KEY_PATH
    r "rm -f :path", path: KEY_PATH
    r "echo :line | tee /etc/apt/sources.list.d/kubernetes.list > /dev/null", line: "deb [signed-by=#{KEYRING}] #{repo_url} /"

    r "apt-get update"
    r "apt-get install -y containerd cri-tools kubelet kubeadm kubectl ruby-bundler"

    r "mkdir -p /etc/containerd"
    r "tee /etc/containerd/config.toml > /dev/null", stdin: r("containerd config default").gsub("SystemdCgroup = false", "SystemdCgroup = true")

    r "kubernetes/bin/install-node-exporter"
    r "kubernetes/bin/install-prometheus"

    r "apt-mark hold kubelet kubeadm kubectl"
  end

  # Upstream's recipe with every download pinned, on a running node: no
  # image capture follows, so the kernel is held and only the pinned
  # kernel is added (the node reboots into it once, see
  # Prog::Kubernetes::ProvisionKubernetesNode), the sysctls and containerd
  # take effect now, and kubeadm's images are pulled ahead.
  def run_first_boot
    ENV["DEBIAN_FRONTEND"] = "noninteractive"

    arch = r("dpkg --print-architecture").strip
    fail "this node is #{arch}, the pins are for #{@pins["arch"]}" unless arch == @pins["arch"]
    check_running_kernel

    r "tee /etc/sysctl.d/72-clover-forward-packets.conf > /dev/null", stdin: SYSCTL_CONF
    r "sysctl --system"
    # networkd reads this at its next start, which the reboot into the
    # pinned kernel brings.
    r "mkdir -p /etc/systemd/networkd.conf.d"
    r "tee /etc/systemd/networkd.conf.d/90-clover-keep-foreign.conf > /dev/null", stdin: NETWORKD_CONF

    hold_installed_kernel
    r "apt-get update"
    r "apt-get upgrade -y"
    r "apt-get install -y ca-certificates gpg"

    install_key
    r "echo :line | tee /etc/apt/sources.list.d/kubernetes.list > /dev/null", line: "deb [signed-by=#{KEYRING}] #{repo_url} /"
    r "apt-get update"

    specs = @pins["packages"].map { |name, pin| "#{name}=#{pin["version"]}" }
    r "apt-get clean"
    r "apt-get install -y --download-only :shelljoin_specs", shelljoin_specs: specs
    verify_downloads
    r "apt-get install -y :shelljoin_specs", shelljoin_specs: specs
    r "apt-mark hold :shelljoin_names", shelljoin_names: @pins["packages"].keys

    r "mkdir -p /etc/containerd"
    r "tee /etc/containerd/config.toml > /dev/null", stdin: r("containerd config default").gsub("SystemdCgroup = false", "SystemdCgroup = true")
    r "systemctl restart containerd"
    r "kubeadm config images pull --kubernetes-version :version", version: @pins["kubernetes_version"]

    r "kubernetes/bin/install-node-exporter"
    r "kubernetes/bin/install-prometheus"

    r "systemctl disable unattended-upgrades"
  end

  # The node boots the newest installed kernel, so a boot image whose
  # kernel is newer than the pin would never run the pinned one.
  def check_running_kernel
    running = r("uname -r").strip
    return unless (m = KERNEL_PATTERN.match(running))

    pinned = KERNEL_PATTERN.match(@pins["kernel"])
    if Gem::Version.new("#{m[1]}.#{m[2]}") > Gem::Version.new("#{pinned[1]}.#{pinned[2]}")
      fail "the node runs kernel #{running}, newer than the pinned #{@pins["kernel"]}; pin a newer kernel in lib/byoh_k8s_pins.rb"
    end
  end

  # apt-get upgrade then upgrades userspace only: no new kernel, so the
  # only kernel change is the pinned one.
  def hold_installed_kernel
    installed = r("dpkg-query", "-W", "-f", "${db:Status-Abbrev} ${Package}\n").lines.filter_map do |line|
      status, name = line.split
      name if status == "ii" && KERNEL_HOLD_PATTERN.match?(name)
    end
    r "apt-mark hold :shelljoin_names", shelljoin_names: installed unless installed.empty?
  end

  def install_key
    key = @pins["key"]
    path = File.join(@keys_dir, key["file"])
    actual = OpenSSL::Digest::SHA256.hexdigest(File.binread(path))
    fail "#{path} has sha256 #{actual}, the pin expects #{key["sha256"]}" unless actual == key["sha256"]

    listing = r("gpg", "--batch", "--show-keys", "--with-colons", path)
    fingerprint = listing.lines.find { |line| line.start_with?("fpr:") }&.split(":")&.fetch(9)
    fail "#{path} has fingerprint #{fingerprint.inspect}, the pin expects #{key["fingerprint"]}" unless fingerprint == key["fingerprint"]

    expires = listing.lines.find { |line| line.start_with?("pub:") }.split(":")[6].to_s
    if !expires.empty? && Integer(expires) <= Time.now.to_i
      fail "#{path} expired on #{Time.at(Integer(expires)).utc}; commit the refreshed key and its sha256 in lib/byoh_k8s_pins.rb"
    end

    r "install -m 0755 -d /etc/apt/keyrings"
    r "gpg --batch --yes --dearmor -o :keyring :path", keyring: KEYRING, path: path
  end

  # apt checks each file against the signed index; this also holds it to
  # the sha256 pinned on the control plane. A package already installed
  # at its pinned version is not downloaded again.
  def verify_downloads
    @pins["packages"].each do |name, pin|
      file = File.join(@apt_archives, "#{name}_#{pin["version"].sub(":", "%3a")}_#{@pins["arch"]}.deb")
      if File.exist?(file)
        actual = OpenSSL::Digest::SHA256.file(file).hexdigest
        fail "#{name}=#{pin["version"]} has sha256 #{actual}, the pin expects #{pin["sha256"]}" unless actual == pin["sha256"]
      elsif r("dpkg-query", "-W", "-f", "${Version}", name, expect: [0, 1]).strip != pin["version"]
        fail "#{name}=#{pin["version"]} was neither downloaded nor installed"
      end
    end
  end
end
