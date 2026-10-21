# frozen_string_literal: true

# Managed Kubernetes on a BYOH location (docs/byoh/KUBERNETES.md).
#
# location.byoh_kubernetes is the location's opt-in and its Kubernetes
# settings: {"enabled": bool, "hostname_suffix"?, "endpoint"?: "public" |
# "pool", "service_cidr4"?, "pod_cidr4_base"?}. NULL means the location
# never offered Kubernetes. Only BYOH locations may carry it, so upstream
# locations keep upstream's Kubernetes behaviour.
Sequel.migration do
  up do
    alter_table(:location) do
      add_column :byoh_kubernetes, :jsonb
      add_constraint(:location_byoh_kubernetes_check, Sequel.lit(<<~SQL))
        byoh_kubernetes IS NULL OR (
          byoh_network IS NOT NULL
          AND jsonb_typeof(byoh_kubernetes) = 'object'
          AND coalesce(jsonb_typeof(byoh_kubernetes -> 'enabled') = 'boolean', false)
          AND coalesce(byoh_kubernetes ->> 'endpoint', 'public') IN ('public', 'pool')
        )
      SQL
    end
  end

  down do
    # Code without the column would offer upstream's locations only and
    # forget which BYOH locations run clusters.
    unless from(:location).exclude(byoh_kubernetes: nil).empty?
      raise "refusing to migrate down: there are locations with a byoh_kubernetes setting; run bin/byoh-host export-audit first and remove them"
    end

    alter_table(:location) do
      drop_constraint :location_byoh_kubernetes_check
      drop_column :byoh_kubernetes
    end
  end
end
