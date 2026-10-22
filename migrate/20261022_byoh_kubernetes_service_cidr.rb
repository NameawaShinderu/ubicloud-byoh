# frozen_string_literal: true

# The IPv4 service network of a BYOH Kubernetes cluster
# (docs/byoh/KUBERNETES.md): the location's service_cidr4 when the
# cluster was created. init-cluster gives it to kubeadm, and every node's
# CNI points pods at its cluster DNS address, so a later change of the
# location's setting applies only to new clusters. NULL for upstream
# clusters, which keep kubeadm's 10.96.0.0/12.
Sequel.migration do
  up do
    alter_table(:kubernetes_cluster) do
      add_column :byoh_service_cidr4, :cidr
      add_constraint(:kubernetes_cluster_byoh_service_cidr4_check, Sequel.lit("family(byoh_service_cidr4) = 4"))
    end
  end

  down do
    # Without it, nodes joining an existing cluster would point their pods
    # at 10.96.0.10, which is not that cluster's DNS service.
    unless from(:kubernetes_cluster).exclude(byoh_service_cidr4: nil).empty?
      raise "refusing to migrate down: there are Kubernetes clusters with a byoh_service_cidr4; delete them first"
    end

    alter_table(:kubernetes_cluster) do
      drop_constraint :kubernetes_cluster_byoh_service_cidr4_check
      drop_column :byoh_service_cidr4
    end
  end
end
