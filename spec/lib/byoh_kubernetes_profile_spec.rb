# frozen_string_literal: true

RSpec.describe ByohKubernetesProfile do
  def errors(hash)
    described_class.new(hash).errors
  end

  it "accepts a minimal and a full profile" do
    expect(errors({"enabled" => false})).to eq []
    expect(errors({enabled: true, hostname_suffix: "k8s.example.com", endpoint: "pool", service_cidr4: "172.31.0.0/16", pod_cidr4_base: "10.200.0.0/14"})).to eq []
  end

  it "lists every problem" do
    expect(errors("x")).to eq ["must be a JSON object"]
    expect(errors({"bogus" => 1})).to eq ["unknown key bogus", "enabled must be true or false"]
    expect(errors({"enabled" => "yes", "endpoint" => "vip"})).to eq ["enabled must be true or false", "endpoint must be one of public, pool"]
    expect(errors({"enabled" => true, "hostname_suffix" => "localhost"}))
      .to eq ["hostname_suffix localhost must be a lowercase DNS name of at least two labels, such as k8s.example.com"]
    expect(errors({"enabled" => true, "hostname_suffix" => "K8s.Example.com"}).size).to eq 1
    expect(errors({"enabled" => true, "service_cidr4" => "8.8.0.0/16"})).to eq ["service_cidr4 8.8.0.0/16 must be an RFC 1918 IPv4 network without host bits"]
    expect(errors({"enabled" => true, "service_cidr4" => "10.96.0.1/12"}).size).to eq 1
    expect(errors({"enabled" => true, "service_cidr4" => "fd00::/108"}).size).to eq 1
    expect(errors({"enabled" => true, "service_cidr4" => "10.0.0.0/8"})).to eq ["service_cidr4 10.0.0.0/8 must be a /12 to /24"]
    expect(errors({"enabled" => true, "service_cidr4" => "10.0.0.0/25"})).to eq ["service_cidr4 10.0.0.0/25 must be a /12 to /24"]
    expect(errors({"enabled" => true, "pod_cidr4_base" => "nope"})).to eq ["pod_cidr4_base nope must be an RFC 1918 IPv4 network without host bits"]
  end

  it "reads the settings with their defaults" do
    profile = described_class.new({"enabled" => true})
    expect(profile.enabled?).to be true
    expect(profile.hostname_suffix).to be_nil
    expect(profile.endpoint).to eq "public"
    expect(profile.service_cidr4.to_s).to eq "10.96.0.0/12"
    expect(profile.service_cidr4_default?).to be true
    expect(profile.to_h).to eq({"enabled" => true})

    profile = described_class.new({"enabled" => false, "endpoint" => "pool", "service_cidr4" => "172.31.0.0/16", "hostname_suffix" => "k8s.example.com"})
    expect(profile.enabled?).to be false
    expect(profile.endpoint).to eq "pool"
    expect(profile.service_cidr4.to_s).to eq "172.31.0.0/16"
    expect(profile.service_cidr4_default?).to be false
    expect(profile.hostname_suffix).to eq "k8s.example.com"
  end

  it "summarises the settings in one line" do
    expect(described_class.new({"enabled" => false}).summary).to eq "off"
    expect(described_class.new({"enabled" => true}).summary).to eq "on (endpoint public, service CIDR 10.96.0.0/12 (default), hostname suffix none (IP endpoints))"
    expect(described_class.new({"enabled" => true, "endpoint" => "pool", "service_cidr4" => "172.31.0.0/16", "hostname_suffix" => "k8s.example.com"}).summary)
      .to eq "on (endpoint pool, service CIDR 172.31.0.0/16, hostname suffix k8s.example.com)"
  end

  it "names a cluster's endpoints only under a hostname suffix" do
    cluster = instance_double(KubernetesCluster, name: "kc1", ubid: "kc0123456789abcdefghijwxyz")
    expect(described_class.new({"enabled" => true}).apiserver_hostname(cluster)).to be_nil
    expect(described_class.new({"enabled" => true}).services_hostname(cluster)).to be_nil
    profile = described_class.new({"enabled" => true, "hostname_suffix" => "k8s.example.com"})
    expect(profile.apiserver_hostname(cluster)).to eq "kc1-apiserver-jwxyz.k8s.example.com"
    expect(profile.services_hostname(cluster)).to eq "kc1-services-jwxyz.k8s.example.com"
  end
end
