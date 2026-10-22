# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "../lib/kubernetes_etcd_snapshot"

RSpec.describe KubernetesEtcdSnapshot do
  let(:root) { Dir.mktmpdir }
  let(:dir) { File.join(root, "snapshots") }
  let(:etcd_data) { File.join(root, "etcd").tap { |d| FileUtils.mkdir_p(d) } }
  let(:manifest) { File.join(root, "etcd.yaml").tap { |f| File.write(f, "kind: Pod\n") } }
  let(:snapshot) { described_class.new(dir: dir, etcd_data: etcd_data, manifest: manifest, lock: File.join(root, "lock"), keep: 3) }
  let(:now) { Time.utc(2026, 10, 22, 13, 5, 9) }
  let(:staging) { File.join(etcd_data, "ubicloud-snapshot-20261022T130509Z.db") }
  let(:pki) { "/etc/kubernetes/pki/etcd" }
  let(:save_command) {
    ["crictl", "exec", "c0ffee", "etcdctl", "snapshot", "save", staging,
      "--cacert=#{pki}/ca.crt", "--cert=#{pki}/server.crt", "--key=#{pki}/server.key"]
  }

  after { FileUtils.rm_rf(root) }

  def expect_ps(output)
    expect(snapshot).to receive(:_run_command).with("crictl", "ps", "--name", "etcd", "--state", "Running", "-q").and_return(output)
  end

  describe ".install_timer" do
    it "writes the units and enables the timer" do
      commands = []
      allow(described_class).to receive(:_run_command) { |*command, **kw| commands << [command.join(" "), kw[:stdin]].compact }
      described_class.install_timer
      expect(commands).to eq [
        ["tee /etc/systemd/system/ubicloud-etcd-snapshot.service > /dev/null", described_class::SERVICE_UNIT],
        ["tee /etc/systemd/system/ubicloud-etcd-snapshot.timer > /dev/null", described_class::TIMER_UNIT],
        ["systemctl daemon-reload"],
        ["systemctl enable --now ubicloud-etcd-snapshot.timer"],
      ]
      expect(described_class::SERVICE_UNIT).to include "ConditionPathExists=/etc/kubernetes/manifests/etcd.yaml\n"
      expect(described_class::SERVICE_UNIT).to include "ExecStart=/home/ubi/kubernetes/bin/etcd-snapshot save\n"
      expect(described_class::TIMER_UNIT).to include "OnCalendar=hourly\n"
    end
  end

  describe "#take" do
    it "snapshots through the etcd container, moves the file out of the etcd data and keeps the newest" do
      File.write(File.join(etcd_data, "ubicloud-snapshot-20261022T120000Z.db"), "stale")
      FileUtils.mkdir_p(dir)
      old = %w[20261022T090000Z 20261022T100000Z 20261022T110000Z 20261022T120000Z].map { |s| File.join(dir, "etcd-snapshot-#{s}.db") }
      old.each { |f| File.write(f, "old") }
      File.write(File.join(dir, "notes.txt"), "kept")

      expect_ps("c0ffee\nbadd\n")
      expect(snapshot).to receive(:_run_command).with(*save_command) { File.write(staging, "etcd data") }

      result = snapshot.take(now: now)
      path = File.join(dir, "etcd-snapshot-20261022T130509Z.db")
      expect(result).to eq("path" => path, "sha256" => OpenSSL::Digest::SHA256.hexdigest("etcd data"), "bytes" => 9)
      expect(File.read(path)).to eq "etcd data"
      expect(File.stat(path).mode & 0o777).to eq 0o600
      expect(File.stat(dir).mode & 0o777).to eq 0o700
      expect(Dir.children(etcd_data)).to eq []
      expect(Dir.children(dir).sort).to eq [*old.last(2).map { |f| File.basename(f) }, "etcd-snapshot-20261022T130509Z.db", "notes.txt"].sort
    end

    it "refuses a node without the kubeadm etcd manifest" do
      File.delete(manifest)
      expect { snapshot.take(now: now) }.to raise_error RuntimeError, "#{manifest} does not exist: this node runs no kubeadm etcd"
    end

    it "refuses when no etcd container runs" do
      expect_ps("\n")
      expect { snapshot.take(now: now) }.to raise_error RuntimeError, "no running etcd container"
    end

    it "refuses when etcdctl wrote nothing" do
      expect_ps("c0ffee\n")
      expect(snapshot).to receive(:_run_command).with(*save_command).and_return("")
      expect { snapshot.take(now: now) }.to raise_error RuntimeError, "etcdctl wrote no snapshot to #{staging}"
      expect(File.exist?(dir)).to be false
    end
  end

  describe "#run" do
    it "prints the result of take as JSON" do
      expect(snapshot).to receive(:take).and_return({"path" => "/x", "sha256" => "ab", "bytes" => 1})
      expect { snapshot.run(["save"]) }.to output("{\"path\":\"/x\",\"sha256\":\"ab\",\"bytes\":1}\n").to_stdout
    end

    it "installs the timer" do
      expect(described_class).to receive(:install_timer)
      snapshot.run(["install-timer"])
    end

    def expect_exit(argv, stderr)
      expect {
        expect { snapshot.run(argv) }.to raise_error(SystemExit) { |e| expect(e.status).to eq 1 }
      }.to output(stderr).to_stderr
    end

    it "refuses any other arguments in one line" do
      expect_exit([], "etcd-snapshot: usage: etcd-snapshot save|install-timer\n")
    end

    it "ends a failure in one line, with the last stderr line of a failed command" do
      expect(snapshot).to receive(:take).and_raise(RuntimeError, "no running etcd container")
      expect_exit(["save"], "etcd-snapshot: no running etcd container\n")

      fail_save = CommandFail.new("command failed: crictl exec c0ffee etcdctl snapshot save", "", "{\"level\":\"warn\"}\nError: context deadline exceeded\n\n")
      expect(snapshot).to receive(:take).and_raise(fail_save)
      expect_exit(["save"], "etcd-snapshot: command failed: crictl exec c0ffee etcdctl snapshot save: Error: context deadline exceeded\n")

      expect(snapshot).to receive(:take).and_raise(CommandFail.new("command failed: crictl ps", "", ""))
      expect_exit(["save"], "etcd-snapshot: command failed: crictl ps\n")
    end
  end

  it "uses the node paths by default" do
    default = described_class.new
    expect(default.instance_variable_get(:@dir)).to eq "/var/lib/ubicloud-etcd-snapshots"
    expect(default.instance_variable_get(:@keep)).to eq 24
  end
end
