# frozen_string_literal: true

require_relative "../../common/lib/util"
require_relative "../../common/lib/network"

require "etc"
require "fileutils"
require "netaddr"
require "json"
require "openssl"
require "base64"
require "uri"
require "shellwords"
require_relative "vm_path"
require_relative "cloud_hypervisor"
require_relative "storage_volume"
require_relative "byoh_egress_nat"
require_relative "qemu_tcg"
require_relative "container_setup"
require_relative "container_disk"
require_relative "container_idmap"
require_relative "boot_image"
require_relative "pvm_guest_kernel"
require_relative "csum_guard_setup"

class VmSetup
  Nic = Struct.new(:net6, :net4, :tap, :mac, :private_ipv4_gateway)

  ACCELS = [nil, "kvm", "tcg"].freeze

  # accel is "tcg" only for VMs on emulated hosts (hosts without KVM), which
  # run under QEMU's software translator. nil and "kvm" both mean hardware
  # virtualization, as on every other host.
  #
  # hypervisor "lxc" is a system container on a container host
  # (ContainerSetup); container holds its options ("nested_userns",
  # "guest_firewall").
  #
  # pvm is set only for VMs on PVM hosts (docs/byoh/NO_KVM.md section
  # 6.7): {"kernel_sha256", "root"}, the guest kernel (PvmGuestKernel)
  # cloud-hypervisor boots directly instead of firmware, and the boot
  # image's root device.
  #
  # byoh_ula_route is set only for VMs on BYOH hosts with a ULA IPv6
  # network (docs/byoh/NETWORKING.md section 7): the ULA CIDR the VM's
  # namespace routes back to the host, besides 2000::/3.
  def initialize(vm_name, hugepages: true, hypervisor: "ch", ch_version: nil, firmware_version: nil, append_serial_console: false, egress_nat4: nil, byoh_host: false, accel: nil, container: nil, pvm: nil, byoh_ula_route: nil)
    fail "unsupported accel #{accel.inspect}" unless ACCELS.include?(accel)
    fail "accel tcg needs hypervisor qemu, not #{hypervisor}" if accel == "tcg" && hypervisor != "qemu"
    fail "container VMs need hypervisor lxc, not #{hypervisor}" if container && hypervisor != "lxc"
    check_pvm_params(pvm, hypervisor, hugepages, append_serial_console) if pvm

    @vm_name = vm_name
    @hugepages = hugepages
    @hypervisor = hypervisor
    @ch_version_name = ch_version
    @firmware_version_name = firmware_version
    @append_serial_console = append_serial_console
    @egress_nat4 = egress_nat4&.transform_keys(&:to_sym)
    @byoh_host = byoh_host
    @accel = accel
    @container = container
    @pvm = pvm
    @byoh_ula_route = byoh_ula_route && byoh_ula_network(byoh_ula_route)
  end

  # The canonical form of a byoh_ula_route value. NetAddr would silently
  # clear host bits ("fd00:feed::1/48" parses as fd00:feed::/48), so a
  # value that is not its own network address is refused rather than
  # widened.
  def byoh_ula_network(cidr)
    net = NetAddr::IPv6Net.parse(cidr)
    fail "byoh_ula_route #{cidr} has host bits set" unless NetAddr::IPv6.parse(cidr.split("/").first).addr == net.network.addr
    net.to_s
  end

  # Whether the host masquerades the VM's IPv4 egress (ByohEgressNat). Only
  # BYOH hosts ask for it, for VMs without an internet-facing IPv4.
  def host_nat? = !!@egress_nat4

  # The params of a VM's prep.json. The delete actions historically did not
  # need them, so a delete whose prep.json is already gone gets {}.
  def self.read_params(vm_name, action)
    JSON.parse(File.read(VmPath.new(vm_name).prep_json))
  rescue Errno::ENOENT
    raise unless action.start_with?("delete")
    {}
  end

  # The VmSetup that bin/setup-vm drives, built from prep.json params. Keys
  # absent from older prep.json files keep their cloud-hypervisor defaults.
  def self.from_params(vm_name, params)
    new(vm_name,
      hugepages: params.fetch("hugepages", true),
      hypervisor: params.fetch("hypervisor", "ch"),
      ch_version: params["ch_version"],
      firmware_version: params["firmware_version"],
      append_serial_console: params.fetch("append_serial_console", false),
      egress_nat4: params.fetch("egress_nat4", nil),
      byoh_host: params.fetch("byoh_host", false),
      accel: params["accel"],
      container: params["container"],
      pvm: params["pvm"],
      byoh_ula_route: params["byoh_ula_route"])
  end

  # Whether the VM runs under QEMU's software translator (an emulated host).
  def emulated? = @accel == "tcg"

  # Whether the VM is a system container (a container host).
  def container? = @hypervisor == "lxc"

  # Whether the VM boots a PVM guest kernel on a PVM host.
  def pvm? = !@pvm.nil?

  PVM_ROOT_FORMAT = %r{\A/dev/vd[a-z][0-9]*\z}
  PVM_MIN_CH = "46.0"
  PVM_CONSOLES = %w[ttyS0 hvc0].freeze
  # What a PVM host must show before any PVM VM starts there. With
  # pti=off, a CPU that Meltdown affects would let guests read host
  # memory; registration refuses such CPUs (ByohVirtLadder.pvm_refusal),
  # and this keeps a moved disk or a changed microcode from slipping by.
  MELTDOWN = "/sys/devices/system/cpu/vulnerabilities/meltdown"
  CMDLINE = "/proc/cmdline"
  KVM_DEVICE = "/dev/kvm"

  private def check_pvm_params(pvm, hypervisor, hugepages, append_serial_console)
    fail "pvm VMs need hypervisor ch, not #{hypervisor}" unless hypervisor == "ch"
    fail "pvm VMs run without hugepages" if hugepages
    # The serial console goes to serial.log through cloud-hypervisor
    # (build_ch_service), whichever console the guest kernel has.
    fail "pvm VMs cannot append the serial console to the unit's output" if append_serial_console
    fail "pvm needs kernel_sha256 as 64 lowercase hex digits" unless PvmGuestKernel::SHA256_FORMAT.match?(pvm["kernel_sha256"].to_s)
    fail "pvm needs root as a virtio-blk device such as /dev/vda1, not #{pvm["root"].inspect}" unless PVM_ROOT_FORMAT.match?(pvm["root"].to_s)
  end

  def pvm_kernel_dir = File.join("/", PvmGuestKernel::DIR, @pvm.fetch("kernel_sha256"))

  def pvm_vmlinux = File.join(pvm_kernel_dir, "vmlinux")

  # The console the guest kernel's config gives it (PvmGuestKernel), read
  # from the meta.json of its download.
  def pvm_console
    @pvm_console ||= begin
      meta_path = File.join(pvm_kernel_dir, "meta.json")
      meta = begin
        JSON.parse(File.read(meta_path))
      rescue Errno::ENOENT, JSON::ParserError
        fail "the PVM guest kernel #{@pvm["kernel_sha256"]} is not downloaded on this host (#{meta_path}); run download-pvm-guest-kernel"
      end
      fail "#{meta_path} is for another kernel" unless meta.is_a?(Hash) && meta["sha256"] == @pvm["kernel_sha256"]
      console = meta["console"]
      fail "#{meta_path} has an unknown console #{console.inspect}" unless PVM_CONSOLES.include?(console)
      console
    end
  end

  # Fail before any host state changes when a PVM VM would start on a
  # host that cannot run it safely: the PVM kernel booted with pti=off on
  # a CPU Meltdown does not affect, with kvm_pvm's /dev/kvm usable by the
  # kvm group only, and the guest kernel downloaded.
  def check_pvm_host
    if Gem::Version.new(ch_version.version) < Gem::Version.new(PVM_MIN_CH)
      fail "pvm VMs need cloud-hypervisor #{PVM_MIN_CH} or later, not #{ch_version.version}"
    end
    fail "the PVM guest kernel #{pvm_vmlinux} is missing" unless File.file?(pvm_vmlinux)
    pvm_console

    meltdown = begin
      File.read(MELTDOWN).strip
    rescue Errno::ENOENT
      "unknown (no #{MELTDOWN})"
    end
    fail "refusing to start a pvm VM: #{MELTDOWN} says #{meltdown.inspect}, not \"Not affected\"" unless meltdown == "Not affected"
    fail "refusing to start a pvm VM: the host kernel did not boot with pti=off (#{CMDLINE}); it is not the PVM kernel" unless File.read(CMDLINE).split.include?("pti=off")

    stat = begin
      File.stat(KVM_DEVICE)
    rescue Errno::ENOENT
      fail "refusing to start a pvm VM: #{KVM_DEVICE} is missing; is kvm_pvm loaded?"
    end
    group = begin
      Etc.getgrgid(stat.gid).name
    rescue ArgumentError
      stat.gid.to_s
    end
    unless stat.chardev? && stat.mode & 0o7777 == 0o660 && group == "kvm"
      fail "refusing to start a pvm VM: #{KVM_DEVICE} must be a character device of mode 0660 and group kvm, not #{format("%04o", stat.mode & 0o7777)} group #{group}"
    end
  end

  def container_setup
    @container_setup ||= ContainerSetup.new(@vm_name,
      nested_userns: @container&.fetch("nested_userns", false) || false,
      guest_firewall: @container&.fetch("guest_firewall", false) || false)
  end

  # The container's id slot (ContainerIdmap): allocated by prep, read back
  # by every later action.
  def container_slot
    @container_slot ||= ContainerIdmap.slot(@vm_name) || fail("#{@vm_name} has no container id slot; prep it first")
  end

  # The container's disk: its only writable volume.
  def container_disk(storage_params)
    volumes = storage_params.reject { _1["read_only"] }
    fail "container VMs have exactly one disk, not #{volumes.size}" unless volumes.size == 1
    ContainerDisk.new(@vm_name, volumes.first, container_slot)
  end

  # What a container VM cannot have, refused before the host changes.
  def check_container(nics, swap_size_bytes, pci_devices)
    fail "container VMs have exactly one network interface, not #{nics.size}" unless nics.size == 1
    fail "container VMs cannot have swap" if swap_size_bytes
    fail "container VMs cannot have PCI devices" unless pci_devices.empty?
  end

  # The cloud-hypervisor binary and firmware are looked up only when a
  # cloud-hypervisor unit is written, so the actions that never start
  # cloud-hypervisor (delete, restart) work on hosts without it, such as
  # emulated hosts.
  def ch_version
    @ch_version ||= CloudHypervisor::Version[@ch_version_name] || no_valid_ch_version
  end

  def firmware_version
    @firmware_version ||= CloudHypervisor::Firmware[@firmware_version_name] || no_valid_firmware_version
  end

  # Fail before any host state changes when a cloud-hypervisor VM is set
  # up on a host without the requested cloud-hypervisor or firmware.
  private def check_ch_installed
    return unless @hypervisor == "ch"

    ch_version
    # A PVM VM boots its guest kernel directly, with no firmware.
    return check_pvm_host if pvm?

    firmware_version
  end

  private def no_valid_ch_version
    raise("no valid cloud hypervisor version")
  end

  private def no_valid_firmware_version
    raise("no valid cloud hypervisor firmware version")
  end

  def vp
    @vp ||= VmPath.new(@vm_name)
  end

  def prep(unix_user, public_keys, nics, gua, ip4, local_ip4, max_vcpus, cpu_topology,
    mem_gib, ndp_needed, storage_params, storage_secrets, swap_size_bytes, pci_devices,
    boot_image, dns_ipv4, slice_name, cpu_percent_limit, cpu_burst_percent_limit,
    init_script, ipv6_disabled, gpu_partition_id)

    check_ch_installed
    check_emulated_home if emulated?
    if container?
      check_container(nics, swap_size_bytes, pci_devices)
      @container_slot = ContainerIdmap.allocate(@vm_name)
    end
    cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled: ipv6_disabled, ip4: ip4, init_script: init_script)
    network_thread = Thread.new do
      setup_networking(false, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: max_vcpus > 1)
    end
    storage_thread = Thread.new do
      storage(storage_params, storage_secrets, true)
    end
    [network_thread, storage_thread].each(&:join)
    hugepages(mem_gib)
    prepare_gpus(pci_devices, gpu_partition_id)
    emulated_layout if emulated?
    install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    start_systemd_unit
    # A container's tap exists only once LXC created it; its network hook
    # sets the routes (container_net_up).
    update_via_routes(nics) unless container?

    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  # Files QEMU writes on an emulated host. The QMP socket lives in run/,
  # which only the VM user can enter, so another VM's user cannot reach
  # it. serial.log is owned by root and only group-writable by the VM
  # user, so QEMU can write it. QEMU cannot unlink, rename or replace
  # serial.log or run/ only because the home is root-owned, which
  # check_emulated_home enforces rather than assumes.
  #
  # Both are kept when they already exist: prep re-runs after a failure
  # that may come after QEMU started, and replacing serial.log then would
  # leave QEMU writing to an unlinked file.
  def emulated_layout
    check_emulated_home
    run_stat = lstat_or_nil(vp.run_dir)
    fail "#{vp.run_dir} is not a directory" if run_stat && !run_stat.directory?
    r "install", "-d", "-o", @vm_name, "-g", @vm_name, "-m", "0700", vp.run_dir

    if (log_stat = lstat_or_nil(vp.serial_log))
      fail "#{vp.serial_log} is not a regular file" unless log_stat.file?
      r "chown", "root:#{@vm_name}", vp.serial_log
      r "chmod", "0660", vp.serial_log
    else
      r "install", "-o", "root", "-g", @vm_name, "-m", "0660", File::NULL, vp.serial_log
    end
  end

  # QEMU's TCG is no security boundary, so an emulated VM's home must be a
  # real directory owned by root and not writable by the VM user
  # (root:<vm> 0750). Otherwise the VM uid could swap serial.log, run/,
  # prep.json or dnsmasq.conf for symlinks that root later follows.
  def check_emulated_home
    stat = lstat_or_nil(vp.home_dir)
    unless stat&.directory? && stat.uid == 0 && stat.mode & 0o022 == 0
      fail "emulated VMs need #{vp.home_dir} to be a root-owned directory the VM user cannot write"
    end
  end

  private def lstat_or_nil(path)
    File.lstat(path)
  rescue Errno::ENOENT
    nil
  end

  def recreate_unpersisted(gua, ip4, local_ip4, nics, mem_gib, ndp_needed, storage_params,
    storage_secrets, dns_ipv4, pci_devices, slice_name, cpu_burst_percent_limit, gpu_partition_id, multiqueue:)

    check_ch_installed
    check_emulated_home if emulated?
    setup_networking(true, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: multiqueue)
    hugepages(mem_gib)
    storage(storage_params, storage_secrets, false)
    prepare_gpus(pci_devices, gpu_partition_id)
    start_systemd_unit
    update_via_routes(nics) unless container?

    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def restart(slice_name, cpu_burst_percent_limit)
    check_ch_installed
    restart_systemd_unit
    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def apply_storage_io_limits(storage_params)
    storage_params.each do |params|
      next unless params["boost_io_until_caught_up"]
      StorageVolume.new(@vm_name, params).apply_io_limits
    end
  end

  def reassign_ip6(unix_user, public_keys, nics, gua, ip4, local_ip4, max_vcpus, cpu_topology,
    mem_gib, ndp_needed, storage_params, storage_secrets, swap_size_bytes, pci_devices, boot_image,
    dns_ipv4, slice_name, cpu_percent_limit, cpu_burst_percent_limit, ipv6_disabled, init_script)

    check_ch_installed
    check_emulated_home if emulated?
    cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled: ipv6_disabled, ip4: ip4, init_script: init_script)
    setup_networking(false, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue: max_vcpus > 1)
    hugepages(mem_gib)
    storage(storage_params, storage_secrets, false)
    install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    start_systemd_unit
    update_via_routes(nics) unless container?
    enable_bursting(slice_name, cpu_burst_percent_limit) unless cpu_burst_percent_limit == 0
  end

  def setup_networking(skip_persisted, gua, ip4, local_ip4, nics, ndp_needed, dns_ipv4, multiqueue:)
    ip4 = nil if ip4.empty?
    guest_ephemeral, clover_ephemeral = subdivide_network(NetAddr.parse_net(gua))
    check_ip4_not_local(ip4) if ip4 && @byoh_host

    if !skip_persisted
      # Write out guest-delegated and clover infrastructure address
      # ranges, designed around non-floating IPv6 networks bound to the
      # host.
      vp.write_guest_ephemeral(guest_ephemeral.to_s)
      vp.write_clover_ephemeral(clover_ephemeral.to_s)

      if ip4
        vm_sub = NetAddr::IPv4Net.parse(ip4)
        vp.write_public_ipv4(vm_sub.to_s)
        unblock_ip4(ip4)
      end
    end

    interfaces(nics, multiqueue)
    setup_veths_6(guest_ephemeral, clover_ephemeral, gua, ndp_needed)
    setup_taps_6(gua, nics, dns_ipv4) unless container?
    routes4(ip4, local_ip4, nics)
    ByohEgressNat.ensure_installed(**@egress_nat4, keep_existing: skip_persisted) if host_nat?
    write_nftables_conf(ip4, local_ip4, gua, nics)
    forwarding
  end

  # The host must route the VM's IPv4 to the VM, not own it. A cloud agent
  # that configures every address of the NIC on the host, such as
  # cloud-init on EC2 with secondary IPs or the GCP guest agent with alias
  # IP ranges, makes the host answer for the VM instead: its own sshd
  # takes the VM's SSH connections. Fail the setup with the reason rather
  # than start a VM nobody can reach. Only BYOH hosts run the check: on
  # other hosts the VM's IPv4 can be local by design (CheckIpReachability
  # puts pool addresses on lo), and their setup must stay unchanged.
  def check_ip4_not_local(ip4)
    address = NetAddr::IPv4Net.parse(ip4).network.to_s
    routes = begin
      JSON.parse(r("ip", "-j", "route", "get", address))
    rescue CommandFail
      # No route at all, as on a host without a default route: nothing
      # claims the address.
      return
    end
    return unless routes.any? { |route| route["type"] == "local" }

    fail "#{address} is a local address of this host, so the host answers for the VM. " \
      "Remove it from the host's interfaces (ip -br addr; ip route show table local) and stop the cloud agent " \
      "from adding it back (docs/byoh/NETWORKING.md section 9)."
  end

  def unblock_ip4(ip4)
    ip_net = NetAddr::IPv4Net.parse(ip4).network.to_s
    filename = "/etc/nftables.d/#{@vm_name}.conf"
    temp_filename = "#{filename}.tmp"
    File.open(temp_filename, File::RDWR | File::CREAT) do |f|
      f.flock(File::LOCK_EX | File::LOCK_NB)
      f.puts(<<-NFTABLES)
