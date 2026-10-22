# frozen_string_literal: true

require "fileutils"
require "stringio"
require "tmpdir"
require_relative "../lib/kubernetes_build_node_image"

RSpec.describe KubernetesBuildNodeImage do
  subject(:builder) { described_class.new(["v1.35"]) }

  describe "#initialize" do
    it "rejects a missing version" do
      expect { described_class.new([]) }.to raise_error RuntimeError, "expected a single argument, a kubernetes version like v1.35, got 0"
    end

    it "rejects extra arguments" do
      expect { described_class.new(["v1.35", "x64"]) }.to raise_error RuntimeError, "expected a single argument, a kubernetes version like v1.35, got 2"
    end

    it "rejects a version that is not a kubernetes minor version" do
      expect { described_class.new(["1.35"]) }.to raise_error RuntimeError, "expected a kubernetes version like v1.35, got \"1.35\""
    end
  end

  describe "#run" do
    it "installs kubernetes and containerd for the requested version" do
      commands = []
      stdins = {}
      allow(builder).to receive(:_run_command) do |command, **kw|
        commands << command
        stdins[command] = kw[:stdin] if kw[:stdin]
        (command == "containerd config default") ? "  SystemdCgroup = false\n" : ""
      end

      builder.run

      expect(commands).to eq [
        "tee /etc/sysctl.d/72-clover-forward-packets.conf > /dev/null",
        "apt-get update",
        "apt-get full-upgrade -y",
        "apt-get install -y ca-certificates curl gpg",
        "install -m 0755 -d /etc/apt/keyrings",
        "curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key -o /tmp/kubernetes-release.key",
        "gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/kubernetes-release.key",
        "rm -f /tmp/kubernetes-release.key",
        "echo deb\\ \\[signed-by\\=/etc/apt/keyrings/kubernetes-apt-keyring.gpg\\]\\ https://pkgs.k8s.io/core:/stable:/v1.35/deb/\\ / | tee /etc/apt/sources.list.d/kubernetes.list > /dev/null",
        "apt-get update",
        "apt-get install -y containerd cri-tools kubelet kubeadm kubectl ruby-bundler",
        "apt-get install -y linux-modules-extra-$(linux-version list | linux-version sort | tail -1)",
        "mkdir -p /etc/containerd",
        "containerd config default",
        "tee /etc/containerd/config.toml > /dev/null",
        "kubernetes/bin/install-node-exporter",
        "kubernetes/bin/install-prometheus",
        "apt-mark hold kubelet kubeadm kubectl",
        "systemctl disable unattended-upgrades",
      ]
      expect(stdins).to eq(
        "tee /etc/sysctl.d/72-clover-forward-packets.conf > /dev/null" => described_class::SYSCTL_CONF,
        "tee /etc/containerd/config.toml > /dev/null" => "  SystemdCgroup = true\n",
      )
      expect(ENV["DEBIAN_FRONTEND"]).to eq "noninteractive"
    end
  end

  describe "--first-boot" do
    let(:keys_dir) { Dir.mktmpdir }
    let(:archives) { Dir.mktmpdir }
    let(:key_body) { "-----BEGIN PGP PUBLIC KEY BLOCK-----\ntest\n" }
    let(:fingerprint) { "DE15B14486CD377B9E876E1A234654DA9A296436" }
    let(:kernel) { "6.8.0-147-generic" }
    let(:deb_bodies) {
      {
        "kubelet" => ["1.36.5-1.1", "kubelet deb"],
        "kubeadm" => ["1.36.5-1.1", "kubeadm deb"],
        "kubectl" => ["1.36.5-1.1", "kubectl deb"],
        "cri-tools" => ["1.36.0-1.1", "cri-tools deb"],
        "kubernetes-cni" => ["1.9.1-1.1", "cni deb"],
        "containerd" => ["2.2.1-0ubuntu1~24.04.3", "containerd deb"],
        "linux-image-#{kernel}" => ["6.8.0-147.147", "image deb"],
        "linux-modules-#{kernel}" => ["6.8.0-147.147", "modules deb"],
        "linux-modules-extra-#{kernel}" => ["6.8.0-147.147", "extra deb"],
      }
    }
    let(:pins) {
      {
        "minor" => "v1.36",
        "kubernetes_version" => "v1.36.5",
        "arch" => "amd64",
        "kernel" => kernel,
        "key" => {"file" => "v1.36.asc", "sha256" => OpenSSL::Digest::SHA256.hexdigest(key_body), "fingerprint" => fingerprint},
        "packages" => deb_bodies.transform_values { |(version, body)| {"version" => version, "sha256" => OpenSSL::Digest::SHA256.hexdigest(body)} },
      }
    }
    let(:builder) { described_class.new(["--first-boot"], pins: pins, keys_dir: keys_dir, apt_archives: archives) }
    let(:commands) { [] }
    let(:outputs) { {} }

    before do
      File.write(File.join(keys_dir, "v1.36.asc"), key_body)
      deb_bodies.each do |name, (version, body)|
        File.write(File.join(archives, "#{name}_#{version}_amd64.deb"), body)
      end
      outputs.merge!(
        "dpkg --print-architecture" => "amd64\n",
        "uname -r" => "6.8.0-59-generic\n",
        "dpkg-query -W -f ${db:Status-Abbrev} ${Package}\n" => "ii  linux-image-6.8.0-59-generic\nii  linux-virtual\nrc  linux-image-6.8.0-31-generic\nii  openssh-server\n",
        "gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}" => "pub:-:2048:1:234654DA9A296436:1661444471:#{Time.now.to_i + 86400}::-:::scSC::::::23::0:\nfpr:::::::::#{fingerprint}:\n",
        "containerd config default" => "  SystemdCgroup = false\n",
      )
      record = proc do |*command, **kw|
        line = command.join(" ")
        commands << [line, kw[:stdin]].compact
        outputs.fetch(line, "")
      end
      allow(builder).to receive(:_run_command, &record)
      allow(KubernetesEtcdSnapshot).to receive(:_run_command, &record)
    end

    after do
      FileUtils.rm_rf(keys_dir)
      FileUtils.rm_rf(archives)
    end

    def specs
      Shellwords.join(deb_bodies.map { |name, (version, _)| "#{name}=#{version}" })
    end

    it "reads the pins from stdin only with --first-boot" do
      built = described_class.from_argv(["--first-boot"], StringIO.new(JSON.generate(pins)))
      expect(built.instance_variable_get(:@pins)).to eq pins
      input = instance_double(StringIO)
      expect(input).not_to receive(:read)
      expect(described_class.from_argv(["v1.36"], input).instance_variable_get(:@pins)).to be_nil
    end

    it "installs exactly the pinned packages, holding the kernel before the upgrade" do
      builder.run
      expect(commands).to eq [
        ["dpkg --print-architecture"],
        ["uname -r"],
        ["tee /etc/sysctl.d/72-clover-forward-packets.conf > /dev/null", described_class::SYSCTL_CONF],
        ["sysctl --system"],
        ["dpkg-query -W -f ${db:Status-Abbrev} ${Package}\n"],
        ["apt-mark hold linux-image-6.8.0-59-generic linux-virtual"],
        ["apt-get update"],
        ["apt-get upgrade -y"],
        ["apt-get install -y ca-certificates gpg"],
        ["gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}"],
        ["install -m 0755 -d /etc/apt/keyrings"],
        ["gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg #{File.join(keys_dir, "v1.36.asc")}"],
        ["echo deb\\ \\[signed-by\\=/etc/apt/keyrings/kubernetes-apt-keyring.gpg\\]\\ https://pkgs.k8s.io/core:/stable:/v1.36/deb/\\ / | tee /etc/apt/sources.list.d/kubernetes.list > /dev/null"],
        ["apt-get update"],
        ["apt-get clean"],
        ["apt-get install -y --download-only #{specs}"],
        ["apt-get install -y #{specs}"],
        ["apt-mark hold #{deb_bodies.keys.join(" ")}"],
        ["mkdir -p /etc/containerd"],
        ["containerd config default"],
        ["tee /etc/containerd/config.toml > /dev/null", "  SystemdCgroup = true\n"],
        ["systemctl restart containerd"],
        ["kubeadm config images pull --kubernetes-version v1.36.5"],
        ["kubernetes/bin/install-node-exporter"],
        ["kubernetes/bin/install-prometheus"],
        ["tee /etc/systemd/system/ubicloud-etcd-snapshot.service > /dev/null", KubernetesEtcdSnapshot::SERVICE_UNIT],
        ["tee /etc/systemd/system/ubicloud-etcd-snapshot.timer > /dev/null", KubernetesEtcdSnapshot::TIMER_UNIT],
        ["systemctl daemon-reload"],
        ["systemctl enable --now ubicloud-etcd-snapshot.timer"],
        ["systemctl disable unattended-upgrades"],
      ]
      expect(ENV["DEBIAN_FRONTEND"]).to eq "noninteractive"
    end

    it "skips the kernel hold when no kernel package is installed, and takes a package already installed at its pin" do
      outputs["dpkg-query -W -f ${db:Status-Abbrev} ${Package}\n"] = "ii  openssh-server\n"
      outputs["uname -r"] = "6.8.0-147-generic\n"
      File.delete(File.join(archives, "linux-image-#{kernel}_6.8.0-147.147_amd64.deb"))
      outputs["dpkg-query -W -f ${Version} linux-image-#{kernel}"] = "6.8.0-147.147"
      builder.run
      expect(commands.map(&:first)).not_to include(start_with("apt-mark hold linux-"))
      expect(commands.map(&:first)).to include "dpkg-query -W -f ${Version} linux-image-#{kernel}"
    end

    it "runs on a kernel it cannot parse, and takes a key that never expires" do
      outputs["uname -r"] = "6.12.0-custom\n"
      outputs["gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}"] = "pub:-:2048:1:234654DA9A296436:1661444471:::-:::scSC::::::23::0:\nfpr:::::::::#{fingerprint}:\n"
      builder.run
      expect(commands.last).to eq ["systemctl disable unattended-upgrades"]
    end

    it "refuses a node of another architecture" do
      outputs["dpkg --print-architecture"] = "arm64\n"
      expect { builder.run }.to raise_error RuntimeError, "this node is arm64, the pins are for amd64"
    end

    it "refuses a node already on a newer kernel than the pin" do
      outputs["uname -r"] = "6.8.0-150-generic\n"
      expect { builder.run }.to raise_error RuntimeError, "the node runs kernel 6.8.0-150-generic, newer than the pinned 6.8.0-147-generic; pin a newer kernel in lib/byoh_k8s_pins.rb"
    end

    it "refuses a key file whose sha256 differs from the pin" do
      File.write(File.join(keys_dir, "v1.36.asc"), "another key")
      expect { builder.run }.to raise_error RuntimeError, /v1\.36\.asc has sha256 \h{64}, the pin expects #{pins["key"]["sha256"]}\z/
      expect(commands.map(&:first)).not_to include(start_with("gpg"))
    end

    it "refuses a key whose fingerprint differs from the pin" do
      outputs["gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}"] = "pub:-:2048:1:X:1::::\nfpr:::::::::0000000000000000000000000000000000000000:\n"
      expect { builder.run }.to raise_error RuntimeError, /has fingerprint "0{40}", the pin expects #{fingerprint}\z/
      expect(commands.map(&:first)).not_to include(start_with("gpg --batch --yes --dearmor"))
    end

    it "refuses a key gpg shows no fingerprint for" do
      outputs["gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}"] = ""
      expect { builder.run }.to raise_error RuntimeError, /has fingerprint nil, the pin expects/
    end

    it "refuses an expired key" do
      outputs["gpg --batch --show-keys --with-colons #{File.join(keys_dir, "v1.36.asc")}"] = "pub:-:2048:1:234654DA9A296436:1661444471:1700000000::-:::scSC:\nfpr:::::::::#{fingerprint}:\n"
      expect { builder.run }.to raise_error RuntimeError, /expired on 2023-11-14 22:13:20 UTC; commit the refreshed key/
    end

    it "refuses a download whose sha256 differs from the pin, before installing" do
      File.write(File.join(archives, "kubelet_1.36.5-1.1_amd64.deb"), "tampered")
      expect { builder.run }.to raise_error RuntimeError, /\Akubelet=1\.36\.5-1\.1 has sha256 \h{64}, the pin expects #{pins["packages"]["kubelet"]["sha256"]}\z/
      expect(commands.map(&:first)).not_to include("apt-get install -y #{specs}")
    end

    it "refuses a package that was neither downloaded nor installed at its pin" do
      File.delete(File.join(archives, "containerd_2.2.1-0ubuntu1~24.04.3_amd64.deb"))
      outputs["dpkg-query -W -f ${Version} containerd"] = "1.7.12-0ubuntu4"
      expect { builder.run }.to raise_error RuntimeError, "containerd=2.2.1-0ubuntu1~24.04.3 was neither downloaded nor installed"
    end

    it "names a download with an epoch as apt does" do
      pins["packages"]["kubelet"]["version"] = "1:1.36.5-1.1"
      File.write(File.join(archives, "kubelet_1%3a1.36.5-1.1_amd64.deb"), "kubelet deb")
      builder.run
      expect(commands.map(&:first)).to include(start_with("apt-get install -y #{Shellwords.escape("kubelet=1:1.36.5-1.1")}"))
    end

    describe "pin validation" do
      def expect_refused(message)
        expect { described_class.new(["--first-boot"], pins: pins) }.to raise_error RuntimeError, message
      end

      it "refuses extra arguments" do
        expect { described_class.new(["--first-boot", "v1.36"], pins: pins) }.to raise_error RuntimeError, 'expected --first-boot alone, got ["--first-boot", "v1.36"]'
      end

      it "refuses pins that are not an object" do
        expect { described_class.new(["--first-boot"], pins: []) }.to raise_error RuntimeError, "pins: expected a JSON object"
      end

      it "refuses a bad minor" do
        pins["minor"] = "1.36"
        expect_refused 'pins: bad minor "1.36"'
      end

      it "refuses a patch of another minor" do
        pins["kubernetes_version"] = "v1.37.1"
        expect_refused 'pins: kubernetes_version "v1.37.1" is not a patch of v1.36'
      end

      it "refuses an unknown arch" do
        pins["arch"] = "x64"
        expect_refused 'pins: bad arch "x64"'
      end

      it "refuses a bad kernel" do
        pins["kernel"] = "6.8.0-147-aws"
        expect_refused 'pins: bad kernel "6.8.0-147-aws"'
      end

      it "refuses a bad key" do
        pins["key"]["fingerprint"] = nil
        expect_refused(/\Apins: bad key /)
        pins["key"] = "v1.36.asc"
        expect_refused 'pins: bad key "v1.36.asc"'
      end

      it "refuses packages that are not an object" do
        pins["packages"] = nil
        expect_refused "pins: packages must be an object"
      end

      it "refuses a missing package" do
        pins["packages"].delete("containerd")
        pins["packages"].delete("linux-modules-extra-#{kernel}")
        expect_refused "pins: no pin for containerd, linux-modules-extra-#{kernel}"
      end

      it "refuses a nil version or sha256" do
        pins["packages"]["kubeadm"]["version"] = nil
        expect_refused "pins: kubeadm needs a version and a sha256"
        pins["packages"]["kubeadm"] = "1.36.5-1.1"
        expect_refused "pins: kubeadm needs a version and a sha256"
      end
    end
  end
end
