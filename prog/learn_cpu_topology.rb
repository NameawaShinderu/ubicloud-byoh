# frozen_string_literal: true

class Prog::LearnCpuTopology < Prog::Base
  subject_is :sshable, :vm_host

  def self.assemble(vm_host_id)
    fail "No existing VmHost" unless VmHost[vm_host_id]

    Strand.create(prog: "LearnCpuTopology", label: "start", stack: [{"subject_id" => vm_host_id}])
  end

  label def start
    if retval
      cpu_numa_nodes = retval.fetch("cpu_numa_nodes")
      cpu_cores = retval.fetch("cpu_cores")
      cpus = vm_host.cpus_dataset
      cpu_count = cpus.count
      fail "VmHost has no vm_host_cpu rows to update" if cpu_count.zero?

      if (cpu_numbers = retval["cpu_numbers"])
        # A BYOH host reports its online CPU numbers, which can have gaps.
        # A host registered before LearnCpu skipped offline CPUs still has
        # rows for them; they are left as they are.
        missing = cpu_numbers - cpus.select_map(:cpu_number)
        fail "lscpu reported cpus #{missing.join(",")} that have no vm_host_cpu row" unless missing.empty?

        cpus = cpus.where(cpu_number: cpu_numbers)
      else
        fail "lscpu reported #{cpu_cores.size} cpus, but VmHost has #{cpu_count} vm_host_cpu rows" if cpu_cores.size != cpu_count

        cpu_numbers = (0...cpu_count).to_a
      end

      numa_node_by_cpu_number = cpu_numbers.zip(cpu_numa_nodes).to_h
      core_number_by_cpu_number = cpu_numbers.zip(cpu_cores).to_h
      updated = cpus.update(
        # Without numa data every branch is NULL, which PostgreSQL types as text.
        numa_node: Sequel.case(numa_node_by_cpu_number, nil, :cpu_number).cast(:integer),
        core_number: Sequel.case(core_number_by_cpu_number, nil, :cpu_number),
      )

      pop("updated numa_node and core_number for #{updated} cpus")
    end

    push Prog::LearnCpu
  end
end
