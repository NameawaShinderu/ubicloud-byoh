# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/kubernetes_hosts_entry"

RSpec.describe KubernetesHostsEntry do
  let(:name) { "kc0123456789abcdefghjkmnpq.k8s.internal" }
  let(:hosts) { "127.0.0.1 localhost\n::1 ip6-localhost\n" }
  let(:block) {
    <<~HOSTS
      # BEGIN Ubicloud Kubernetes endpoint
      10.0.0.5 #{name}
      10.0.0.9 #{name}
      # END Ubicloud Kubernetes endpoint
    HOSTS
  }

  describe "#initialize" do
    it "refuses a name that is not a DNS name" do
      expect { described_class.new("Bad Name", []) }.to raise_error(ArgumentError, 'invalid name "Bad Name"')
      expect { described_class.new(nil, []) }.to raise_error(ArgumentError, "invalid name nil")
    end

    it "refuses addresses that are not IPv4" do
      expect { described_class.new(name, "10.0.0.5") }.to raise_error(ArgumentError, "ips must be a list")
      ["fd00::1", "10.0.0.0/24", "999.0.0.1", 5].each do |ip|
        expect { described_class.new(name, [ip]) }.to raise_error(ArgumentError, "invalid IPv4 address #{ip.inspect}")
      end
    end
  end

  describe "#render" do
    it "appends the block in the given order, once per address" do
      expect(described_class.new(name, ["10.0.0.5", "10.0.0.9", "10.0.0.5"]).render(hosts)).to eq hosts + block
    end

    it "ends a last line without a newline first" do
      expect(described_class.new(name, ["10.0.0.5", "10.0.0.9"]).render("127.0.0.1 localhost")).to eq "127.0.0.1 localhost\n" + block
    end

    it "writes only the block into an empty file" do
      expect(described_class.new(name, ["10.0.0.5", "10.0.0.9"]).render("")).to eq block
    end

    it "replaces the block, keeping the lines around it" do
      text = "127.0.0.1 localhost\n#{block}10.1.1.1 other\n"
      expect(described_class.new(name, ["10.0.0.7"]).render(text)).to eq <<~HOSTS
        127.0.0.1 localhost
        10.1.1.1 other
        # BEGIN Ubicloud Kubernetes endpoint
        10.0.0.7 #{name}
        # END Ubicloud Kubernetes endpoint
      HOSTS
    end

    it "removes the block when no address is left" do
      expect(described_class.new(name, []).render(hosts + block)).to eq hosts
    end

    it "refuses a block that is not closed" do
      expect { described_class.new(name, ["10.0.0.5"]).render("#{hosts}# BEGIN Ubicloud Kubernetes endpoint\n10.0.0.5 x.y\n") }
        .to raise_error(RuntimeError, '/etc/hosts has "# BEGIN Ubicloud Kubernetes endpoint" without "# END Ubicloud Kubernetes endpoint"')
    end
  end

  describe "#sync" do
    it "writes the file only when the block changes" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "hosts")
        File.write(path, hosts)
        entry = described_class.new(name, ["10.0.0.5", "10.0.0.9"], path: path)
        expect(entry.sync).to be true
        expect(File.read(path)).to eq hosts + block
        expect(File.stat(path).mode & 0o777).to eq 0o644
        expect(entry.sync).to be false
      end
    end
  end
end