#!/usr/sbin/nft -f
add element inet drop_unused_ip_packets allowed_ipv4_addresses { #{ip_net} }
      NFTABLES
      File.rename(temp_filename, filename)
    end

    reload_nftables
  end

  def block_ip4
    rm_if_exists("/etc/nftables.d/#{@vm_name}.conf")
    reload_nftables
  end

  def reload_nftables
    r "systemctl reload nftables"
  end

  # Delete all traces of the VM.
  def purge
    purge_network
    purge_without_network
    purge_user
  end

  def purge_network
    block_ip4

    begin
      r "ip", "netns", "del", @vm_name
    rescue CommandFail => ex
      raise unless /Cannot remove namespace file ".*": No such file or directory/.match?(ex.stderr)
    end
  end

  def purge_without_network
    service = vp.systemd_service
    rm_if_exists(service)
    rm_if_exists(service + ".d")
    rm_if_exists(vp.dnsmasq_service)
    r "systemctl daemon-reload"

    purge_storage
    purge_prep_stdin
    unmount_hugepages
  end

  # The prep unit's stdin holds the storage KEKs. The unit deletes it once
  # read, but remove any copy left by a prep that never ran, by a write cut
  # short before its rename, or by the old daemonizer, which kept it on disk.
  def purge_prep_stdin
    [
      "/dev/shm/prep_#{@vm_name}.stdin",
      "/home/rhizome/var/proc/prep_#{@vm_name}.stdin",
    ].each { |path| [path, "#{path}.tmp"].each { |p| rm_if_exists(p) } }
  end

  def purge_user
    # Emulated VMs need a root-owned home (check_emulated_home). deluser is
    # not relied on to remove one, so it is removed explicitly.
    # Cloud-hypervisor hosts have homes owned by the VM user, so this never
    # runs there.
    remove_home = emulated? || root_owned_home?
    begin
      r "deluser", "--remove-home", @vm_name
    rescue CommandFail => ex
      raise unless /The user `.*' does not exist./.match?(ex.stderr)
    end
    remove_home_dir if remove_home
  end

  def root_owned_home?
    stat = lstat_or_nil(vp.home_dir)
    !!stat&.directory? && stat.uid == 0
  end

  # GNU rm walks the tree relative to open directory handles and never
  # follows symlinks, so the VM user cannot swap a directory in run/ for a
  # symlink halfway through and make root delete outside the home.
  def remove_home_dir
    r "rm", "-rf", "--one-file-system", "--", vp.home_dir
  end

  def purge_storage
    # prep.json doesn't exist, nothing more to do
    return if !File.exist?(vp.prep_json)

    storage_roots = []

    params = JSON.parse(File.read(vp.prep_json))
    return purge_container(params) if container?

    if params["gpu_partition_id"]
      pci_devices = params.fetch("pci_devices", [])
      gpus = pci_devices.select { _1[0].end_with? ".0" }
      gpus.each { |pci_dev| bind_driver(pci_dev[0], "nvidia") }
    end

    params["storage_volumes"].reject { _1["read_only"] }.each { |params|
      volume = StorageVolume.new(@vm_name, params)
      volume.purge_spdk_artifacts
      storage_roots.append(volume.storage_root)
    }

    storage_roots.each { |path|
      rm_if_exists(path)
    }
  end

  # Removes the container's disk and LXC files, then frees its id slot,
  # which ContainerDisk#purge keeps when files of the slot's ids remain.
  def purge_container(params)
    slot = ContainerIdmap.slot(@vm_name)
    params["storage_volumes"].reject { _1["read_only"] }.each { ContainerDisk.new(@vm_name, _1, slot || 0).purge }
    container_setup.purge
    ContainerIdmap.release(@vm_name)
  end

  def unmount_hugepages
    return unless @hugepages

    r "umount", vp.hugepages
  rescue CommandFail => ex
    raise unless /(no mount point specified)|(not mounted)|(No such file or directory)/.match?(ex.stderr)
  end

  def deactivate_gpu_partition
    return if !File.exist?(vp.prep_json)

    params = JSON.parse(File.read(vp.prep_json))

    if (gpu_partition_id = params["gpu_partition_id"])
      r("/usr/bin/fmpm", "-d", gpu_partition_id.to_s, expect: [0, 238])
    end
  end

  def hugepages(mem_gib)
    return unless @hugepages

    FileUtils.mkdir_p vp.hugepages
    FileUtils.chown @vm_name, @vm_name, vp.hugepages
    r "mount", "-t", "hugetlbfs", "-o", "uid=#{@vm_name},size=#{mem_gib}G", "nodev", vp.hugepages
  end

  def interfaces(nics, multiqueue)
    # We first delete the network namespace for idempotency. Instead
    # we could catch various exceptions for each command run, and if
    # the error message matches certain text, we could resume. But
    # the "ip link add" step generates the MAC addresses randomly,
    # which makes it unsuitable for error message matching. Deleting
    # and recreating the network namespace seems easier and safer.
    begin
      r "ip", "netns", "del", @vm_name
    rescue CommandFail => ex
      raise unless /Cannot remove namespace file ".*": No such file or directory/.match?(ex.stderr)
    end

    # After the above deletion, the vetho interface may still exist because the
    # namespace deletion does not handle related interface deletion
    # in an atomic way. The command returns success and the cleanup of the
    # vetho* interface may be done a little bit later. Here, we wait for the
    # interface to disappear before going ahead because the ip link add command
    # is not idempotent, either.
    5.times do
      if File.exist?("/sys/class/net/vetho#{@vm_name}")
        sleep 0.1
      else
        break
      end
    end

    r "ip", "netns", "add", @vm_name

    # A fresh netns has lo down, which makes the kernel silently drop
    # host-side test traffic to netns-local addresses (dnsmasq's listen
    # addresses): sendto succeeds, the packet vanishes, and nothing
    # shows in tcpdump.
    r "ip", "-n", @vm_name, "link", "set", "lo", "up"

    # Generate MAC addresses rather than letting Linux do it to avoid
    # a vexing bug whereby a freshly created link will, at least once,
    # spontaneously change its MAC address sometime soon after
    # creation, as caught by instrumenting reads of
    # /sys/class/net/vethi#{@vm_name}/address at two points in time.  The
    # result is a race condition that *sometimes* worked.
    r "ip", "link", "add", "vetho#{@vm_name}", "addr", gen_mac, "type", "veth", "peer", "name", "vethi#{@vm_name}", "addr", gen_mac, "netns", @vm_name
    # LXC creates a container's tap when the container starts.
    return if container?

    nics.each do |nic|
      cmd = ["ip", "-n", @vm_name, "tuntap", "add", "dev", nic.tap, "mode", "tap", "user", @vm_name]
      cmd.push("multi_queue", "vnet_hdr") if multiqueue
      r(*cmd)
      r "ip", "-n", @vm_name, "addr", "replace", nic.private_ipv4_gateway, "dev", nic.tap
    end

    # A no-op unless setup-csum-guard install has run on this host. Once it
    # has, every tap gets the guard, not only the multiqueue ones created
    # with vnet_hdr: the VMM enables vnet_hdr itself when it opens a tap.
    CsumGuardSetup.maybe_attach_vm(@vm_name, nics.map(&:tap))
  end

  def subdivide_network(net)
    prefix = net.netmask.prefix_len + 1
    halved = net.resize(prefix)
    [halved, halved.next_sib]
  end

  def setup_veths_6(guest_ephemeral, clover_ephemeral, gua, ndp_needed)
    # Routing: from host to subordinate.
    vethi_ll = mac_to_ipv6_link_local(r("ip", "netns", "exec", @vm_name, "cat", "/sys/class/net/vethi#{@vm_name}/address").chomp)
    r "ip", "link", "set", "dev", "vetho#{@vm_name}", "up"
    r "ip", "route", "replace", gua, "via", vethi_ll, "dev", "vetho#{@vm_name}"

    if ndp_needed
      main_device = default_route_device(r("ip -j route"))
      r "ip", "-6", "neigh", "add", "proxy", guest_ephemeral.nth(2).to_s, "dev", main_device
      r "ip", "-6", "neigh", "add", "proxy", clover_ephemeral.nth(0).to_s, "dev", main_device
    end

    # Accept clover traffic within the namespace (don't just let it
    # enter a default routing loop via forwarding)
    r "ip", "-n", @vm_name, "addr", "replace", clover_ephemeral.to_s, "dev", "vethi#{@vm_name}"

    # Routing: from subordinate to host.
    vetho_ll = mac_to_ipv6_link_local(File.read("/sys/class/net/vetho#{@vm_name}/address").chomp)
    r "ip", "-n", @vm_name, "link", "set", "dev", "vethi#{@vm_name}", "up"
    r "ip", "-n", @vm_name, "route", "replace", "2000::/3", "via", vetho_ll, "dev", "vethi#{@vm_name}"
    r "ip", "-n", @vm_name, "route", "replace", @byoh_ula_route, "via", vetho_ll, "dev", "vethi#{@vm_name}" if @byoh_ula_route
  end

  # cert_address: whether the guest gets the load balancer cert server's
  # address (CertServerSetup), which only a guest with the nft_bootcmd
  # guard (non-root users kept off it) may have.
  def setup_taps_6(gua, nics, dns_ipv4, cert_address: true)
    # Write out guest-delegated and clover infrastructure address
    # ranges, designed around non-floating IPv6 networks bound to the
    # host.
    guest_ephemeral, _ = subdivide_network(NetAddr.parse_net(gua))

    # Allocate ::1 in the guest network for DHCPv6.
    guest_intrusion = guest_ephemeral.nth(1).to_s + "/" + guest_ephemeral.netmask.prefix_len.to_s
    nics.each do |nic|
      r "ip", *ip_netns_args, "addr", "replace", guest_intrusion, "dev", nic.tap

      r "ip", *ip_netns_args, "addr", "replace", dns_ipv4, "dev", nic.tap

      # Route ephemeral address to tap.
      r "ip", *ip_netns_args, "link", "set", "dev", nic.tap, "up"
      r "ip", *ip_netns_args, "route", "replace", guest_ephemeral.to_s, "via", mac_to_ipv6_link_local(nic.mac), "dev", nic.tap
      r "ip", *ip_netns_args, "route", "del", guest_ephemeral.to_s, "dev", nic.tap

      # Route private subnet addresses to tap.
      ip6 = NetAddr::IPv6Net.parse(nic.net6)

      # Allocate ::1 in the guest network for DHCPv6.
      r "ip", *ip_netns_args, "addr", "replace", "#{ip6.nth(1)}/#{ip6.netmask.prefix_len}", "dev", nic.tap, "noprefixroute"
      r "ip", *ip_netns_args, "route", "replace", ip6.to_s, "via", mac_to_ipv6_link_local(nic.mac), "dev", nic.tap
    end

    r "ip", *ip_netns_args, "addr", "replace", "fd00:0b1c:100d:5AFE:CE::", "dev", nics.first.tap if cert_address
    r "ip", *ip_netns_args, "addr", "replace", "fd00:0b1c:100d:53::", "dev", nics.first.tap
  end

  def routes4(ip4, ip4_local, nics)
    vm_sub = NetAddr::IPv4Net.parse(ip4) if ip4
    local_ip = NetAddr::IPv4Net.parse(ip4_local)
    vm = vm_sub.to_s if ip4
    vetho, vethi = [local_ip.network.to_s,
      local_ip.next_sib.network.to_s]

    r "ip", "addr", "replace", "#{vetho}/32", "dev", "vetho#{@vm_name}"
    r "ip", "route", "replace", vm, "dev", "vetho#{@vm_name}" if ip4
    # Host-NAT egress leaves the namespace from vethi; the host needs a route
    # back to it.
    r "ip", "route", "replace", "#{vethi}/32", "dev", "vetho#{@vm_name}" if host_nat?
    r "echo 1 > :path", path: "/proc/sys/net/ipv4/conf/vetho#{@vm_name}/proxy_arp"

    r "ip", "-n", @vm_name, "addr", "replace", "#{vethi}/32", "dev", "vethi#{@vm_name}"
    # default?
    r "ip", "-n", @vm_name, "route", "replace", vetho, "dev", "vethi#{@vm_name}"

    nics.each do |nic|
      r "ip", "-n", @vm_name, "route", "replace", vm, "dev", nic.tap if ip4 && !container?
      r "ip", "-n", @vm_name, "route", "replace", "default", "via", vetho, "dev", "vethi#{@vm_name}"

      inner = cmd("echo 1 > :path", path: "/proc/sys/net/ipv4/conf/vethi#{@vm_name}/proxy_arp")
      r "ip netns exec :vm bash -c :inner", vm: @vm_name, inner: inner
      tap_proxy_arp(nic) unless container?
    end
  end

  def tap_proxy_arp(nic)
    inner = cmd("echo 1 > :path", path: "/proc/sys/net/ipv4/conf/#{nic.tap}/proxy_arp")
    if @in_vm_netns
      r "bash -c :inner", inner: inner
    else
      r "ip netns exec :vm bash -c :inner", vm: @vm_name, inner: inner
    end
  end

  # How ip reaches the VM's network namespace: by name, except in LXC's
  # network hook (container_net_up). The hook already runs in that
  # namespace, as the unit sets NetworkNamespacePath, and Ubuntu's
  # AppArmor profile for lxc-start denies the /sys mount that switching
  # namespaces (ip -n, ip netns exec) needs.
  def ip_netns_args
    @in_vm_netns ? [] : ["-n", @vm_name]
  end

  # The network hook of a container (setup-vm net-up), run by LXC once it
  # created the host end of the guest's veth pair, the tap: what
  # interfaces, setup_taps_6, routes4 and update_via_routes do for a
  # cloud-hypervisor VM's tap.
  def container_net_up(gua, ip4, nics, dns_ipv4)
    @in_vm_netns = true
    ip4 = nil if ip4.empty?
    nics.each { |nic| r "ip", *ip_netns_args, "addr", "replace", nic.private_ipv4_gateway, "dev", nic.tap }
    # Without the guest firewall, the guest has no rule keeping non-root
    # users off the cert server (write_user_data), so it gets no address
    # to reach one; the control plane refuses such VMs in TLS load
    # balancers (LoadBalancer#check_cert_guard!).
    setup_taps_6(gua, nics, dns_ipv4, cert_address: container_setup.guest_firewall?)
    nics.each do |nic|
      r "ip", *ip_netns_args, "route", "replace", NetAddr::IPv4Net.parse(ip4).to_s, "dev", nic.tap if ip4
      tap_proxy_arp(nic)
      local_ip4 = NetAddr::IPv4Net.parse(nic.net4)
      r "ip", *ip_netns_args, "route", "replace", local_ip4.to_s, "via", local_ip4.nth(1).to_s, "dev", nic.tap unless local_ip4.netmask.prefix_len == 32
    end
  end

  def update_via_routes(nics)
    return if NetAddr::IPv4Net.parse(nics.first.net4).netmask.prefix_len == 32

    # we create tap devices in "interfaces" function in this file. but
    # code execution happens faster than linux taking care of the device creation.
    # that's why by the time we reach this function, we need to check whether the
    # device is created or not and then proceed to modify the routes.
    success = false
    5.times do
      if r("ip -n :vm link | grep -E '^[0-9]+: nc[^:]+:' | grep -q 'state UP' && echo UP || echo DOWN", vm: @vm_name).chomp == "UP"
        success = true
        break
      end
      sleep 0.5
    end
    unless success
      raise "VM #{@vm_name} tap device not ready after 5 retries."
    end

    nics.each do |nic|
      local_ip4 = NetAddr::IPv4Net.parse(nic.net4)
      r "ip", "-n", @vm_name, "route", "replace", local_ip4.to_s, "via", local_ip4.nth(1).to_s, "dev", nic.tap unless local_ip4.netmask.prefix_len == 32
    end
  end

  def write_nftables_conf(ip4, local_ip4, gua, nics)
    config = build_nftables_config(gua, nics, ip4, local_ip4)
    vp.write_nftables_conf(config)
    apply_nftables
  end

  def generate_nat4_rules(ip4, private_ip, local_ip4)
    return generate_host_nat4_rules(ip4, private_ip, local_ip4) if host_nat?
    return unless ip4

    public_ipv4 = NetAddr::IPv4Net.parse(ip4).network.to_s
    private_ipv4_addr = NetAddr::IPv4Net.parse(private_ip)
    private_ipv4 = (private_ipv4_addr.netmask.prefix_len == 32) ? private_ipv4_addr.network.to_s : private_ipv4_addr.nth(1).to_s
    # dnsmasq sources its upstream IPv4 DNS queries from the vethi link
    # address, a 169.254.0.0/16 address that is not routable beyond the
    # host, so they must be NATed to the public address.
    vethi_ipv4 = NetAddr::IPv4Net.parse(local_ip4).next_sib.network.to_s
    <<~NAT4_RULES
    table ip nat {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ip daddr #{public_ipv4} dnat to #{private_ipv4}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr #{private_ipv4} ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to #{public_ipv4}
        ip saddr #{private_ipv4} ip daddr #{private_ipv4} snat to #{public_ipv4}
        ip saddr #{vethi_ipv4} udp dport 53 snat to #{public_ipv4}
        ip saddr #{vethi_ipv4} tcp dport 53 snat to #{public_ipv4}
      }
    }
    NAT4_RULES
  end

  # The namespace NAT of a VM whose IPv4 egress the host masquerades: its
  # internet-bound traffic leaves from the vethi link address instead of
  # an IPv4 of its own, and so do dnsmasq's upstream queries, unchanged.
  # A VM with an internal IPv4 keeps its DNAT and hairpin.
  def generate_host_nat4_rules(ip4, private_ip, local_ip4)
    private_ipv4_addr = NetAddr::IPv4Net.parse(private_ip)
    private_ipv4 = (private_ipv4_addr.netmask.prefix_len == 32) ? private_ipv4_addr.network.to_s : private_ipv4_addr.nth(1).to_s
    vethi_ipv4 = NetAddr::IPv4Net.parse(local_ip4).next_sib.network.to_s
    unless ip4
      return <<~NAT4_RULES
      table ip nat {
        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr #{private_ipv4} ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to #{vethi_ipv4}
        }
      }
      NAT4_RULES
    end

    ip4_addr = NetAddr::IPv4Net.parse(ip4).network.to_s
    <<~NAT4_RULES
    table ip nat {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ip daddr #{ip4_addr} dnat to #{private_ipv4}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr #{private_ipv4} ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to #{vethi_ipv4}
        ip saddr #{private_ipv4} ip daddr #{private_ipv4} snat to #{ip4_addr}
      }
    }
    NAT4_RULES
  end

  def generate_ip4_filter_rules(nics, ip4)
    ips = nics.map(&:net4).push(ip4).join(", ")
    macs = nics.map(&:mac).join(", ")
    "ether saddr {#{macs}} ip saddr != {#{ips}} drop"
  end

  def generate_dhcp_filter_rule
    "oifname vethi#{@vm_name} udp sport { 67, 68 } udp dport { 67, 68 } drop"
  end

  def generate_ip6_public_filter(nic_first, guest_ephemeral)
    "ether saddr #{nic_first.mac} ip6 saddr != {#{guest_ephemeral},#{nic_first.net6},#{mac_to_ipv6_link_local(nic_first.mac)}} drop"
  end

  def generate_ip6_private_filter_rules(nics)
    nics.map { "ether saddr #{_1.mac} ip6 saddr != #{_1.net6} drop" }.join("\n")
  end

  def build_nftables_config(gua, nics, ip4, local_ip4)
    guest_ephemeral = subdivide_network(NetAddr.parse_net(gua)).first
    <<~NFTABLES_CONF
      table ip raw {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          # allow dhcp
          udp sport 68 udp dport 67 accept
          udp sport 67 udp dport 68 accept

          # avoid ip4 spoofing
          #{generate_ip4_filter_rules(nics, ip4)}
        }
        chain postrouting {
          type filter hook postrouting priority raw; policy accept;
          # avoid dhcp ports to be used for spoofing
          #{generate_dhcp_filter_rule}
        }
      }
      table ip6 raw {
        chain prerouting {
          type filter hook prerouting priority raw; policy accept;
          # avoid ip6 spoofing
          #{generate_ip6_public_filter(nics.first, guest_ephemeral)}
          #{generate_ip6_private_filter_rules(nics[1..])}
        }
      }

      table ip6 nat_metadata_endpoint {
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          ip6 daddr FD00:0B1C:100D:5AFE:CE:: tcp dport 80 dnat to [FD00:0B1C:100D:5AFE:CE::]:8080
        }
      }

      # NAT4 rules
      #{generate_nat4_rules(ip4, nics.first.net4, local_ip4)}
      table inet fw_table {
        chain forward_ingress {
          type filter hook forward priority filter; policy drop;
          ip saddr 0.0.0.0/0 tcp dport 22 ip daddr #{nics.first.net4} ct state established,related,new counter accept
          ip saddr #{nics.first.net4} tcp sport 22 ct state established,related counter accept
        }
      }
    NFTABLES_CONF
  end

  def apply_nftables
    r "ip", "netns", "exec", @vm_name, "nft", "flush", "ruleset"
    r "ip", "netns", "exec", @vm_name, "nft", "-f", vp.nftables_conf
  end

  def cloudinit(unix_user, public_keys, gua, nics, swap_size_bytes, boot_image, dns_ipv4, ipv6_disabled:, ip4: nil, init_script: nil)
    vp.write_yaml_meta_data({"instance-id" => @vm_name, "local-hostname" => @vm_name})

    guest_network = subdivide_network(NetAddr.parse_net(gua)).first unless ipv6_disabled
    guest_network_dhcp = "dhcp-range=#{guest_network.nth(2)},#{guest_network.nth(2)},#{guest_network.netmask.prefix_len}" unless ipv6_disabled
    private_ip_dhcp = nics.map do |nic|
      vm_sub_6 = NetAddr::IPv6Net.parse(nic.net6)
      vm_net4 = NetAddr::IPv4Net.parse(nic.net4)
      vm_sub_4 = (vm_net4.netmask.prefix_len == 32) ? vm_net4.nth(0) : vm_net4.nth(1)
      <<DHCP
dhcp-host=#{nic.mac},id:*,#{vm_sub_4}
dhcp-range=#{nic.tap},#{vm_sub_4},#{vm_sub_4},6h
dhcp-range=#{nic.tap},#{vm_sub_6.nth(2)},#{vm_sub_6.nth(2)},#{vm_sub_6.netmask.prefix_len}
DHCP
    end.join("\n")

    raparams = nics.map { "ra-param=#{_1.tap}" }.join("\n")
    interfaces = nics.map { "interface=#{_1.tap}" }.join("\n")
    dnsmasq_address_ip6 = NetAddr::IPv6.parse("fd00:0b1c:100d:53::")
    runner_config = if boot_image.include?("github")
      <<~ADDRESSES
      address=/ubicloudhostplaceholder.blob.core.windows.net/#{nics.first.net4.split("/").first}
      address=/.docker.io/::
      ADDRESSES
    else
      ""
    end
    # The 1400 MTU leaves room for the IPsec encapsulation of private
    # subnet traffic.  Runner NICs have no IPsec tunnels, so runners use
    # the full uplink MTU for IPv4, as they already do for IPv6 via RA.
    mtu = boot_image.include?("github") ? 1500 : 1400
    ip_config = if ipv6_disabled
      <<~IP6_CONFIG
all-servers
server=8.8.8.8
server=1.1.1.1
server=/github.com/8.8.8.8
dhcp-option=6,#{dns_ipv4}
listen-address=#{dns_ipv4}
dhcp-option=54,#{dns_ipv4}
      IP6_CONFIG
    else
      # all-servers: forward each query to every listed upstream and use
      # the first answer, so resolution survives the loss of either IP
      # family or either provider.  The IPv4 upstream is reachable only
      # through the port-53 SNAT to the VM's public IPv4 (see
      # generate_nat4_rules) or through the host NAT, so other IPv4-less
      # VMs list two IPv6 upstreams.
      dns_servers, github_dns_servers = if (ip4.nil? || ip4.empty?) && !host_nat?
        [["2001:4860:4860::8888", "2606:4700:4700::1111"], ["2001:4860:4860::8888"]]
      else
        [["8.8.8.8", "2606:4700:4700::1111"], ["8.8.8.8", "2001:4860:4860::8888"]]
      end
      <<~IP4_CONFIG
dhcp-range=#{guest_network.nth(2)},#{guest_network.nth(2)},#{guest_network.netmask.prefix_len}
all-servers
#{dns_servers.map { "server=#{_1}" }.join("\n")}
#{github_dns_servers.map { "server=/github.com/#{_1}" }.join("\n")}
dhcp-option=6,#{dns_ipv4}
listen-address=#{dns_ipv4}
dhcp-option=54,#{dns_ipv4}
dhcp-option=option6:dns-server,#{dnsmasq_address_ip6}
listen-address=#{dnsmasq_address_ip6}
      IP4_CONFIG
    end
    vp.write_dnsmasq_conf(<<DNSMASQ_CONF)
pid-file=
leasefile-ro
enable-ra
dhcp-authoritative
domain-needed
bogus-priv
no-resolv
#{runner_config}
#{container? ? "bind-dynamic" : "bind-interfaces"}
dhcp-option=26,#{mtu}
dns-forward-max=10000
#{raparams}
#{interfaces}
#{guest_network_dhcp || ""}
#{private_ip_dhcp}
#{ip_config}
DNSMASQ_CONF

    ethernets = if container?
      # Netplan matches a MAC address as the permanent one, which a veth
      # lacks (verified in the l3 lab), so a container's interfaces go by
      # the names LXC gives them (ContainerSetup#lxc_config).
      nics.each_index.to_h { ["eth#{_1}", {"dhcp6" => true, "dhcp4" => true}] }
    else
      nics.to_h do |nic|
        ["enx" + nic.mac.tr(":", "").downcase,
          {"match" => {"macaddress" => nic.mac}, "dhcp6" => true, "dhcp4" => true}]
      end
    end
    # Cloud-init uses Python's PyYAML which defaults to YAML 1.1, where
    # all-numeric colon-separated values like "12:40:37:27:57:41" are
    # parsed as sexagesimal (base-60) integers.  Ruby's Psych does not
    # quote these because YAML 1.2 has no sexagesimal type.  Force
    # double-quoting on MAC addresses to prevent misinterpretation.
    nc = YAML.dump({"version" => 2, "ethernets" => ethernets}, line_width: -1)
    nics.each { |nic| nc.gsub!(/: #{Regexp.escape(nic.mac)}$/, ": \"#{nic.mac}\"") }
    vp.write_network_config(nc)

    write_user_data(unix_user, public_keys, swap_size_bytes, boot_image, init_script: init_script)

    # A container reads the same data from a seed directory.
    if container?
      container_setup.write_seed(meta_data: File.read(vp.meta_data), user_data: File.read(vp.user_data), network_config: File.read(vp.network_config), slot: container_slot)
      return
    end

    rm_if_exists(vp.cloudinit_img)
    r "mkdosfs", "-n", "CIDATA", "-C", vp.cloudinit_img, "128"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.user_data, "::"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.meta_data, "::"
    r "mcopy", "-oi", vp.cloudinit_img, "-s", vp.network_config, "::"
    FileUtils.chown @vm_name, @vm_name, vp.cloudinit_img
  end

  def write_user_data(unix_user, public_keys, swap_size_bytes, boot_image, init_script: nil)
    runcmd = [%w[systemctl daemon-reload].freeze.shelljoin]
    runcmd.concat(install_commands(boot_image))
    runcmd << init_script if init_script

    bootcmd = nft_bootcmd
    bootcmd = bootcmd.map { "command -v nft > /dev/null && #{_1}" } if installs_nftables?(boot_image)
    # A container's seccomp policy refuses nftables unless the location
    # acknowledged guest firewalls (ContainerSetup).
    bootcmd = [] if container? && !container_setup.guest_firewall?

    config = {
      "users" => [{
        "name" => unix_user,
        "sudo" => "ALL=(ALL) NOPASSWD:ALL",
        "shell" => "/bin/bash",
        "ssh_authorized_keys" => public_keys,
      }],
      "ssh_pwauth" => false,
      "ssh_genkeytypes" => ["ed25519"],
      "ssh_quiet_keygen" => true,
      "runcmd" => runcmd,
      "bootcmd" => bootcmd,
    }

    if swap_size_bytes
      fail "BUG: swap_size_bytes must be an integer" unless swap_size_bytes.instance_of?(Integer)
      config["swap"] = {"filename" => "/swapfile", "size" => swap_size_bytes}
    end

    # A container's root is a directory or a file system of its own size,
    # with no partition to grow.
    if container?
      config["growpart"] = {"mode" => "off"}
      config["resize_rootfs"] = false
    end

    vp.write_yaml_user_data(config, prefix: "#cloud-config")
  end

  private def installs_nftables?(boot_image)
    boot_image.include?("almalinux") || boot_image.include?("debian")
  end

  private def install_commands(boot_image)
    if boot_image.include?("almalinux")
      [%w[dnf install -y nftables].freeze.shelljoin] + nft_bootcmd
    elsif boot_image.include?("debian")
      [%w[apt-get update].freeze.shelljoin, %w[apt-get install -y nftables].freeze.shelljoin] + nft_bootcmd
    else
      []
    end
  end

  private def nft_bootcmd
    [
      %w[nft add table ip6 filter].freeze,
      %w[nft add chain ip6 filter output { type filter hook output priority 0 ; }].freeze,
      %w[nft add rule ip6 filter output ip6 daddr fd00:0b1c:100d:5AFE::/64 meta skuid != 0 tcp flags syn reject with tcp reset].freeze,
    ].map(&:shelljoin)
  end

  def storage(storage_params, storage_secrets, prep)
    return container_storage(storage_params, storage_secrets, prep) if container?

    storage_params.reject { _1["read_only"] }.map { |params|
      device_id = params["device_id"]
      key_wrapping_secrets = storage_secrets[device_id]
      storage_volume = StorageVolume.new(@vm_name, params)
      storage_volume.prep(key_wrapping_secrets) if prep
      storage_volume.start(key_wrapping_secrets)
    }
  end

  def container_storage(storage_params, storage_secrets, prep)
    disk = container_disk(storage_params)
    volume = storage_params.find { !_1["read_only"] }
    kek = storage_secrets[volume["device_id"]]
    if prep
      disk.prep(kek, BootImage.new(volume.fetch("image"), volume.fetch("image_version")).image_path)
    else
      disk.start(kek)
    end
  end

  # Unnecessary if host has this set before creating the netns, but
  # harmless and fast enough to double up.
  def forwarding
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv6.conf.all.forwarding=1")
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv4.conf.all.forwarding=1")
    r("ip", "netns", "exec", @vm_name, "sysctl", "-w", "net.ipv4.ip_forward=1")
  end

  def prepare_gpus(pci_devices, gpu_partition_id)
    gpus = pci_devices.select { |bdf, _| bdf.end_with?(".0") }

    gpus.each { |bdf, _| File.write("/sys/bus/pci/devices/0000:#{bdf}/reset", "1") }

    if gpu_partition_id
      r("/usr/bin/fmpm", "-a", gpu_partition_id.to_s, expect: [0, 239])
      gpus.each { |bdf, _| bind_driver(bdf, "vfio-pci") }
    end

    gpus.each { |_, iommu_group| chown_vfio(iommu_group) }
  end

  def install_systemd_unit(max_vcpus, cpu_topology, mem_gib, storage_params, nics, pci_devices, slice_name, cpu_percent_limit, boot_image)
    fail "BUG" if /["'\s]/.match?(cpu_topology)
    check_ch_installed

    tapnames = nics.map { "-i #{_1.tap}" }.join(" ")

    vp.write_dnsmasq_service <<DNSMASQ_SERVICE
[Unit]
Description=A lightweight DHCP and caching DNS server
After=network.target

[Service]
Slice=#{slice_name}
NetworkNamespacePath=/var/run/netns/#{@vm_name}
Type=simple
ExecStartPre=/usr/local/sbin/dnsmasq --test
ExecStart=/usr/local/sbin/dnsmasq -k -h -C /vm/#{@vm_name}/dnsmasq.conf --log-debug #{tapnames} --user=#{@vm_name} --group=#{@vm_name}
ExecReload=/bin/kill -HUP $MAINPID
ProtectSystem=strict
PrivateDevices=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectHome=yes
NoNewPrivileges=yes
ReadOnlyPaths=/
DNSMASQ_SERVICE

    return install_container_unit(max_vcpus, mem_gib, storage_params, nics, slice_name) if container?

    storage_volumes = storage_params.map { |params| StorageVolume.new(@vm_name, params) }
    writable_volumes = storage_volumes.reject(&:read_only)

    spdk_services = writable_volumes.filter_map { |volume| volume.spdk_service }.uniq
    spdk_after = spdk_services.map { |s| "After=#{s}" }.join("\n")
    spdk_requires = spdk_services.map { |s| "Requires=#{s}" }.join("\n")

    vhost_user_block_services = writable_volumes.filter_map { |volume| volume.vhost_user_block_service }
    vhost_user_block_after = vhost_user_block_services.map { |s| "After=#{s}" }.join("\n")
    vhost_user_block_requires = vhost_user_block_services.map { |s| "Requires=#{s}" }.join("\n")

    # PCI passthrough requires locking guest memory. Set MEMLOCK to vm memory
    # with ~25% headroom to cover overhead and prevent QEMU startup failures.
    limit_memlock = pci_devices.empty? ? "" : "LimitMEMLOCK=#{(mem_gib * 1.25 * 1073741824).to_i}"
    cpu_quota = (cpu_percent_limit == 0) ? "" : "CPUQuota=#{cpu_percent_limit}%"

    vm_header = <<~VM_HEADER
      [Unit]
      Description=#{@vm_name}
      After=network.target
      #{spdk_after}
      #{vhost_user_block_after}
      After=#{@vm_name}-dnsmasq.service
      #{spdk_requires}
      #{vhost_user_block_requires}
      Wants=#{@vm_name}-dnsmasq.service
    VM_HEADER

    vm_footer = <<~VM_FOOTER
      Restart=no
      User=#{@vm_name}
      Group=#{@vm_name}

      LimitNOFILE=500000
      #{limit_memlock}
      #{cpu_quota}
    VM_FOOTER

    vm_service_builder = case @hypervisor
    when "ch"
      method(:build_ch_service)
    when "qemu"
      method(:build_qemu_service)
    else
      fail "unsupported hypervisor #{@hypervisor}"
    end

    vm_service = vm_service_builder.call(
      header: vm_header,
      footer: vm_footer,
      slice_name: slice_name,
      mem_gib: mem_gib,
      max_vcpus: max_vcpus,
      cpu_topology: cpu_topology,
      storage_volumes: storage_volumes,
      storage_params: storage_params,
      nics: nics,
      pci_devices: pci_devices,
      boot_image: boot_image,
    )

    vp.write_systemd_service(vm_service)

    r "systemctl daemon-reload"
  end

  # The container's LXC configuration and its unit (ContainerSetup).
  def install_container_unit(max_vcpus, mem_gib, storage_params, nics, slice_name)
    container_setup.write_config(rootfs: container_disk(storage_params).rootfs, slot: container_slot, nics: nics, mem_gib: mem_gib, max_vcpus: max_vcpus, slice_name: slice_name)
    vp.write_systemd_service(container_setup.unit(slice_name: slice_name))
    r "systemctl daemon-reload"
  end

  def enable_bursting(slice_name, cpu_burst_percent_limit)
    # Convert cpu_burst_percent limit to a usec value. This is the additional quota every
    # 100,000 use that the VM is occasionally allowed to burst to.
    cpu_burst_limit = cpu_burst_percent_limit * 1000

    cpu_max_burst_path = File.join("/sys/fs/cgroup", slice_name, "#{@vm_name}.service", "cpu.max.burst")

    File.write(cpu_max_burst_path, cpu_burst_limit.to_s)
  end

  def start_systemd_unit
    check_emulated_unit if emulated?
    check_pvm_host if pvm?
    r "systemctl", "start", @vm_name
  end

  def restart_systemd_unit
    check_emulated_unit if emulated?
    r "systemctl", "restart", @vm_name
  end

  # An emulated VM starts only under its confinement: QEMU's TCG is no
  # security boundary (docs/byoh/EMULATED_HOSTS.md section 4.2), so a unit
  # that lost a hardening line (edited by hand, written by an older
  # rhizome, overridden by a drop-in) is refused rather than started, as
  # is a home the VM user could write. systemctl cat shows the unit with
  # every drop-in systemd applies to it, so an override anywhere is seen.
  # It reads the files on disk, so daemon-reload first makes systemd load
  # exactly what is checked: a weakened definition loaded earlier and put
  # back on disk without a reload would otherwise be the one started.
  def check_emulated_unit
    check_emulated_home
    stat = lstat_or_nil(vp.systemd_service)
    unless stat&.file? && stat.uid == 0 && stat.mode & 0o022 == 0
      fail "#{vp.systemd_service} must be a regular file only root can write; refusing to start #{@vm_name}"
    end
    r "systemctl", "daemon-reload"
    QemuTcg.check_unit!(r("systemctl", "cat", "--", "#{@vm_name}.service"), @vm_name)
  end

  def build_ch_service(header:, footer:, slice_name:, mem_gib:, max_vcpus:, cpu_topology:, storage_volumes:, storage_params:, nics:, pci_devices:, boot_image:)
    disk_params = storage_volumes.map { |volume|
      if volume.read_only
        "path=#{volume.image_path},readonly=on"
      else
        "vhost_user=true,socket=#{volume.vhost_sock},num_queues=#{volume.num_queues},queue_size=#{volume.queue_size}"
      end
    }
    disk_params << "path=#{vp.cloudinit_img}"

    disk_args =
      if Gem::Version.new(ch_version.version) >= Gem::Version.new("36")
        "--disk #{disk_params.join(" ")}"
      else
        disk_params.map { |x| "--disk #{x}" }.join(" ")
      end

    # AlmaLinux 10 VMs drop DHCPv6 replies if virtio checksum offload is enabled
    net_offload_params = ",offload_tso=off,offload_ufo=off,offload_csum=off" if boot_image == "almalinux-10"
    net_params = nics.map { "--net mac=#{_1.mac},tap=#{_1.tap},ip=,mask=,num_queues=#{max_vcpus * 2 + 1}#{net_offload_params}" }
    pci_device_params =
      if pci_devices.empty?
        nil
      elsif Gem::Version.new(ch_version.version) >= Gem::Version.new("36")
        "--device #{pci_devices.map { |dev| "path=/sys/bus/pci/devices/0000:#{dev[0]}/" }.join(" ")}"
      else
        pci_devices.map { |dev| "--device path=/sys/bus/pci/devices/0000:#{dev[0]}/" }.join(" ")
      end

    # A PVM guest kernel without the 8250 serial driver writes its
    # console to the virtio console (hvc0), which goes to serial.log in
    # the serial port's place, so the serial log works the same.
    serial_arg, serial_output = if @append_serial_console
      ["--console off --serial tty", "StandardOutput=append:#{vp.serial_log}\nStandardError=journal\n"]
    elsif pvm? && pvm_console == "hvc0"
      ["--console file=#{vp.serial_log} --serial off", ""]
    else
      ["--console off --serial file=#{vp.serial_log}", ""]
    end

    kernel_args = if pvm?
      ["--kernel #{pvm_vmlinux}", "--cmdline \"console=#{pvm_console} root=#{@pvm.fetch("root")} rw\""]
    else
      ["--kernel #{firmware_version.path}"]
    end

    exec_start_cmd = [
      "#{ch_version.bin} -v",
      "--api-socket path=#{vp.ch_api_sock}",
      *kernel_args,
      disk_args,
      serial_arg,
      "--cpus boot=#{max_vcpus},topology=#{cpu_topology}",
      "--memory size=#{mem_gib}G,#{@hugepages ? "hugepages=on,hugepage_size=1G" : "shared=on"}",
      net_params.join(" "),
      pci_device_params,
    ].compact.join(" \\\n")

    <<~SERVICE
  #{header}
  [Service]
  Slice=#{slice_name}
  NetworkNamespacePath=/var/run/netns/#{@vm_name}
  #{serial_output}ExecStartPre=/usr/bin/rm -f #{vp.ch_api_sock}

  ExecStart=#{exec_start_cmd}

  #{footer}
    SERVICE
  end

  def build_qemu_service(header:, footer:, slice_name:, mem_gib:, max_vcpus:, cpu_topology:, storage_volumes:, storage_params:, nics:, pci_devices:, boot_image:)
    if emulated?
      fail "emulated hosts support x86_64 only" if Arch.arm64?
      fail "PCI passthrough is not available on emulated hosts" unless pci_devices.empty?
    end

    disk_parts = storage_volumes.each_with_index.flat_map do |vol, i|
      if vol.read_only
        [
          "-drive if=none,file=#{vol.image_path},format=raw,readonly=on,id=disk#{i}",
          "-device virtio-blk-pci,drive=disk#{i},romfile=",
        ]
      else
        [
          "-chardev socket,id=vhostblk#{i},path=#{vol.vhost_sock},server=off",
          "-device vhost-user-blk-pci,chardev=vhostblk#{i},num-queues=#{vol.num_queues},queue-size=#{vol.queue_size},romfile=",
        ]
      end
    end
    disk_parts += [
      "-drive if=none,file=#{vp.cloudinit_img},format=raw,readonly=on,id=cidrive",
      "-device virtio-blk-pci,drive=cidrive,romfile=",
    ]

    # vhost-user devices need guest RAM the backend can map, so emulated
    # VMs, which run without hugepages, get a shared memfd. Plain -m makes
    # their vhost-user disk fail to start ("vhost start failed"). QEMU+KVM
    # without hugepages keeps plain -m, as upstream has it.
    size = "#{mem_gib}G"
    mem_parts =
      if @hugepages
        [
          "-object memory-backend-memfd,id=mem0,size=#{size},hugetlb=on,hugetlbsize=1G,prealloc=on,share=on",
          "-numa node,memdev=mem0",
          "-m #{size}",
        ]
      elsif emulated?
        [
          "-object memory-backend-memfd,id=mem0,size=#{size},share=on",
          "-numa node,memdev=mem0",
          "-m #{size}",
        ]
      else
        ["-m #{size}"]
      end

    cpu_parts = if emulated?
      [
        qemu_smp(cpu_topology, max_vcpus),
        "-cpu #{QemuTcg::CPU}",
        "-machine q35",
        "-accel tcg,thread=multi,tb-size=#{QemuTcg::TB_SIZE_MIB}",
      ]
    else
      [
        qemu_smp(cpu_topology, max_vcpus),
        qemu_cpu,
        "-enable-kvm",
        "-machine accel=kvm,type=q35",
      ]
    end

    # QEMU's queues counts queue pairs, and tap devices allow at most 256 queues
    net_queue_pairs = [max_vcpus, 256].min
    # In-kernel vhost-net is untested under TCG, and the translator, not
    # the network path, is the bottleneck there.
    vhost = emulated? ? "off" : "on"
    net_parts = nics.each_with_index.flat_map { |nic, i|
      [
        "-netdev tap,id=net#{i},ifname=#{nic.tap},script=no,downscript=no,queues=#{net_queue_pairs},vhost=#{vhost}",
        "-device virtio-net-pci,mac=#{nic.mac},netdev=net#{i},mq=on,romfile=",
      ]
    }

    pci_parts = pci_devices.map.with_index(1) do |(bdf), i|
      [
        "-device pcie-root-port,id=rp#{i},slot=#{i},chassis=#{i},bus=pcie.0,hotplug=off",
        "-device vfio-pci,host=0000:#{bdf},bus=rp#{i},addr=0x0",
      ]
    end.flatten

    serial_parts = [
      "-serial file:#{vp.serial_log}",
      "-display none",
      "-vga none",
    ]

    monitor_parts = [
      "-qmp unix:#{vp.qmp_sock},server=on,wait=off",
    ]

    if emulated?
      parts = [
        "-name #{@vm_name}",
        "-nodefaults",
        "-no-user-config",
        "-bios #{QemuTcg::FIRMWARE}",
      ] + mem_parts + cpu_parts + disk_parts + net_parts + ["-device virtio-rng-pci"] + serial_parts + [
        "-qmp unix:#{vp.emulated_qmp_sock},server=on,wait=off",
        "-sandbox #{QemuTcg::SANDBOX}",
      ]

      return <<~SERVICE
  #{header}
  [Service]
  Slice=#{slice_name}
  NetworkNamespacePath=/var/run/netns/#{@vm_name}
  ExecStartPre=/usr/bin/rm -f #{vp.emulated_qmp_sock}

  ExecStart=qemu-system-x86_64 \\
  #{parts.join(" \\\n")}

  KillSignal=SIGTERM
  TimeoutStopSec=30s

  #{QemuTcg.hardening(@vm_name, mem_gib)}
  #{footer}
      SERVICE
    end

    kernel_parts = [
      "-bios /opt/fw/QEMU.fd",
    ]

    <<~SERVICE
  #{header}
  [Service]
  Slice=#{slice_name}
  NetworkNamespacePath=/var/run/netns/#{@vm_name}

  ExecStart=qemu-system-#{Arch.render(x64: "x86_64", arm64: "aarch64")} \\
  #{(kernel_parts + mem_parts + cpu_parts + disk_parts + net_parts + pci_parts + serial_parts + monitor_parts).join(" \\\n")}

  KillSignal=SIGTERM
  TimeoutStopSec=30s

  #{footer}
    SERVICE
  end

  def qemu_smp(cpu_topology, max_vcpus)
    t, c, d, p = cpu_topology.split(":").map(&:to_i)
    product = t * c * d * p

    if product != max_vcpus
      warn "Warning: max_vcpus=#{max_vcpus} does not match topology product=#{product}"
    end

    "-smp cpus=#{max_vcpus},maxcpus=#{max_vcpus},threads=#{t},cores=#{c},dies=#{d},sockets=#{p}"
  end

  def qemu_cpu
    (cpu_vendor == "AuthenticAMD") ? "-cpu host,topoext=on" : "-cpu host"
  end

  def cpu_vendor
    r("/usr/bin/lscpu | grep -m1 \"Vendor ID\" | cut -d: -f2").strip
  end

  def bind_driver(bdf_short, driver)
    bdf = "0000:#{bdf_short}"
    dev = "/sys/bus/pci/devices/#{bdf}"

    return if current_driver(dev) == driver

    File.write("#{dev}/driver_override", driver)
    File.write("#{dev}/driver/unbind", bdf) if File.symlink?("#{dev}/driver")
    File.write("/sys/bus/pci/drivers_probe", bdf)

    actual = current_driver(dev)
    unless actual == driver
      raise "bind failed: #{bdf} bound to #{actual || "nothing"}, expected #{driver}"
    end
  end

  def current_driver(dev)
    File.basename(File.readlink("#{dev}/driver"))
  rescue Errno::ENOENT
    nil
  end

  def chown_vfio(iommu_group)
    uid = Etc.getpwnam(@vm_name).uid
    gid = Etc.getgrnam(@vm_name).gid
    File.chown(uid, gid, "/sys/kernel/iommu_groups/#{iommu_group}", "/dev/vfio/#{iommu_group}")
  end
end
