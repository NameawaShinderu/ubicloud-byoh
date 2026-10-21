# frozen_string_literal: true

RSpec.describe ByohK8sPins do
  it "pins no minor until its node packages have been fetched and checked" do
    expect(described_class.pinned_versions).to eq []
    expect(described_class.pinned?("v1.37")).to be false
    expect(described_class.pinned?("v1.0")).to be false
  end

  it "lists the minors that have a pin set" do
    pin_k8s_versions("v1.36")
    expect(described_class.pinned_versions).to eq ["v1.36"]
  end

  # bin/byoh-location set --k8s-service-cidr stores a location's service
  # network and checks it against the site, but nodes still get kubeadm's
  # default. Once a minor is pinned, BYOH clusters can be created, so the
  # nodes must take the stored network by then.
  it "pins no minor while nodes ignore the location's service network" do
    hard_coded = File.read("rhizome/kubernetes/bin/init-cluster").include?('"serviceSubnet" => "10.96.0.0/12,') ||
      File.read("rhizome/kubernetes/lib/ubi_cni.rb").include?("10.96.0.10")
    expect(described_class::PINS.values.compact).to eq [] if hard_coded
  end
end
