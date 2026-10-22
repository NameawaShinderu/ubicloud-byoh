# frozen_string_literal: true

class UbiCli
  on("kc").run_on("show") do
    desc "Show details for a Kubernetes cluster"

    fields = %w[id name location display-state cp-node-count node-size version nodepools cp-vms].freeze.each(&:freeze)
    # Only clusters on BYOH locations have these. -f takes them only when
    # the API returned them, and the help does not list them, so other
    # clusters behave as they did before (U1).
    byoh_fields = %w[api-server-endpoint services-endpoints].freeze.each(&:freeze)
    all_fields = fields.dup.insert(fields.index("version") + 1, *byoh_fields).freeze
    nodepool_fields = %w[id name node-count node-size version vms].freeze.each(&:freeze)
    vm_fields = %w[id name state location size unix-user storage-size-gib ip6 ip4-enabled ip4].freeze.each(&:freeze)

    options("ubi kc (location/kc-name | kc-id) show [options]", key: :kc_show) do
      on("-f", "--fields=fields", "show specific fields (comma separated)")
      on("-n", "--nodepool-fields=fields", "show specific nodepool fields (comma separated)")
      on("-v", "--vm-fields=fields", "show specific virtual machine fields (comma separated)")
    end
    help_option_values("Fields:", fields)
    help_option_values("Nodepool Fields:", nodepool_fields)
    help_option_values("Virtual Machine Fields:", vm_fields)

    run do |opts, cmd|
      data = sdk_object.info
      opts = opts[:kc_show]
      shown_fields = all_fields - byoh_fields.reject { data.values.key?(it.tr("-", "_").to_sym) }
      keys = underscore_keys(check_fields(opts[:fields], shown_fields, "kc show -f option", cmd))
      nodepool_keys = underscore_keys(check_fields(opts[:"nodepool-fields"], nodepool_fields, "kc show -n option", cmd))
      vm_keys = underscore_keys(check_fields(opts[:"vm-fields"], vm_fields, "kc show -v option", cmd))

      body = []

      each_with_dashed(keys) do |key, display_key|
        case key
        when :nodepools
          data[key].each_with_index do |nodepool, i|
            body << "nodepool " << (i + 1).to_s << ":\n"
            each_with_dashed(nodepool_keys) do |np_key, display_np_key|
              if np_key == :vms
                nodepool[np_key].each_with_index do |vm, i|
                  body << "  vm " << (i + 1).to_s << ":\n"
                  each_with_dashed(vm_keys) do |vm_key, display_vm_key|
                    body << "    " << display_vm_key << ": " << vm[vm_key].to_s << "\n"
                  end
                end
              else
                body << "  " << display_np_key << ": " << nodepool[np_key].to_s << "\n"
              end
            end
          end
        when :services_endpoints
          body << display_key << ": " << data[key].join(", ") << "\n"
        when :cp_vms
          data[key].each_with_index do |vm, i|
            body << "cp-vms " << (i + 1).to_s << ":\n"
            each_with_dashed(vm_keys) do |vm_key, display_vm_key|
              body << "  " << display_vm_key << ": " << vm[vm_key].to_s << "\n"
            end
          end
        else
          body << display_key << ": " << data[key].to_s << "\n"
        end
      end

      response(body)
    end
  end
end
