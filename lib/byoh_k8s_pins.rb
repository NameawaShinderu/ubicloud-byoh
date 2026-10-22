# frozen_string_literal: true

# The pinned node install of each Kubernetes minor version that BYOH
# nodes run on first boot (docs/byoh/KUBERNETES.md). A BYOH location
# offers only the minors pinned here: without a pin a node would install
# whatever the package repositories serve that day.
#
# A BYOH node boots ubuntu-noble, which every BYOH host already holds
# with a checked sha256, and rhizome/kubernetes/bin/build-node-image
# --first-boot installs exactly these packages, after checking each .deb
# against the sha256 here. The pkgs.k8s.io signing key ships in the repo
# (rhizome/kubernetes/keys/<minor>.asc); the install checks its sha256
# and fingerprint and never fetches a key. Transitive dependencies (runc,
# conntrack, ...) come unpinned from the signed Ubuntu archive.
#
# Every value was fetched on 2026-10-22, never written from memory:
# - pkgs.k8s.io/core:/stable:/<minor>/deb/{Release,Release.gpg,Packages}
#   (Release signature checked with the key below, Packages against the
#   Release sha256), amd64 entries, the newest patch of each minor;
# - archive.ubuntu.com/ubuntu/dists/noble-updates/{InRelease,
#   main/binary-amd64/Packages.gz} (signature checked with
#   ubuntu-archive-keyring.gpg, Packages.gz against InRelease);
# - the image digests from registry.k8s.io and registry-1.docker.io
#   manifests, the sha256 computed from each manifest body.
#
# Ubuntu drops a superseded version from noble-updates, so a pinned
# containerd or kernel can disappear; the install then fails (apt finds
# no such version) and the fix is a new row here. The signing key expires
# on KEY["expires"] unless the Kubernetes project extends it; the install
# refuses an expired key, and the fix is committing the refreshed key
# file with its new sha256 (the fingerprint stays).
#
# Neither limit shows until a node install fails, so warnings (printed
# by bin/byoh-k8s status and bin/byoh-config-check) names the key from
# KEY_WARN_DAYS before it expires and the noble-updates pins once
# FETCHED_ON is older than ARCHIVE_WARN_DAYS (a kernel SRU cycle), and
# pinned? stops offering every minor once the key has expired.
#
# A set with a nil value refuses: complete? is false, so no location
# offers that minor and no node installs it.
module ByohK8sPins
  # Why no minor is offered yet, or nil once they may be. init-cluster
  # and the CNI must take the location's service network
  # (--k8s-service-cidr) first: a cluster on kubeadm's 10.96.0.0/12 would
  # make the overlap check silently wrong, for example on the AWS
  # underlay 10.98.0.0/16. spec/lib/byoh_k8s_pins_spec.rb fails if this
  # is cleared while those files still hard-code the default.
  HELD = "nodes still take kubeadm's 10.96.0.0/12, not the location's service network"

  ARCH = "amd64"

  # The day every value below was fetched.
  FETCHED_ON = "2026-10-22"
  KEY_WARN_DAYS = 30
  ARCHIVE_WARN_DAYS = 21

  # pkgs.k8s.io serves the same key file for every minor.
  KEY = {
    "sha256" => "7627818cf7bae52f9008c93e8b1f961f53dea11d40891778de216fb1b43be54d",
    "fingerprint" => "DE15B14486CD377B9E876E1A234654DA9A296436",
    "expires" => "2026-12-29",
  }.freeze

  # From noble-updates. linux-modules-extra (upstream's recipe installs
  # it) exists only for kernels still in the archive, which the
  # ubuntu-noble boot image's kernel no longer is, so nodes install this
  # kernel and reboot into it once.
  NOBLE = {
    "kernel" => "6.8.0-147-generic",
    "packages" => {
      "containerd" => ["2.2.1-0ubuntu1~24.04.3", "459a0184cc631c17eb4a625392f749fa753627b4ddba196919e0666a6206d92a"],
      "linux-image-6.8.0-147-generic" => ["6.8.0-147.147", "08432502e565a8a3b4ab13bd8b01788a0a83c9398c8a1e9350f1225991bc4fbb"],
      "linux-modules-6.8.0-147-generic" => ["6.8.0-147.147", "3b9188304d600fc35a4f4d1f99751f7ea485bb7f9e0cb87831d4ebf2d3423d9d"],
      "linux-modules-extra-6.8.0-147-generic" => ["6.8.0-147.147", "b3f16d16b54796497884b27810b0942243bdc6ef26da1ce821e948ece39a9492"],
    }.freeze,
  }.freeze

  PINS = {
    "v1.37" => {
      "kubernetes_version" => "v1.37.1",
      "packages" => {
        "kubelet" => ["1.37.1-1.1", "a0692776f7f026ff17de0ede1b97f11c657300f586cc7939766c395f64c2e6d9"],
        "kubeadm" => ["1.37.1-1.1", "b7f399d83fcb8c619927042b4dcd06ba68757fb74f9d2baabc358a0e22032f92"],
        "kubectl" => ["1.37.1-1.1", "f2a1d6e1d2adf5c5c80d3518917a28b66a423698a553c4be4d181df8ddbdde94"],
        "cri-tools" => ["1.37.0-1.1", "a8eeede0deadc3d9e8f72859732441bfc86fbe60688926ef5410f01338927b71"],
        "kubernetes-cni" => ["1.9.1-1.1", "4cd72d8cef4499d3dc410874287b40e8b4241e0772938c5820cbee37986c1d93"],
      }.freeze,
    }.freeze,
    "v1.36" => {
      "kubernetes_version" => "v1.36.5",
      "packages" => {
        "kubelet" => ["1.36.5-1.1", "dd46254567ee60672c0737a4b5392fae7f3419a876ab6885c48178501ac2fd64"],
        "kubeadm" => ["1.36.5-1.1", "bbb6899335ca6890be4c007e10c66303f68281d342f2e7345db9c03cd5175da9"],
        "kubectl" => ["1.36.5-1.1", "e633cdbcb535b0fdf8bd9aa643cfd0ad080889fddb6794d2af0bbaaf110e7956"],
        "cri-tools" => ["1.36.0-1.1", "8cff9279de7767239e11bf9c21016579a4246e04e7da0c500c7a3f8491db986a"],
        "kubernetes-cni" => ["1.9.1-1.1", "4cd72d8cef4499d3dc410874287b40e8b4241e0772938c5820cbee37986c1d93"],
      }.freeze,
    }.freeze,
  }.freeze

  # Digests of the images the CSI manifests name by tag. On BYOH
  # locations the manifests are applied with these (tag@digest). The
  # ubicsi source in kubernetes/csi has not changed since the commit that
  # set v0.16.0 (1bfeba1a1); that the Docker Hub image was built from it
  # is UNVERIFIED.
  IMAGE_DIGESTS = {
    "ubicloud/ubicsi:v0.16.0" => "sha256:c0f818e8ef0612fc10ddc1d4369413ba04c660e961f10566aa3d3d9720d777ca",
    "registry.k8s.io/sig-storage/csi-provisioner:v5.3.0" => "sha256:bb057f866177d5f4139a1527e594499cbe0feeb67b63aaca8679dfdf0a6016f9",
    "registry.k8s.io/sig-storage/csi-attacher:v4.9.0" => "sha256:5aaefc24f315b182233c8b6146077f8c32e274d864cb03c632206e78bd0302da",
    "registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.13.0" => "sha256:d7138bcc3aa5f267403d45ad4292c95397e421ea17a0035888850f424c7de25d",
  }.freeze

  CSI_MANIFEST_DIR = "rhizome/kubernetes/manifests/ubicsi"

  def self.complete?(set, noble: NOBLE, key: KEY)
    !set.nil? && !set["kubernetes_version"].nil? && packages_complete?(set["packages"]) &&
      !noble["kernel"].nil? && packages_complete?(noble["packages"]) && key.values.none?(&:nil?)
  end

  def self.packages_complete?(packages)
    !packages.nil? && packages.values.all? { it.is_a?(Array) && it.length == 2 && it.none?(&:nil?) }
  end

  def self.pinned?(version, held: HELD, now: Time.now)
    held.nil? && complete?(PINS[version]) && !key_expired?(now)
  end

  def self.pinned_versions(held: HELD, now: Time.now)
    PINS.keys.select { pinned?(it, held:, now:) }
  end

  def self.utc_day(date)
    Time.utc(*date.split("-").map { Integer(it, 10) })
  end

  def self.days_until(date, now)
    ((utc_day(date) - now) / 86400).floor
  end

  # From the start of the day: gpg puts the expiry at a time of day.
  def self.key_expired?(now = Time.now, key: KEY)
    now >= utc_day(key["expires"])
  end

  # What the operator must refresh before node installs start failing.
  def self.warnings(now: Time.now, key: KEY, fetched_on: FETCHED_ON)
    warnings = []
    days = days_until(key["expires"], now)
    if key_expired?(now, key:)
      warnings << "the pkgs.k8s.io signing key (rhizome/kubernetes/keys) expired on #{key["expires"]}, so no Kubernetes version is offered and node installs fail; commit the refreshed key and its sha256 in lib/byoh_k8s_pins.rb"
    elsif days < KEY_WARN_DAYS
      warnings << "the pkgs.k8s.io signing key (rhizome/kubernetes/keys) expires on #{key["expires"]} (#{days} days); then no Kubernetes version is offered and node creates, scale-ups and upgrades fail; commit the refreshed key and its sha256 in lib/byoh_k8s_pins.rb"
    end
    age = -days_until(fetched_on, now)
    if age > ARCHIVE_WARN_DAYS
      warnings << "the node pins in lib/byoh_k8s_pins.rb were fetched on #{fetched_on} (#{age} days ago); noble-updates drops a superseded kernel or containerd, and node installs then fail, so refresh NOBLE"
    end
    warnings
  end

  # What build-node-image --first-boot reads on stdin.
  def self.install_spec(version)
    set = PINS[version]
    fail "no complete node pin set for Kubernetes #{version} (lib/byoh_k8s_pins.rb)" unless complete?(set)

    {
      "minor" => version,
      "kubernetes_version" => set["kubernetes_version"],
      "arch" => ARCH,
      "kernel" => NOBLE["kernel"],
      "key" => {"file" => "#{version}.asc", "sha256" => KEY["sha256"], "fingerprint" => KEY["fingerprint"]},
      "packages" => set["packages"].merge(NOBLE["packages"]).transform_values { |(v, sha256)| {"version" => v, "sha256" => sha256} },
    }
  end

  # The CSI manifests as one YAML stream, every image with a known digest
  # pinned to it.
  def self.csi_manifests(digests: IMAGE_DIGESTS)
    Dir[File.join(Config.root, CSI_MANIFEST_DIR, "*.yaml")].sort.map do |path|
      File.read(path).gsub(/^([ \t]*image:[ \t]*)(\S+)[ \t]*$/) do
        prefix, image = Regexp.last_match.captures
        digest = digests[image]
        digest ? "#{prefix}#{image}@#{digest}" : "#{prefix}#{image}"
      end
    end.join("\n---\n")
  end
end
