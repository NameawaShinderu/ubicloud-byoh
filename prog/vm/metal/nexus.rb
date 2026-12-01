# frozen_string_literal: true

require "json"

class Prog::Vm::Metal::Nexus < Prog::Base
  DEFAULT_SIZE = "standard-2"

  # Hosts running CloudHypervisor versions newer than the Ubuntu 22.04 default
  # are only available on Ubuntu 24.04+ and Debian 13+, so a VM pinned to one of
  # these versions must be allocated to a matching host.
  CH_VERSION_OS_VERSIONS = ["46.0", "53.0"].to_h { [it, %w[ubuntu-24.04 ubuntu-26.04 debian-13].freeze] }.freeze

  subject_is :vm
  frame_reader :distinct_storage_devices, :exclude_host_ids, :exclude_data_centers, :gpu_count, :gpu_device,
    :force_host_id, :storage_volumes, :ch_version
  frame_accessor :reason_determined

  # How long after allocation wait_sshable keeps probing a VM the control
  # plane cannot reach from the host's network namespace. It stays under
  # the 10-minute deadline start registers for reaching wait, leaving
  # room for the last probe and the hop.
  NETNS_PROBE_SECONDS = 8 * 60

  # create_unix_user on an emulated host. QEMU runs the guest under its
  # software translator, which is no security boundary, so the VM user
  # must not own its home: it could otherwise swap prep.json, serial.log
  # or run/ for symlinks that root later follows. Rhizome refuses to set
  # up an emulated VM whose home is not root:<vm> 0750
  # (VmSetup#check_emulated_home). userdel -r refuses a home its user does
  # not own, so root removes the home itself, without crossing into
  # other file systems. The host has no KVM, so no kvm group either.
  EMULATED_UNIX_USER = <<~COMMAND
    set -ueo pipefail
    if id :vm_name &>/dev/null; then
      procs=$(ps -u :vm_name -o pid,comm,args --no-headers) || [ $? -eq 1 ]
      if [ -n "$procs" ]; then
        echo "Terminating ":vm_name" processes:"
        echo "$procs"
        sudo pkill -u :vm_name || [ $? -eq 1 ]
        sleep 1
      fi
      sudo userdel :vm_name
    fi
    if getent group :vm_name &>/dev/null; then sudo groupdel :vm_name; fi
    sudo rm -rf --one-file-system :vm_home
    sudo adduser --disabled-password --gecos '' --no-create-home --home :vm_home --uid :uid :vm_name
    sudo install -d -o root -g :vm_name -m 0750 :vm_home
  COMMAND

  def vm_name
    @vm_name ||= vm.inhost_name
  end

  # The longer wait of the host's tier (ByohVirtTiers::SLOW_TIMINGS), or
  # nil for today's value.
  def slow_timing(key)
    ByohVirtTiers.slow_timing(host.virt_tier, key)
  end

  # An emulated host's VM: QEMU runs untrusted guest code under its
  # software translator (docs/byoh/EMULATED_HOSTS.md section 4).
  def emulated_host?
    host.virt_tier == "emulated"
  end

  # A PVM host's VM: cloud-hypervisor boots a PVM guest kernel the host
  # holds (docs/byoh/NO_KVM.md section 6.7).
  def pvm_host?
    host.virt_tier == "pvm"
  end

  # Records the guest kernel the VM boots from now on: the one the host
  # gives new VMs (ByohVirtTiers.pvm_guest_kernel). Its prep.json and
  # unit name it; the host keeps every kernel a VM records.
  def record_pvm_guest_kernel
    kernel = ByohVirtTiers.pvm_guest_kernel(host) || fail("host #{host.ubid} holds no ready PVM guest kernel")
    values = {sha256: kernel.sha256, release: kernel.release, console: kernel.console}
    ByohVmGuestKernel.dataset.insert_conflict(target: :vm_id, update: values).insert(vm_id: vm.id, **values)
  end

  # Whether a stopped PVM VM boots another kernel than the host gives
  # new VMs, which a new location pin does (section 6.8): its next start
  # applies it.
  def pvm_guest_kernel_stale?
    kernel = ByohVirtTiers.pvm_guest_kernel(host)
    !kernel.nil? && ByohVmGuestKernel[vm.id]&.sha256 != kernel.sha256
  end

  def vm_home
    File.join("", "vm", vm_name)
  end

  def host
    @host ||= vm.vm_host
  end

  def params_path
    @params_path ||= File.join(vm_home, "prep.json")
  end

  def clear_stack_storage_volumes
    current_frame = strand.stack.first
    current_frame.delete("storage_volumes")
    strand.modified!(:stack)
    strand.save_changes
  end

  # Free capacity of the hosts the allocator considered, in every
  # dimension it checks, so a NoCapacity page shows which one ran out.
  # Uses the allocator's host filters and lists the hosts with the most
  # free cores and hugepages first. Free IPv4 counts only addresses of the
  # exposure the VM asked for, as the allocator does. Limited to a few
  # hosts to keep the query cheap.
  def host_capacity_summary(arch:, allocation_state_filter:, location_filter:, host_filter:, host_exclusion_filter:, family_filter:, data_center_exclusion_filter:, os_filter:, ip4_exposure:)
    vm_host_id = Sequel[:vm_host][:id]
    free_storage_gib = DB[:storage_device]
      .where(vm_host_id:, enabled: true)
      .select { coalesce(sum(available_storage_gib), 0) }
    free_ipv4 = DB[:ipv4_address]
      .left_join(:assigned_vm_address, ip: :ip)
      .join(:address, [:cidr])
      .where(:routed_to_host_id => vm_host_id, Sequel[:assigned_vm_address][:ip] => nil, Sequel[:ipv4_address][:reserved] => false, Sequel[:address][:exposure] => VmHost::IP4_EXPOSURE_POOLS.fetch(ip4_exposure))
      .select { count.function.* }

    ds = VmHost.where(arch:)
    ds = ds.where(allocation_state: allocation_state_filter) unless allocation_state_filter.empty?
    ds = ds.where(location_id: location_filter) unless location_filter.empty?
    ds = ds.where(vm_host_id => host_filter) unless host_filter.empty?
    ds = ds.exclude(vm_host_id => host_exclusion_filter) unless host_exclusion_filter.empty?
    ds = ds.where(family: family_filter) unless family_filter.empty?
    ds = ds.exclude(data_center: data_center_exclusion_filter) unless data_center_exclusion_filter.empty?
    ds = ds.where(os_version: os_filter) if os_filter
    ds.order(Sequel.desc(Sequel[:total_cores] - Sequel[:used_cores]), Sequel.desc(Sequel[:total_hugepages_1g] - Sequel[:used_hugepages_1g]), vm_host_id).limit(10)
      .select(vm_host_id, :used_cores, :total_cores, :used_hugepages_1g, :total_hugepages_1g, free_storage_gib.as(:free_storage_gib), free_ipv4.as(:free_ipv4))
      .naked
      .map {
        {
          "host" => UBID.to_ubid(it[:id]),
          "cores" => "#{it[:used_cores]}/#{it[:total_cores]}",
          "hugepages_1g" => "#{it[:used_hugepages_1g]}/#{it[:total_hugepages_1g]}",
          "free_storage_gib" => it[:free_storage_gib],
          "free_ipv4" => it[:free_ipv4],
        }
      }
  end

  def moving?
    !vm.vm_storage_volumes_dataset.where(boot: true).exclude(remote_storage_server_id: nil).empty?
  end

  def boots_from_customer_machine_image?
    project_id = vm.vm_storage_volumes_dataset
      .where(boot: true)
      .association_join(machine_image_version: :machine_image)
      .get(Sequel[:machine_image][:project_id])
    !!project_id && !Project.service_project?(project_id)
  end

  def capacity_wait_seconds
    waiting_seconds = Time.now - vm.created_at
    (30.0 / (1 + waiting_seconds / 120.0)).clamp(5, 30)
  end

  def queued_vms
    Vm.where(location_id: vm.location_id, arch: vm.arch, vm_host_id: nil)
  end

  def before_destroy
    register_deadline(nil, 5 * 60, message: "finish destroying")
    vm.active_billing_records.each(&:finalize)
    vm.assigned_vm_address&.active_billing_record&.finalize
    log_vm_stats
  end

  label def start
    # The allocator sets the VM's family to the host's before a lost
    # race rolls the allocation back, so report the requested one.
    family = vm.family
    arch = vm.arch
    begin
      distinct_storage_devices = self.distinct_storage_devices || false
      host_exclusion_filter = exclude_host_ids || []
      data_center_exclusion_filter = exclude_data_centers || []
      gpu_count = self.gpu_count || 0
      gpu_device = self.gpu_device || nil
      runner = GithubRunner.first(vm_id: vm.id) if vm.location_id == Location::GITHUB_RUNNERS_ID
      allocation_state_filter, location_filter, location_preference, host_filter, family_filter =
        if force_host_id
          [[], [], [], [force_host_id], []]
        elsif vm.location_id == Location::GITHUB_RUNNERS_ID
          runner_location_filter = [Location::GITHUB_RUNNERS_ID, Location::HETZNER_FSN1_ID, Location::HETZNER_HEL1_ID]
          runner_location_preference = [Location::GITHUB_RUNNERS_ID]
          installation = runner&.installation
          prefs = installation&.allocator_preferences || {}
          host_exclusion_filter |= prefs["host_exclusion_filter"] || []

          runner_family_filter = if runner&.not_upgrade_premium_set? || vm.family == "premium"
            [vm.family]
          elsif installation&.free_runner_upgrade?
            prefs["family_filter"] || [vm.family, "premium"]
          else
            prefs["family_filter"] || [vm.family]
          end
          [
            ["accepting"],
            prefs["location_filter"] || runner_location_filter,
            prefs["location_preference"] || runner_location_preference,
            [],
            runner_family_filter,
          ]
        else
          [["accepting"], [vm.location_id], [], [], [vm.family]]
        end
      family_filter = ["standard"] if vm.family == "burstable"
      os_filter = CH_VERSION_OS_VERSIONS[ch_version]

      Scheduling::Allocator.allocate(
        vm, storage_volumes,
        distinct_storage_devices:,
        allocation_state_filter:,
        location_filter:,
        location_preference:,
        host_filter:,
        host_exclusion_filter:,
        data_center_exclusion_filter:,
        gpu_count:,
        gpu_device:,
        os_filter:,
        family_filter:,
      )
    rescue Scheduling::Allocator::HostsBusy
      Clog.emit("Hosts busy", {hosts_busy: {location: Location[vm.location_id].name, arch: vm.arch, family: vm.family}})

      nap capacity_wait_seconds if vm.waiting_for_capacity_set?

      incr_waiting_for_capacity
      nap rand(1..3)
    rescue Scheduling::Allocator::NoSpaceLeft
      incr_waiting_for_capacity unless vm.waiting_for_capacity_set?

      Clog.emit("No capacity left", {lack_of_capacity: {location: Location[vm.location_id].name, arch:, family:}})

      waiting_seconds = Time.now - vm.created_at
      page_after_minutes = if vm.location_id == Location::GITHUB_RUNNERS_ID
        (vm.vcpus == 60) ? (6 * 60) : 60
      else
        10
      end
      page_tag_parts = ["NoCapacity", Location[vm.location_id].display_name, arch, family]
      if waiting_seconds >= page_after_minutes * 60 && !Page.from_tag_parts(*page_tag_parts)
        utilization = VmHost.where(allocation_state: "accepting", arch:).select_map { sum(:used_cores) * 100.0 / sum(:total_cores) }.first.to_f
        hosts = host_capacity_summary(arch:, allocation_state_filter:, location_filter:, host_filter:, host_exclusion_filter:, family_filter:, data_center_exclusion_filter:, os_filter:, ip4_exposure: vm.ip4_exposure)
        Prog::PageNexus.assemble("No capacity left at #{Location[vm.location_id].display_name} for #{family} family of #{arch}", page_tag_parts, queued_vms.limit(25).select_map(:id).map { UBID.to_ubid(it) }, resource_id: nil, extra_data: {queue_size: queued_vms.count, utilization:, hosts:})
      end

      nap capacity_wait_seconds
    end

    vm.nics.each(&:incr_vm_allocated)
    decr_waiting_for_capacity
    wakeup_waiting_strand("allocated_waiting_strand_id")
    if (page = Page.from_tag_parts("NoCapacity", vm.location.display_name, arch, family)) && page.created_at < Time.now - 15 * 60 && queued_vms.limit(2).count <= 1
      page.incr_resolve
    end

    register_deadline("wait", slow_timing(:start_deadline) || 10 * 60, page: !boots_from_customer_machine_image?, message: "finish setup")

    # We don't need storage_volume info anymore, so delete it before
    # transitioning to the next state.
    clear_stack_storage_volumes

    hop_create_unix_user
  end

  label def create_unix_user
    uid = rand(1100..59999)
    command = <<~COMMAND
      set -ueo pipefail
      if id :vm_name &>/dev/null; then
        procs=$(ps -u :vm_name -o pid,comm,args --no-headers) || [ $? -eq 1 ]
        if [ -n "$procs" ]; then
          echo "Terminating ":vm_name" processes:"
          echo "$procs"
          sudo pkill -u :vm_name || [ $? -eq 1 ]
          sleep 1
        fi
        sudo userdel -r :vm_name
      fi
      if getent group :vm_name &>/dev/null; then sudo groupdel :vm_name; fi
      sudo adduser --disabled-password --gecos '' --home :vm_home --uid :uid :vm_name
      # Enable KVM access for VM user
      sudo usermod -a -G kvm :vm_name
    COMMAND
    command = EMULATED_UNIX_USER if emulated_host?

    host.sshable.cmd(command, vm_name:, vm_home:, uid:, log: :on_error)

    hop_create_billing_record
  end

  label def prep
    case host.sshable.d_check(prep_unit_name)
    when "Succeeded"
      vm.nics.each(&:incr_setup_nic)

      incr_clean_prep

      # The Vm's systemd unit is already written and started by this point, so
      # this is the earliest point we can learn which hypervisor it ended up
      # running. It's a fire-and-forget independent Strand rather than a bud,
      # since nothing here depends on its outcome.
      Prog::LearnHypervisor.assemble(vm.id)

      Semaphore.incr(vm.id, :update_firewall_rules, wake: false)
      nap_hop(3, :wait_sshable)
    when "NotStarted", "Failed"
      secrets_json = JSON.generate({
        storage: vm.storage_secrets,
      })

      write_params_json(pvm_kernel: true)

      # The secrets hold the storage KEKs. daemonizer2 keeps them off disk and
      # deletes them as soon as setup-vm has read them.
      host.sshable.d_run(prep_unit_name, "sudo", "timeout", "--kill-after=60", "300", "host/bin/setup-vm", "prep", vm_name, stdin: secrets_json, log: :on_error)
    end

    nap 1
  end

  def prep_unit_name
    "prep_#{vm_name}"
  end

  # pvm_kernel: whether a PVM VM moves to the guest kernel the host gives
  # new VMs; otherwise it keeps the one it boots.
  def write_params_json(pvm_kernel: false)
    record_pvm_guest_kernel if pvm_host? && (pvm_kernel || !ByohVmGuestKernel[vm.id])
    # An emulated VM's home is root's (EMULATED_UNIX_USER), so root writes
    # its prep.json there.
    tee = emulated_host? ? "sudo tee :params_path > /dev/null" : "sudo -u :vm_name tee :params_path > /dev/null"
    host.sshable.cmd(tee, vm_name:, params_path:,
      stdin: vm.params_json(**frame.slice("swap_size_bytes", "hugepages", "hypervisor", "ch_version", "firmware_version").transform_keys!(&:to_sym)), log: :on_error)
  end

  label def wait_sshable
    # A moved VM runs whatever the customer had on it, which may block ssh, so
    # don't wait for ssh to come up.
    unless moving?
      if (addr = vm.cp_reach_ip4&.to_s)
        begin
          Socket.tcp(addr, 22, connect_timeout: 0.5) {}
        rescue SystemCallError
          nap 1
        end
      elsif netns_probe?
        probe_from_netns
      end
    end

    vm.update(display_state: "running", provisioned_at: Time.now)
    Clog.emit("vm provisioned", [vm, {provision: {vm_ubid: vm.ubid, vm_host_ubid: host.ubid, **vm.observe_provisioned("metal")}}])

    hop_wait_and_wakeup_waiting_strand
  end

  # A VM on a BYOH host whose IPv4 the control plane cannot reach (an
  # internal address it does not sit next to, or no IPv4 at all) is probed
  # from the host instead, at its private address. Customer images need
  # not run sshd, so they are not probed, as they are not elsewhere.
  def netns_probe?
    vm.byoh_host? && !boots_from_customer_machine_image? && !vm.private_ipv4.nil?
  end

  # Naps until sshd answers inside the VM's network namespace, then logs
  # the success so the M2 gate can tell the probe ran. Once
  # NETNS_PROBE_SECONDS have passed since allocation it logs and lets the
  # VM run, so a guest without sshd is not stuck and does not page.
  def probe_from_netns
    waited = Time.now - vm.allocated_at
    if waited >= (slow_timing(:netns_probe) || NETNS_PROBE_SECONDS)
      Clog.emit("byoh netns probe gave up", {byoh_netns_probe: {vm_ubid: vm.ubid, vm_host_ubid: host.ubid, waited: waited.round}})
      return
    end

    begin
      host.sshable.cmd("sudo timeout 3 ip netns exec :vm_name bash -c :probe",
        vm_name:, probe: ":>/dev/tcp/#{vm.private_ipv4}/22", log: false)
    rescue Sshable::SshError
      nap 5
    end
    Clog.emit("byoh netns probe ok", {byoh_netns_probe: {vm_ubid: vm.ubid, vm_host_ubid: host.ubid, waited: waited.round}})
  end

  label def wait_storage_catchup
    vm.vm_storage_volumes.each do |vol|
      next unless vol.machine_image_version_id || vol.remote_storage_server_id
      if vol.caught_up?
        host.sshable.cmd("sudo host/bin/setup-vm apply-storage-io-limits :vm_name", vm_name:) if vol.boost_io_until_caught_up?
        vol.remote_storage_server&.incr_destroy
        vol.update(machine_image_version_id: nil, remote_storage_server_id: nil)
      else
        nap 30
      end
    end
    hop_wait
  end

  label def create_billing_record
    project = vm.project

    if project.billable
      BillingRecord.create(
        project_id: project.id,
        resource_id: vm.id,
        resource_name: vm.name,
        billing_rate_id: BillingRate.from_resource_properties("VmVCpu", vm.family, vm.location.name)["id"],
        amount: vm.vcpus,
      )

      vm.vm_storage_volumes.each do |vol|
        BillingRecord.create(
          project_id: project.id,
          resource_id: vm.id,
          resource_name: "Disk ##{vol.disk_index} of #{vm.name}",
          billing_rate_id: BillingRate.from_resource_properties("VmStorage", vm.family, vm.location.name)["id"],
          amount: vol.size_gib,
        )
      end

      # An internal address is not billed. A nat address is billed under
      # its external IP, which is the one customers see, written as a /32
      # like the pool address other IPv4 records carry.
      if vm.ip4_enabled && vm.public_ip4_scope != "internal"
        external_ip = vm.assigned_vm_address.external_ip
        BillingRecord.create(
          project_id: project.id,
          resource_id: vm.id,
          resource_name: external_ip ? "#{external_ip}/32" : vm.assigned_vm_address.ip,
          billing_rate_id: BillingRate.from_resource_properties("IPAddress", "IPv4", vm.location.name)["id"],
          amount: 1,
        )
      end

      if vm.pci_devices.any? { |dev| dev.is_gpu }
        gpu_count = vm.pci_devices.count { |dev| dev.is_gpu }
        gpu = vm.pci_devices.find { |dev| dev.is_gpu }

        BillingRecord.create(
          project_id: project.id,
          resource_id: vm.id,
          resource_name: "GPUs of #{vm.name}",
          billing_rate_id: BillingRate.from_resource_properties("Gpu", gpu.device, vm.location.name)["id"],
          amount: gpu_count,
        )
      end
    end

    hop_prep
  end

  label def wait
    when_stop_set? do
      hop_stopped
    end

    when_start_after_host_reboot_set? do
      register_deadline("wait", 5 * 60, message: "start after host reboot")
      hop_start_after_host_reboot
    end

    when_update_firewall_rules_set? do
      register_deadline("wait", 5 * 60, message: "update firewall rules")
      hop_update_firewall_rules
    end

    unless vm.vm_storage_volumes_dataset.exclude(machine_image_version_id: nil, remote_storage_server_id: nil).empty?
      register_deadline("wait", 30 * 60, message: "complete storage catchup")
      hop_wait_storage_catchup
    end

    when_update_spdk_dependency_set? do
      register_deadline("wait", 5 * 60, message: "update spdk dependency")
      hop_update_spdk_dependency
    end

    when_restart_set? do
      register_deadline("wait", 5 * 60, message: "finish restarting")
      hop_restart
    end

    when_checkup_set? do
      unless available?
        self.reason_determined = false
        hop_unavailable
      end
      decr_checkup
    end

    when_clean_prep_set? do
      host.sshable.d_clean(prep_unit_name)
      decr_clean_prep
    end

    unless stale_kek_storage_volumes.empty?
      register_deadline("wait", 10 * 60, message: "finish rotating storage keys")
      hop_rotate_storage_keys
    end

    nap 6 * 60 * 60
  end

  label def rotate_storage_keys
    stale_kek_storage_volumes.each do |volume|
      Prog::Storage::RotateKek.assemble(volume.id, parent_id: strand.id)
    end
    hop_wait_rotate_storage_keys
  end

  label def wait_rotate_storage_keys
    reap(:wait, nap: 10)
  end

  def stale_kek_storage_volumes
    cutoff = Time.now - (Config.storage_kek_rotation_interval_days * 24 * 60 * 60)
    vm.vm_storage_volumes_dataset
      .where(key_encryption_key_2_id: nil)
      .exclude(key_encryption_key_1_id: nil)
      .where(key_encryption_key_1_id: StorageKeyEncryptionKey.where { created_at < cutoff }.select(:id))
  end

  label def update_firewall_rules
    decr_update_firewall_rules
    hop_push :wait, vm.update_firewall_rules_prog, label: :update_firewall_rules
  end

  label def update_spdk_dependency
    decr_update_spdk_dependency
    write_params_json
    host.sshable.cmd("sudo host/bin/setup-vm reinstall-systemd-units :vm_name", vm_name:)
    hop_wait
  end

  label def restart
    decr_restart
    host.sshable.cmd("sudo host/bin/setup-vm restart :vm_name", vm_name:)
    hop_wait
  end

  label def start_after_stop
    when_start_set? do
      decr_start
      if pvm_host?
        # A new guest kernel pin applies at the VM's next start
        # (docs/byoh/NO_KVM.md section 6.8): its unit is written again.
        if pvm_guest_kernel_stale?
          write_params_json(pvm_kernel: true)
          host.sshable.cmd("sudo host/bin/setup-vm reinstall-systemd-units :vm_name", vm_name:)
          # HostNexus#wait naps 6 hours; woken now, it resolves the
          # ByohPvmGuestKernelStale page once no VM is left on an older
          # kernel.
          Prog::Vm::HostNexus.wake_wait(host.id)
        end
        # Through rhizome, which checks that the host still runs its PVM
        # kernel safely (VmSetup#check_pvm_host) before it starts the VM.
        host.sshable.cmd("sudo host/bin/setup-vm start :vm_name", vm_name:)
      elsif emulated_host?
        # Through rhizome, which refuses a unit that lost its hardening
        # (VmSetup#check_emulated_unit) before it starts QEMU.
        host.sshable.cmd("sudo host/bin/setup-vm start :vm_name", vm_name:)
      else
        host.sshable.cmd("sudo systemctl start :vm_name", vm_name:)
      end
      nap 5
    end

    if available?
      hop_wait
    end

    nap 5
  end

  label def stopped_by_admin
    nap 315360000 # 10 years
  end

  # Stopped label is for cases where VM was manually stopped and should not
  # automatically restart.
  label def stopped
    when_admin_stop_set? do
      decr_admin_stop
      decr_stop
      decr_stopping
      hard_stop
      hop_stopped_by_admin
    end

    when_stop_set? do
      decr_stop

      when_stopping_set? do
        nap 0
      end

      if vm_process_running_map[vm_name]
        incr_stopping
        soft_stop
        nap 10
      else
        nap 0
      end
    end

    when_stopping_set? do
      if vm_process_running_map[vm_name] == false
        decr_stopping
        nap 0
      elsif @snap.set_at(:stopping) + (slow_timing(:soft_stop) || 60) < Time.now
        hard_stop
        decr_stopping
        nap 0
      else
        soft_stop
        nap 10
      end
    end

    when_prepare_to_move_set? do
      hop_stopped_by_admin
    end

    when_start_set? do
      register_deadline("wait", 5 * 60, message: "finish starting")
      hop_start_after_stop
    end

    when_restart_set? do
      register_deadline("wait", 5 * 60, message: "finish restarting")
      hop_restart
    end

    if available?
      hop_wait
    end

    nap 5 * 60
  end

  # Unavailable label is for cases where VM was not manually stopped, and is
  # expected to become available.
  label def unavailable
    when_stop_set? do
      hop_stopped
    end

    # If the VM become unavailable due to host unavailability, it first needs to
    # go through start_after_host_reboot state to be able to recover.
    when_start_after_host_reboot_set? do
      incr_checkup
      hop_start_after_host_reboot
    end

    when_start_set? do
      register_deadline("wait", 5 * 60, message: "finish starting")
      hop_start_after_stop
    end

    when_restart_set? do
      decr_restart
      host.sshable.cmd("sudo host/bin/setup-vm restart :vm_name", vm_name:)
      nap 0
    end

    begin
      running_map = vm_process_running_map
    rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS
      # VM unreachable, should stay in unavailable
      nap 30
    end

    if running_map.values.all?
      decr_checkup
      Page.from_tag_parts("VmExit", vm.ubid)&.incr_resolve
      hop_wait
    elsif !reason_determined
      if running_map[vm_name]
        # Page due to weird situation, where VM process (generally cloud-hypervisor)
        # is running, but dnsmasq or storage process isn't. We explicitly check this,
        # because we never want to check for a shutdown reason if the VM is still running.
        Prog::PageNexus.assemble(
          "#{vm.ubid} unavailable but main process running",
          ["VmExit", vm.ubid], vm.ubid,
          resource_id: vm.id, extra_data: {vm_host: host.ubid},
        )
        self.reason_determined = true
        nap 30
      end

      begin
        result, invocation_id = host.sshable.cmd("systemctl show -p Result -p InvocationID --value :vm_name", vm_name:).strip.split("\n")

        reason = if %w[signal core-dump oom-kill timeout success].freeze.include?(result)
          result
        else
          host.sshable.cmd(<<~END, invocation_id:).strip
            sudo journalctl _SYSTEMD_INVOCATION_ID=:invocation_id -o cat -n 50 --no-pager | \
              grep -m1 -oF \
                -e 'ACPI Shutdown signalled' \
                -e 'vCPU thread panicked' \
                -e 'VCPU generated error' \
                -e 'thread panicked'
          END
        end
      rescue Sshable::SshTimeout, *Sshable::SSH_CONNECTION_ERRORS
        # Command didn't finish running or connection problem, nap and try again
        nap 30
      rescue Sshable::SshError
        # Command finish running, but we cannot determine why we failed
        reason = "unknown"
      end

      case reason
      when "ACPI Shutdown signalled", "success"
        msg = if reason == "success"
          # ExecStop succeeded: someone ran systemctl stop or ch-remote shutdown-vmm.
          # Deliberate action, not an issue, don't page
          "VM stopped by operator"
        else
          # Customer shutdown their VM from inside the VM, don't page
          "VM stopped by guest ACPI shutdown"
        end
        Clog.emit(msg, {vm_exit: {vm: vm.ubid}})
        decr_checkup
        hop_stopped
      else
        # Unexpected exit: signal, crash, unknown cause.
        # Page with the reason in the summary.
        Prog::PageNexus.assemble(
          "#{vm.ubid} stopped unexpectedly (#{reason})",
          ["VmExit", vm.ubid], vm.ubid,
          resource_id: vm.id, extra_data: {vm_host: host.ubid, result:, reason:},
        )
        self.reason_determined = true
      end
    end

    nap 30
  end

  label def prevent_destroy
    register_deadline("destroy", 24 * 60 * 60, message: "finish destroying")
    nap 30
  end

  label def destroy
    decr_destroy

    when_prevent_destroy_set? do
      Clog.emit("Destroy prevented by the semaphore")
      hop_prevent_destroy
    end

    # Finish and reap any in-flight KEK rotation before tearing the VM down.
    reap(nap: 10, fallthrough: :when_idle)

    vm.update(display_state: "deleting")

    unless host.nil?
      if vm.gpu_partition
        host.sshable.cmd("sudo host/bin/setup-vm :action :vm_name", action: "delete_gpu_partition", vm_name:)
      end

      begin
        host.sshable.cmd("sudo systemctl stop prep_:vm_name", vm_name:, timeout: 10, log: :on_error)
      rescue Sshable::SshError => ex
        raise unless /Failed to stop .* Unit .* not loaded\./.match?(ex.stderr)
      end

      begin
        host.sshable.cmd("sudo systemctl stop :vm_name", vm_name:, timeout: 10, log: :on_error)
      rescue Sshable::SshError => ex
        raise unless /Failed to stop .* Unit .* not loaded\./.match?(ex.stderr)
      end

      begin
        host.sshable.cmd("sudo systemctl stop :vm_name-dnsmasq", vm_name:, log: :on_error)
      rescue Sshable::SshError => ex
        raise unless /Failed to stop .* Unit .* not loaded\./.match?(ex.stderr)
      end

      # If there is a load balancer setup, we want to keep the network setup in
      # tact for a while
      action = vm.load_balancer ? "delete_keep_net" : "delete"
      host.sshable.cmd("sudo host/bin/setup-vm :action :vm_name", action:, vm_name:, log: :on_error)
    end

    vm.vm_storage_volumes.each do |vol|
      vol.storage_device_dataset.update(available_storage_gib: Sequel[:available_storage_gib] + vol.size_gib)
    end

    if vm.vm_host_slice
      # If the vm is running in a slice, the slice deallocation will update cpu and memory on the host
      # Instead update the slice utilization
      VmHostSlice.dataset.where(id: vm.vm_host_slice_id).update(
        used_cpu_percent: Sequel[:used_cpu_percent] - vm.cpu_percent_limit,
        used_memory_gib: Sequel[:used_memory_gib] - vm.memory_gib,
      )
    elsif host
      fail "BUG: Number of cores cannot be zero when VM is runing without a slice" if vm.cores == 0

      # If there is no slice, we need to update the host utilization directly
      VmHost.dataset.where(id: vm.vm_host_id).update(
        used_cores: Sequel[:used_cores] - vm.cores,
        used_hugepages_1g: Sequel[:used_hugepages_1g] - vm.memory_gib,
      )
    end

    vm.pci_devices_dataset.update(vm_id: nil)
    vm.gpu_partition_dataset.update(vm_id: nil)

    hop_remove_vm_from_load_balancer if vm.load_balancer

    hop_destroy_slice
  end

  label def remove_vm_from_load_balancer
    bud Prog::Vnet::LoadBalancerRemoveVm, {"subject_id" => vm.id}, :mark_vm_ports_as_evacuating
    hop_wait_vm_removal_from_load_balancer
  end

  label def wait_vm_removal_from_load_balancer
    reap(nap: 10) do
      host&.sshable&.cmd("sudo host/bin/setup-vm delete_net :vm_name", vm_name:)
      hop_destroy_slice
    end
  end

  label def destroy_slice
    slice = vm.vm_host_slice

    # Remove the VM before we destroy the slice
    final_clean_up

    # Trigger the slice deletion if there are no
    # VMs using it.
    # We do not need to wait for this to complete
    #
    # We disable the slice to prevent another
    # concurrent VM allocation from grabbing it
    # while it is being destroyed and we check if
    # the operation succeeded in case some other
    # transaction took over this slice.
    if slice
      updated = slice.this
        .where(enabled: true, used_cpu_percent: 0, used_memory_gib: 0)
        .update(enabled: false)

      if updated == 1
        slice.incr_destroy
      end
    end

    pop "vm deleted"
  end

  def final_clean_up
    vm.nics.map do |nic|
      nic.update(vm_id: nil)
      nic.incr_destroy
    end
    vm.destroy
  end

  label def start_after_host_reboot
    # Wait out any in-progress storage KEK rotation before restarting the VM,
    # to avoid starting with the wrong key.
    nap 5 if vm.vm_storage_volumes.any?(&:key_encryption_key_2_id)

    secrets_json = JSON.generate({
      storage: vm.storage_secrets,
    })

    host.sshable.cmd("sudo host/bin/setup-vm recreate-unpersisted :vm_name", vm_name:, stdin: secrets_json)
    vm.nics.each(&:incr_repopulate)

    vm.update(display_state: "running")

    decr_start_after_host_reboot

    vm.incr_update_firewall_rules
    hop_restore_load_balancer if vm.load_balancer
    hop_wait
  end

  # Recreating the network namespace resets its nat table, which drops the load
  # balancer rules the namespace was serving, so they have to be reinstalled.
  label def restore_load_balancer
    load_balancer = vm.load_balancer
    hop_wait unless load_balancer

    hop_push :wait, Prog::Vnet::UpdateLoadBalancerNode, new_frame: {"load_balancer_id" => load_balancer.id}, label: :update_load_balancer
  end

  def available?
    vm_process_running_map.all? { |_, v| v }
  rescue
    false
  end

  def vm_process_running_map
    units = vm.healthcheck_systemd_units
    states = host.sshable.cmd("systemctl is-active :shelljoin_units", shelljoin_units: units).split("\n")
    units.zip(states).to_h { |k, v| [k, v == "active"] }
  end

  def soft_stop
    host.sshable.cmd("sudo host/bin/stop-vm :vm_name", vm_name:)
  end

  def hard_stop
    host.sshable.cmd("sudo systemctl stop :vm_name", vm_name:)
  end

  def log_vm_stats
    return unless host
    stats = host.sshable.cmd_json("sudo host/bin/vm-stats :vm_name", vm_name:, timeout: 10, log: false)
  rescue Sshable::SshError, JSON::ParserError => e
    # Collecting VM stats is best effort during destroy, so we catch and log any
    # errors without preventing the destroy process. If there are bugs in vm-stats,
    # they should be also reproduced in E2E tests which will notify us.
    Clog.emit("Failed to collect VM destroy stats", failed_vm_destroy_stats: Util.exception_to_hash(e))
  else
    stats["image_name"] = vm.boot_image
    stats["image_version"] = vm.vm_storage_volumes.first&.boot_image&.version
    Clog.emit("VM destroy stats", vm_destroy_stats: stats)
  end
end
