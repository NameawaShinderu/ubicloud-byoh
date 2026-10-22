# frozen_string_literal: true

class Serializers::KubernetesCluster < Serializers::Base
  def self.serialize_internal(kc, options = {})
    base = {
      id: kc.ubid,
      name: kc.name,
      location: kc.location.display_name,
      display_state: kc.display_state,
      cp_node_count: kc.cp_node_count,
      node_size: kc.target_node_size,
      version: kc.version,
    }
    if options[:detailed]
      base[:cp_vms] = Serializers::Vm.serialize(kc.cp_vms_dataset.eager(:location).all)
      base[:nodepools] = Serializers::KubernetesNodepool.serialize(kc.nodepools(eager: {vms: Serializers::KubernetesNodepool::VMS_EAGER}, reload: true), {detailed: true})
      # BYOH sites run no Ubicloud DNS, so the API says where the
      # apiserver and the LoadBalancer Services are reached.
      if kc.location.byoh?
        base[:api_server_endpoint] = kc.byoh_api_server_url
        base[:services_endpoints] = kc.byoh_services_endpoints
      end
    end
    base
  end
end
