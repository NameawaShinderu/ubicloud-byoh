# frozen_string_literal: true

# Whether a BYOH Kubernetes cluster keeps every node on one host
# (ByohKubernetesPlacement, docs/byoh/KUBERNETES.md), decided when the
# cluster is created. Later nodes (scale-up, replacement, upgrade) follow
# that decision rather than the location's current hosts and
# ula_underlay, so a spread cluster never collapses onto one host and a
# single-host cluster never spreads to a host its nodes cannot reach.
# NULL for upstream clusters.
Sequel.migration do
  up do
    alter_table(:kubernetes_cluster) do
      add_column :byoh_single_host, :boolean
    end
  end

  down do
    # Without it, later nodes of a single-host cluster would be placed on
    # any host, which its other nodes may not reach.
    unless from(:kubernetes_cluster).where(byoh_single_host: true).empty?
      raise "refusing to migrate down: there are single-host BYOH Kubernetes clusters; delete them first"
    end

    alter_table(:kubernetes_cluster) do
      drop_column :byoh_single_host
    end
  end
end
