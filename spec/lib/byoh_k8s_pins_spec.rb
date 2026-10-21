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
end
