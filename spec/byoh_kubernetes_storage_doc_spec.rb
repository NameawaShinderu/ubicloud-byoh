# frozen_string_literal: true

require_relative "spec_helper"

# rubocop:disable RSpec/DescribeClass
# The subject is docs/byoh/KUBERNETES.md, whose storage numbers are read
# from the code here so the guide cannot drift from what the driver does.
RSpec.describe "BYOH Kubernetes storage guide" do
  # rubocop:enable RSpec/DescribeClass

  let(:doc) { File.read(File.join(Config.root, "docs/byoh/KUBERNETES.md")) }
  let(:node_service) { File.read(File.join(Config.root, "kubernetes/csi/lib/ubi_csi/node_service.rb")) }
  let(:storage_class) { YAML.safe_load_file(File.join(Config.root, "rhizome/kubernetes/manifests/ubicsi/storageclass.yaml")) }

  it "gives each standard node size the disk a node pool node boots with" do
    sizes = Option::VmSizes.select { it.family == "standard" && it.arch == "x64" && it.visible }
    expect(sizes.map(&:name)).to eq %w[standard-2 standard-4 standard-8 standard-16 standard-30 standard-60]
    sizes.each do |size|
      expect(doc).to include("| `#{size.name}` | #{size.storage_size_options.first} GiB |")
    end
  end

  it "states the CSI settings with their defaults and ranges" do
    %w[DISK_LIMIT_GB RESERVE_PERCENT].each do |key|
      schema = Validation::CsiConfigValidator::SCHEMA.fetch(key)
      expect(doc).to include("| `#{key}` | #{schema[:default]} | #{schema[:min]}-#{schema[:max]} |")
    end
    expect(doc).to include("(default `#{Validation::CsiConfigValidator::DEFAULTS.fetch("EXTERNAL_ENDPOINTS")}`)")
  end

  it "states the node plugin's volume limit and where volume files live" do
    max_volumes = node_service[/MAX_VOLUMES_PER_NODE = (\d+)/, 1]
    base_path = node_service[/VOLUME_BASE_PATH = "([^"]+)"/, 1]
    expect(doc).to include("| Volumes per node | at most #{max_volumes} |")
    expect(doc).to include("`#{base_path}/<volume id>.img`")
  end

  it "describes the storage class as the manifests install it" do
    expect(storage_class.slice("provisioner", "volumeBindingMode", "allowVolumeExpansion", "reclaimPolicy"))
      .to eq("provisioner" => "csi.ubicloud.com", "volumeBindingMode" => "WaitForFirstConsumer", "allowVolumeExpansion" => false, "reclaimPolicy" => "Delete")
    expect(doc).to include("| Storage class | `#{storage_class.dig("metadata", "name")}`, the cluster default |")
    expect(storage_class.dig("metadata", "annotations", "storageclass.kubernetes.io/is-default-class")).to eq "true"
  end
end
