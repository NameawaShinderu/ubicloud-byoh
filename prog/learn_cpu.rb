# frozen_string_literal: true

class Prog::LearnCpu < Prog::Base
  subject_is :sshable, :vm_host

  def get_arch
    arch = sshable.cmd("common/bin/arch").strip
    fail "BUG: unexpected CPU architecture" unless ["arm64", "x64"].include?(arch)

    arch
  end

  def get_topology
    cpus = sshable.cmd_json("/usr/bin/lscpu -Jye").fetch("cpus")
    parsed = cpus.map { it.fetch_values("socket", "core") }
    total_cpus = parsed.count
    sockets = parsed.map { |socket, _| socket }.uniq.count
    cores = parsed.uniq.count
    cpus.sort_by! { |cpu| cpu.fetch("cpu").to_i }
    cpu_numa_nodes = cpus.map { |cpu| cpu["node"]&.to_i }

    # Like total_cores, identify a core by its socket and core, and number
    # the cores in the order of their first cpu.
    core_numbers = {}
    cpu_cores = cpus.map { |cpu| core_numbers[cpu.fetch_values("socket", "core")] ||= core_numbers.size }

    {total_cpus:, total_cores: cores, total_sockets: sockets, cpu_numa_nodes:, cpu_cores:}
  end

  # BYOH hosts can have offline CPUs, partial SMT and hybrid CPUs. The
  # parsable format prints unknown values as empty fields, where the JSON
  # format of util-linux 2.39 prints a bare "-" for offline rows, which is
  # not JSON. Logical core IDs come from the thread sibling masks, so they
  # stay distinct where a kernel restarts core_id in each cluster. On
  # arm64 without an ACPI PPTT table (device-tree boards, some VMs) lscpu
  # works in cluster mode and leaves the socket empty for every CPU,
  # which counts as one socket.
  def get_byoh_topology
    rows = sshable.cmd("/usr/bin/lscpu -a -p=CPU,NODE,SOCKET,CORE,ONLINE").each_line.filter_map do |line|
      next if line.start_with?("#")

      cpu, node, socket, core, online = line.chomp.split(",", -1)
      next unless online == "Y"

      fail "lscpu reported no core for online cpu #{cpu}" unless /\A\d+\z/.match?(core)
      fail "lscpu reported socket #{socket.inspect} for online cpu #{cpu}" unless /\A\d*\z/.match?(socket)
      [Integer(cpu, 10), /\A\d+\z/.match?(node) ? Integer(node, 10) : nil, socket, core]
    end.sort_by!(&:first)
    fail "lscpu reported no online cpus" if rows.empty?
    sockets = rows.map { it[2] }.uniq
    fail "lscpu reported a socket for only some online cpus" if sockets.include?("") && sockets.size > 1

    threads_per_core = rows.group_by { |_, _, socket, core| [socket, core] }.values.map(&:size)
    total_cpus = rows.size
    # With a non-uniform thread count per core, count every CPU as a core,
    # so the host has one thread per core.
    uniform = threads_per_core.uniq.one?
    total_cores = uniform ? threads_per_core.size : total_cpus
    # Number the cores like upstream, in the order of their first cpu, by
    # position: cpu_cores is aligned with cpu_numbers.
    core_numbers = {}
    cpu_cores = rows.each_with_index.map { |(_, _, socket, core), i| uniform ? (core_numbers[[socket, core]] ||= core_numbers.size) : i }

    {
      total_cpus:,
      total_cores:,
      total_sockets: sockets.size,
      cpu_numa_nodes: rows.map { it[1] },
      cpu_numbers: rows.map(&:first),
      cpu_cores:,
    }
  end

  def count_dies(arch:, total_sockets:, cpu_numbers: nil)
    # Linux kernel doesn't provide die_id information for arm64.
    return total_sockets if arch == "arm64"

    die_ids = if cpu_numbers
      # Offline CPUs have no topology directory.
      sshable.cmd("cat :shelljoin_paths", shelljoin_paths: cpu_numbers.map { "/sys/devices/system/cpu/cpu#{it}/topology/die_id" })
    else
      sshable.cmd("cat /sys/devices/system/cpu/cpu*/topology/die_id")
    end.split("\n")
    die_ids.uniq.count
  end

  label def start
    arch = get_arch
    topo = vm_host&.byoh? ? get_byoh_topology : get_topology
    total_dies = count_dies(total_sockets: topo[:total_sockets], arch:, cpu_numbers: topo[:cpu_numbers])
    pop({arch:, **topo, total_dies:}.transform_keys(&:to_s))
  end
end
