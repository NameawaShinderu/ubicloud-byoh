# frozen_string_literal: true

RSpec.describe ByohK8sPins do
  it "offers no minor while the pins are held" do
    held = "a reason"
    expect(described_class.pinned_versions(held:)).to eq []
    expect(described_class.pinned?("v1.37", held:)).to be false
  end

  it "offers each minor with a complete pin set once released" do
    now = Time.utc(2026, 10, 22)
    expect(described_class.pinned_versions(held: nil, now:)).to eq ["v1.37", "v1.36"]
    expect(described_class.pinned?("v1.0", held: nil, now:)).to be false
  end

  it "offers no minor once the signing key has expired" do
    expect(described_class.pinned_versions(held: nil, now: Time.utc(2026, 12, 28, 23, 59))).to eq ["v1.37", "v1.36"]
    expect(described_class.pinned_versions(held: nil, now: Time.utc(2026, 12, 29))).to eq []
  end

  describe ".warnings" do
    it "is quiet while the key is far from expiry and the pins are fresh" do
      expect(described_class.warnings(now: Time.utc(2026, 10, 22))).to eq []
    end

    it "names the key from 30 days before it expires" do
      expect(described_class.warnings(now: Time.utc(2026, 11, 29, 12), fetched_on: "2026-11-20")).to eq [
        "the pkgs.k8s.io signing key (rhizome/kubernetes/keys) expires on 2026-12-29 (29 days); then no Kubernetes version is offered and node creates, scale-ups and upgrades fail; commit the refreshed key and its sha256 in lib/byoh_k8s_pins.rb",
      ]
    end

    it "names an expired key and stale noble-updates pins" do
      expect(described_class.warnings(now: Time.utc(2027, 1, 5))).to eq [
        "the pkgs.k8s.io signing key (rhizome/kubernetes/keys) expired on 2026-12-29, so no Kubernetes version is offered and node installs fail; commit the refreshed key and its sha256 in lib/byoh_k8s_pins.rb",
        "the node pins in lib/byoh_k8s_pins.rb were fetched on 2026-10-22 (75 days ago); noble-updates drops a superseded kernel or containerd, and node installs then fail, so refresh NOBLE",
      ]
    end

    it "names pins older than a kernel SRU cycle" do
      expect(described_class.warnings(now: Time.utc(2026, 11, 12), key: described_class::KEY.merge("expires" => "2028-01-01"))).to eq []
      expect(described_class.warnings(now: Time.utc(2026, 11, 13), key: described_class::KEY.merge("expires" => "2028-01-01")).first).to include "(22 days ago)"
    end
  end

  it "lists the minors that have a pin set" do
    pin_k8s_versions("v1.36")
    expect(described_class.pinned_versions).to eq ["v1.36"]
  end

  # bin/byoh-location set --k8s-service-cidr checks the service network
  # against the site, so offering a minor needs nodes that take it:
  # init-cluster from its parameters and the CNI from its configuration.
  it "offers the pins only while nodes take the cluster's service network" do
    expect(described_class::HELD).to be_nil
    expect(File.read("rhizome/kubernetes/bin/init-cluster")).to include("KubernetesInitConfig.yaml(params)")
    expect(File.read("rhizome/kubernetes/lib/kubernetes_init_config.rb")).to include('params.fetch("service_subnet_cidr4", DEFAULT_SERVICE_SUBNET_CIDR4)')
    expect(File.read("rhizome/kubernetes/lib/ubi_cni.rb")).to include('@input_data["dns_nameserver"] || DEFAULT_NAMESERVER')
  end

  it "pins every selectable minor, with every package's version and sha256" do
    Option.selectable_kubernetes_versions.each do |version|
      set = described_class::PINS.fetch(version)
      expect(described_class.complete?(set)).to be true
      expect(set["kubernetes_version"]).to start_with("#{version}.")
      expect(set["packages"].keys).to eq %w[kubelet kubeadm kubectl cri-tools kubernetes-cni]
      set["packages"].merge(described_class::NOBLE["packages"]).each_value do |(package_version, sha256)|
        expect(package_version).to match(/\A[0-9][0-9A-Za-z.+~:-]*\z/)
        expect(sha256).to match(/\A\h{64}\z/)
      end
    end
  end

  it "ships the pinned signing key for every minor" do
    described_class::PINS.each_key do |version|
      expect(OpenSSL::Digest::SHA256.file("rhizome/kubernetes/keys/#{version}.asc").hexdigest).to eq described_class::KEY["sha256"]
    end
  end

  it "refuses a set with a nil placeholder" do
    set = described_class::PINS["v1.36"]
    expect(described_class.complete?(nil)).to be false
    expect(described_class.complete?(set.merge("kubernetes_version" => nil))).to be false
    expect(described_class.complete?(set.merge("packages" => nil))).to be false
    expect(described_class.complete?(set.merge("packages" => set["packages"].merge("kubelet" => nil)))).to be false
    expect(described_class.complete?(set.merge("packages" => set["packages"].merge("kubelet" => ["1.36.5-1.1", nil])))).to be false
    expect(described_class.complete?(set.merge("packages" => set["packages"].merge("kubelet" => ["1.36.5-1.1"])))).to be false
    expect(described_class.complete?(set, key: described_class::KEY.merge("sha256" => nil))).to be false
  end

  it "refuses a kernel pin with a nil placeholder" do
    set = described_class::PINS["v1.36"]
    expect(described_class.complete?(set, noble: described_class::NOBLE.merge("kernel" => nil))).to be false
    expect(described_class.complete?(set, noble: {"kernel" => "6.8.0-147-generic", "packages" => {"containerd" => [nil, nil]}})).to be false
  end

  describe ".install_spec" do
    it "gives the node the minor's packages, the kernel and the key" do
      spec = described_class.install_spec("v1.36")
      expect(spec).to include("minor" => "v1.36", "kubernetes_version" => "v1.36.5", "arch" => "amd64", "kernel" => "6.8.0-147-generic",
        "key" => {"file" => "v1.36.asc", "sha256" => described_class::KEY["sha256"], "fingerprint" => described_class::KEY["fingerprint"]})
      expect(spec["packages"].keys).to eq %w[kubelet kubeadm kubectl cri-tools kubernetes-cni containerd
        linux-image-6.8.0-147-generic linux-modules-6.8.0-147-generic linux-modules-extra-6.8.0-147-generic]
      expect(spec["packages"]["kubelet"]).to eq("version" => "1.36.5-1.1", "sha256" => "dd46254567ee60672c0737a4b5392fae7f3419a876ab6885c48178501ac2fd64")
    end

    it "refuses a minor without a complete pin set" do
      expect { described_class.install_spec("v1.20") }.to raise_error RuntimeError, "no complete node pin set for Kubernetes v1.20 (lib/byoh_k8s_pins.rb)"
    end
  end

  describe ".csi_manifests" do
    it "pins every image the CSI manifests name to its digest" do
      images = Dir["rhizome/kubernetes/manifests/ubicsi/*.yaml"].flat_map { File.read(it).scan(/^\s*image:\s*(\S+)$/).flatten }.uniq.sort
      expect(images).to eq described_class::IMAGE_DIGESTS.keys.sort

      manifests = described_class.csi_manifests
      described_class::IMAGE_DIGESTS.each do |image, digest|
        expect(manifests).to include "image: #{image}@#{digest}\n"
      end
      expect(manifests.scan(/^\s*image:\s*(\S+)$/).flatten).to all(include("@sha256:"))
      expect(YAML.load_stream(manifests).compact.map { it["kind"] }).to include("Deployment", "DaemonSet", "StorageClass")
    end

    it "keeps the tag of an image without a known digest" do
      expect(described_class.csi_manifests(digests: {})).to include "image: ubicloud/ubicsi:v0.16.0\n"
    end
  end
end
