# frozen_string_literal: true

require_relative "../lib/vm_setup"

# Units for VMs on emulated hosts (accel=tcg). The fixtures hold the exact
# unit text, so every change to the QEMU command line or the systemd
# confinement shows up as a reviewed diff. Regenerate locally with
# UPDATE_FIXTURES=1, then review `git diff rhizome/host/spec/fixtures/qemu_tcg`.
RSpec.describe VmSetup do
  def fixture(name, actual)
    path = File.join(__dir__, "fixtures", "qemu_tcg", name)
    if ENV["UPDATE_FIXTURES"] == "1"
      fail "UPDATE_FIXTURES=1 is refused under CI; regenerate fixtures locally and review the diff" if ENV["CI"]
      File.write(path, actual)
    end
    File.read(path)
  end

  let(:capture_path) {
    Class.new(VmPath) do
      attr_reader :writes

      def write(path, s)
        s += "\n" unless s.end_with?("\n")
        (@writes ||= {})[path] = s
      end
    end.new("vmtcg001")
  }

  let(:nics) { [VmSetup::Nic.new("fd10:9b0b:6b4b:8fbb::/64", "10.0.0.5/32", "nc5bn8tz4r0", "52:54:00:12:34:56", "10.0.0.1/32")] }
  let(:ubiblk_volume) {
    {"disk_index" => 0, "device_id" => "vmtcg001_0", "encrypted" => true, "size_gib" => 20,
     "vhost_block_backend_version" => "v0.4.2", "num_queues" => 2, "queue_size" => 64}
  }
  let(:service) { "/etc/systemd/system/vmtcg001.service" }

  before do
    stub_const("Arch", ArchClass.new(:x64))
    # Emulated hosts have no cloud-hypervisor and no CH firmware.
    stub_const("CloudHypervisor::Version::INSTALLED", {}.freeze)
    stub_const("CloudHypervisor::Firmware::INSTALLED", {}.freeze)
  end

  def new_setup(**kwargs)
    described_class.new("vmtcg001", hypervisor: "qemu", accel: "tcg", **kwargs)
  end

  def install(vm_setup, *args)
    allow(vm_setup).to receive(:vp).and_return(capture_path)
    expect(vm_setup).not_to receive(:cpu_vendor)
    expect(vm_setup).to receive(:_run_command).with("systemctl daemon-reload")
    vm_setup.install_systemd_unit(*args)
    capture_path.writes
  end

  it "writes the TCG unit without hugepages" do
    writes = install(new_setup(hugepages: false), 2, "1:2:1:1", 2, [ubiblk_volume], nics, [], "system.slice", 200, "ubuntu-noble")
    expect(writes[service]).to eq fixture("tcg_unit.service", writes[service])
  end

  it "writes the TCG unit with hugepages" do
    writes = install(new_setup, 2, "1:2:1:1", 2, [ubiblk_volume], nics, [], "system.slice", 200, "ubuntu-noble")
    expect(writes[service]).to eq fixture("tcg_unit_hugepages.service", writes[service])
  end

  it "writes the TCG unit for 4 vCPUs with 4 network queue pairs" do
    writes = install(new_setup(hugepages: false), 4, "1:4:1:1", 4, [ubiblk_volume], nics, [], "standard.slice", 400, "ubuntu-noble")
    expect(writes[service]).to eq fixture("tcg_unit_4vcpu.service", writes[service])
    expect(writes[service]).to include("queues=4,vhost=off")
  end

  it "never asks KVM for anything" do
    unit = install(new_setup(hugepages: false), 2, "1:2:1:1", 2, [ubiblk_volume], nics, [], "system.slice", 0, "ubuntu-noble")[service]
    expect(unit).not_to match(/kvm|vhost=on|-cpu host|\/opt\/fw|CLOUDHV|-daemonize/)
    expect(unit).not_to include("MemoryDenyWriteExecute")
  end

  it "writes the dnsmasq unit unchanged" do
    writes = install(new_setup(hugepages: false), 2, "1:2:1:1", 2, [ubiblk_volume], nics, [], "system.slice", 0, "ubuntu-noble")
    expect(writes["/etc/systemd/system/vmtcg001-dnsmasq.service"]).to eq File.read(File.join(__dir__, "fixtures", "golden", "ch_dnsmasq.service")).gsub("vmgold01", "vmtcg001").sub("standard-gold.slice", "system.slice")
  end

  it "refuses arm64 hosts" do
    stub_const("Arch", ArchClass.new(:arm64))
    vm_setup = new_setup
    allow(vm_setup).to receive(:vp).and_return(capture_path)
    expect { vm_setup.install_systemd_unit(2, "1:2:1:1", 2, [ubiblk_volume], nics, [], "system.slice", 0, "ubuntu-noble") }.to raise_error("emulated hosts support x86_64 only")
  end

  it "refuses PCI passthrough" do
    vm_setup = new_setup
    allow(vm_setup).to receive(:vp).and_return(capture_path)
    expect { vm_setup.install_systemd_unit(2, "1:2:1:1", 2, [ubiblk_volume], nics, [["c1:00.0", "17"]], "system.slice", 0, "ubuntu-noble") }.to raise_error("PCI passthrough is not available on emulated hosts")
  end

  it "sizes MemoryMax as guest RAM plus the unit overhead" do
    expect(QemuTcg.hardening("vmtcg001", 4)).to include("MemoryMax=#{4096 + QemuTcg::UNIT_OVERHEAD_MIB}M\n")
  end

  describe "#prep" do
    it "lays out run/ and serial.log before writing the unit" do
      vm_setup = new_setup(hugepages: false)
      expect(vm_setup).to receive(:check_emulated_home).ordered
      expect(vm_setup).to receive(:cloudinit).ordered
      expect(vm_setup).to receive(:setup_networking)
      expect(vm_setup).to receive(:storage)
      expect(vm_setup).to receive(:hugepages)
      expect(vm_setup).to receive(:prepare_gpus)
      expect(vm_setup).to receive(:emulated_layout).ordered
      expect(vm_setup).to receive(:install_systemd_unit).ordered
      expect(vm_setup).to receive(:start_systemd_unit).ordered
      expect(vm_setup).to receive(:update_via_routes)

      vm_setup.prep(
        "user", ["key"], nics, "fddf::/79", "", "10.0.0.0/31", 2, "1:2:1:1", 2,
        false, [ubiblk_volume], {}, nil, [], "ubuntu-noble", "10.0.0.2", "system.slice", 200, 0, nil, false, nil,
      )
    end

    it "refuses before changing anything when the home is not root-owned" do
      vm_setup = new_setup(hugepages: false)
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(instance_double(File::Stat, directory?: true, uid: 1001, mode: 0o40755))
      expect(vm_setup).not_to receive(:cloudinit)
      expect(vm_setup).not_to receive(:_run_command)
      expect {
        vm_setup.prep(
          "user", ["key"], nics, "fddf::/79", "", "10.0.0.0/31", 2, "1:2:1:1", 2,
          false, [ubiblk_volume], {}, nil, [], "ubuntu-noble", "10.0.0.2", "system.slice", 200, 0, nil, false, nil,
        )
      }.to raise_error("emulated VMs need /vm/vmtcg001 to be a root-owned directory the VM user cannot write")
    end
  end

  describe "#check_emulated_home" do
    let(:vm_setup) { new_setup }
    let(:message) { "emulated VMs need /vm/vmtcg001 to be a root-owned directory the VM user cannot write" }

    def home_stat(directory: true, uid: 0, mode: 0o40750)
      instance_double(File::Stat, directory?: directory, uid: uid, mode: mode)
    end

    it "accepts a root:<vm> 0750 home" do
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(home_stat)
      expect { vm_setup.check_emulated_home }.not_to raise_error
    end

    it "refuses a home owned by the VM user, as adduser creates it" do
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(home_stat(uid: 1001, mode: 0o40755))
      expect { vm_setup.check_emulated_home }.to raise_error(message)
    end

    it "refuses a group-writable or world-writable root-owned home" do
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(home_stat(mode: 0o40770))
      expect { vm_setup.check_emulated_home }.to raise_error(message)
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(home_stat(mode: 0o40757))
      expect { vm_setup.check_emulated_home }.to raise_error(message)
    end

    it "refuses a symlinked or missing home" do
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(home_stat(directory: false))
      expect { vm_setup.check_emulated_home }.to raise_error(message)
      expect(File).to receive(:lstat).with("/vm/vmtcg001").and_raise(Errno::ENOENT)
      expect { vm_setup.check_emulated_home }.to raise_error(message)
    end
  end

  describe "#emulated_layout" do
    let(:vm_setup) { new_setup }

    before { expect(vm_setup).to receive(:check_emulated_home) }

    def lstat(path, result)
      if result.is_a?(Class)
        expect(File).to receive(:lstat).with(path).and_raise(result)
      else
        expect(File).to receive(:lstat).with(path).and_return(result)
      end
    end

    it "makes run/ private to the VM user and serial.log root-owned" do
      lstat("/vm/vmtcg001/run", Errno::ENOENT)
      lstat("/vm/vmtcg001/serial.log", Errno::ENOENT)
      expect(vm_setup).to receive(:_run_command).with("install", "-d", "-o", "vmtcg001", "-g", "vmtcg001", "-m", "0700", "/vm/vmtcg001/run").ordered
      expect(vm_setup).to receive(:_run_command).with("install", "-o", "root", "-g", "vmtcg001", "-m", "0660", File::NULL, "/vm/vmtcg001/serial.log").ordered
      vm_setup.emulated_layout
    end

    it "keeps an existing serial.log, so a running QEMU's file stays the visible one" do
      lstat("/vm/vmtcg001/run", instance_double(File::Stat, directory?: true))
      lstat("/vm/vmtcg001/serial.log", instance_double(File::Stat, file?: true))
      expect(vm_setup).to receive(:_run_command).with("install", "-d", "-o", "vmtcg001", "-g", "vmtcg001", "-m", "0700", "/vm/vmtcg001/run").ordered
      expect(vm_setup).to receive(:_run_command).with("chown", "root:vmtcg001", "/vm/vmtcg001/serial.log").ordered
      expect(vm_setup).to receive(:_run_command).with("chmod", "0660", "/vm/vmtcg001/serial.log").ordered
      expect(vm_setup).not_to receive(:_run_command).with("install", "-o", "root", any_args)
      vm_setup.emulated_layout
    end

    it "refuses a run/ that is a symlink" do
      lstat("/vm/vmtcg001/run", instance_double(File::Stat, directory?: false))
      expect(vm_setup).not_to receive(:_run_command)
      expect { vm_setup.emulated_layout }.to raise_error("/vm/vmtcg001/run is not a directory")
    end

    it "refuses a serial.log that is a symlink" do
      lstat("/vm/vmtcg001/run", Errno::ENOENT)
      lstat("/vm/vmtcg001/serial.log", instance_double(File::Stat, file?: false))
      expect(vm_setup).to receive(:_run_command).with("install", "-d", "-o", "vmtcg001", "-g", "vmtcg001", "-m", "0700", "/vm/vmtcg001/run")
      expect { vm_setup.emulated_layout }.to raise_error("/vm/vmtcg001/serial.log is not a regular file")
    end
  end

  describe "actions after prep on a host without cloud-hypervisor" do
    let(:vm_setup) { new_setup(hugepages: false) }

    # Both rely on run/ and serial.log from prep surviving on disk, and
    # check the home first because they write into it as root.
    it "recreates unpersisted state after a host reboot without relaying out run/ or serial.log" do
      expect(vm_setup).not_to receive(:emulated_layout)
      expect(vm_setup).to receive(:check_emulated_home).ordered
      expect(vm_setup).to receive(:setup_networking).with(true, "fddf::/79", "", "10.0.0.0/31", nics, false, "10.0.0.2", multiqueue: true)
      expect(vm_setup).to receive(:hugepages).with(2)
      expect(vm_setup).to receive(:storage).with([ubiblk_volume], {}, false)
      expect(vm_setup).to receive(:prepare_gpus).with([], nil)
      expect(vm_setup).to receive(:start_systemd_unit)
      expect(vm_setup).to receive(:update_via_routes).with(nics)
      expect {
        vm_setup.recreate_unpersisted("fddf::/79", "", "10.0.0.0/31", nics, 2, false, [ubiblk_volume], {}, "10.0.0.2", [], "system.slice", 0, nil, multiqueue: true)
      }.not_to raise_error
    end

    it "reassigns IPv6 without relaying out run/ or serial.log" do
      expect(vm_setup).not_to receive(:emulated_layout)
      expect(vm_setup).to receive(:check_emulated_home).ordered
      expect(vm_setup).to receive(:cloudinit).ordered
      expect(vm_setup).to receive(:setup_networking)
      expect(vm_setup).to receive(:hugepages)
      expect(vm_setup).to receive(:storage)
      expect(vm_setup).to receive(:install_systemd_unit)
      expect(vm_setup).to receive(:start_systemd_unit)
      expect(vm_setup).to receive(:update_via_routes)
      expect {
        vm_setup.reassign_ip6("user", ["key"], nics, "fddf::/79", "", "10.0.0.0/31", 2, "1:2:1:1", 2,
          false, [ubiblk_volume], {}, nil, [], "ubuntu-noble", "10.0.0.2", "system.slice", 200, 0, false, nil)
      }.not_to raise_error
    end
  end

  describe "the hardening pinned before every start" do
    let(:golden) { File.read(File.join(__dir__, "fixtures", "qemu_tcg", "tcg_unit.service")) }

    it "accepts each golden unit, whose hardening includes ProtectSystem=strict" do
      %w[tcg_unit.service tcg_unit_hugepages.service tcg_unit_4vcpu.service].each do |name|
        expect(QemuTcg.check_unit!(File.read(File.join(__dir__, "fixtures", "qemu_tcg", name)), "vmtcg001")).to be_nil
      end
      expect(QemuTcg.required_settings("vmtcg001")).to include("ProtectSystem=strict", "ReadWritePaths=/vm/vmtcg001", "User=vmtcg001", "CapabilityBoundingSet=")
      expect(QemuTcg.required_settings("vmtcg001") - golden.lines.map(&:strip)).to eq []
    end

    it "refuses a unit that lacks any required setting" do
      QemuTcg.required_settings("vmtcg001").each do |line|
        unit = golden.lines.reject { |l| l.strip == line }.join
        expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks #{line}; refusing to start it")
      end
    end

    it "refuses a later line or drop-in that overrides a required setting" do
      unit = golden + "# /etc/systemd/system/vmtcg001.service.d/override.conf\n[Service]\nProtectSystem=false\nUser=root\n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 overrides ProtectSystem=false, User=root; refusing to start it")
      unit = golden + "[Service]\nCapabilityBoundingSet=CAP_SYS_ADMIN\nNoNewPrivileges=yes\n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 overrides CapabilityBoundingSet=CAP_SYS_ADMIN; refusing to start it")
    end

    it "refuses a unit without MemoryMax, tcg or the QEMU sandbox" do
      expect { QemuTcg.check_unit!(golden.sub(/^MemoryMax=.*\n/, ""), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets no MemoryMax; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("-accel tcg,", "-accel kvm,"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks -accel tcg,thread=multi,tb-size=256; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub(/^-sandbox .*\n/, ""), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks -sandbox #{QemuTcg::SANDBOX}; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("ExecStart=qemu-system-x86_64", "ExecStart=/tmp/qemu"), "vmtcg001") }.to raise_error(/\Aemulated unit of vmtcg001 sets ExecStart=\/tmp\/qemu  -name vmtcg001 .* -sandbox on,\S+; refusing to start it\z/)
      expect { QemuTcg.check_unit!(golden.sub("-machine q35", "-machine q35,accel=kvm"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks -accel tcg,thread=multi,tb-size=256; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("-machine q35 \\\n", "-machine q35 \\\n-accel kvm \\\n"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks -accel tcg,thread=multi,tb-size=256; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("-machine q35 \\\n", "-machine q35 \\\n-sandbox off \\\n"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 lacks -sandbox #{QemuTcg::SANDBOX}; refusing to start it")
    end

    it "refuses a unit without its Slice or ExecStart, or with a MemoryMax or Slice of another shape" do
      expect { QemuTcg.check_unit!(golden.sub(/^Slice=.*\n/, ""), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets no Slice; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub(/^ExecStart=.*?\n\n/m, "\n"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets no ExecStart; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("MemoryMax=2560M", "MemoryMax=infinity"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets MemoryMax=infinity; refusing to start it")
      expect { QemuTcg.check_unit!(golden.sub("Slice=system.slice", "Slice=-"), "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets Slice=-; refusing to start it")
    end

    it "refuses a drop-in that sets a key again, as systemd would apply its last value or add it up" do
      {
        "MemoryMax=infinity" => "MemoryMax",
        "MemoryMax=" => "MemoryMax",
        "ExecStart=\nExecStart=qemu-system-x86_64 -accel tcg,thread=multi,tb-size=256 -sandbox #{QemuTcg::SANDBOX}" => "ExecStart",
        "CPUQuota=100%" => "CPUQuota",
        "NoNewPrivileges=yes" => "NoNewPrivileges",
      }.each do |dropin, key|
        unit = golden + "\n# /etc/systemd/system/vmtcg001.service.d/override.conf\n[Service]\n#{dropin}\n"
        expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 repeats #{key}; refusing to start it")
      end
    end

    it "reads keys and values with the whitespace systemd strips" do
      unit = golden + "[Service]\n  User = root\nProtectSystem =false\n\tCapabilityBoundingSet= CAP_SYS_ADMIN \n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 overrides User=root, ProtectSystem=false, CapabilityBoundingSet=CAP_SYS_ADMIN; refusing to start it")
    end

    it "refuses any other command before QEMU, such as one run outside the confinement" do
      unit = golden + "[Service]\nExecStartPre=+/bin/sh -c id\n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 overrides ExecStartPre=+/bin/sh -c id; refusing to start it")
    end

    it "refuses keys and sections the generated unit does not have" do
      unit = golden + "[Service]\nExecStartPost=+/bin/sh\nBindPaths=/\nAmbientCapabilities=CAP_SYS_ADMIN\n[Unit]\nJoinsNamespaceOf=other.service\n[Install]\nWantedBy=multi-user.target\n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets [Service] ExecStartPost=+/bin/sh, [Service] BindPaths=/, [Service] AmbientCapabilities=CAP_SYS_ADMIN, [Unit] JoinsNamespaceOf=other.service, [Install] WantedBy=multi-user.target, which it may not carry; refusing to start it")
      expect { QemuTcg.check_unit!("User=root\n" + golden, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 sets [] User=root, which it may not carry; refusing to start it")
      expect { QemuTcg.check_unit!(golden + "[Service]\nUser\n", "vmtcg001") }.to raise_error("emulated unit of vmtcg001 has a line systemd cannot assign, User; refusing to start it")
    end

    it "joins continuation lines and skips comments as systemd does" do
      unit = "[Service]\nA=b \\\n# a comment\n; another\nc\nD=e\\\\\n\nF=g \\"
      expect(QemuTcg.assignments(unit, "vmtcg001")).to eq [["Service", "A", "b  c"], ["Service", "D", "e\\\\"], ["Service", "F", "g"]]
      unit = golden + "[Service]\nKillSignal=SIGKILL \\\n# hidden?\nUser=root\n"
      expect { QemuTcg.check_unit!(unit, "vmtcg001") }.to raise_error("emulated unit of vmtcg001 repeats KillSignal; refusing to start it")
    end

    describe "#start_systemd_unit and #restart_systemd_unit" do
      let(:vm_setup) { new_setup }

      def unit_stat(file: true, uid: 0, mode: 0o100644)
        instance_double(File::Stat, file?: file, uid: uid, mode: mode)
      end

      it "start or restart the unit as systemd loaded it, drop-ins included, once it passes" do
        %w[start restart].each do |action|
          expect(vm_setup).to receive(:check_emulated_home).ordered
          expect(File).to receive(:lstat).with(service).and_return(unit_stat).ordered
          expect(vm_setup).to receive(:_run_command).with("systemctl", "daemon-reload").ordered
          expect(vm_setup).to receive(:_run_command).with("systemctl", "cat", "--", "vmtcg001.service").and_return(golden).ordered
          expect(vm_setup).to receive(:_run_command).with("systemctl", action, "vmtcg001").ordered
          vm_setup.public_send(:"#{action}_systemd_unit")
        end
      end

      it "refuses a unit file that is missing, a symlink, or writable by others than root" do
        [Errno::ENOENT, unit_stat(file: false), unit_stat(uid: 1001), unit_stat(mode: 0o100664)].each do |stat|
          expect(vm_setup).to receive(:check_emulated_home)
          if stat.is_a?(Class)
            expect(File).to receive(:lstat).with(service).and_raise(stat)
          else
            expect(File).to receive(:lstat).with(service).and_return(stat)
          end
          expect(vm_setup).not_to receive(:_run_command)
          expect { vm_setup.start_systemd_unit }.to raise_error("#{service} must be a regular file only root can write; refusing to start vmtcg001")
        end
      end

      it "never starts a unit that lost its hardening" do
        expect(vm_setup).to receive(:check_emulated_home)
        expect(File).to receive(:lstat).with(service).and_return(unit_stat)
        expect(vm_setup).to receive(:_run_command).with("systemctl", "daemon-reload")
        expect(vm_setup).to receive(:_run_command).with("systemctl", "cat", "--", "vmtcg001.service").and_return(golden.sub("ProtectSystem=strict\n", ""))
        expect(vm_setup).not_to receive(:_run_command).with("systemctl", "restart", "vmtcg001")
        expect { vm_setup.restart_systemd_unit }.to raise_error("emulated unit of vmtcg001 lacks ProtectSystem=strict; refusing to start it")
      end

      it "refuses a home the VM user could write before reading the unit" do
        expect(File).to receive(:lstat).with("/vm/vmtcg001").and_return(instance_double(File::Stat, directory?: true, uid: 1001, mode: 0o40755))
        expect(vm_setup).not_to receive(:_run_command)
        expect { vm_setup.start_systemd_unit }.to raise_error("emulated VMs need /vm/vmtcg001 to be a root-owned directory the VM user cannot write")
      end
    end
  end
end
