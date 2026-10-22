# frozen_string_literal: true

require "yaml"

# The kubeadm configuration bin/init-cluster writes: the InitConfiguration,
# ClusterConfiguration and KubeletConfiguration documents, built from the
# parameters the control plane sends on stdin. A missing parameter raises
# KeyError.
module KubernetesInitConfig
  # kubeadm's own serviceSubnet, which clusters keep unless the parameters
  # name another (a BYOH cluster's service network, service_subnet_cidr4).
  DEFAULT_SERVICE_SUBNET_CIDR4 = "10.96.0.0/12"

  def self.documents(params)
    cluster_name = params.fetch("cluster_name")
    lb_hostname = params.fetch("lb_hostname")
    port = params.fetch("port")
    private_subnet_cidr4 = params.fetch("private_subnet_cidr4")
    private_subnet_cidr6 = params.fetch("private_subnet_cidr6")
    node_name = params.fetch("node_name")
    node_ipv4 = params.fetch("node_ipv4")
    node_ipv6 = params.fetch("node_ipv6")
    service_subnet_cidr6 = params.fetch("service_subnet_cidr6")
    service_subnet_cidr4 = params.fetch("service_subnet_cidr4", DEFAULT_SERVICE_SUBNET_CIDR4)
    kubernetes_version = params["kubernetes_version"]

    init_config = {
      "apiVersion" => "kubeadm.k8s.io/v1beta4",
      "kind" => "InitConfiguration",
      "timeouts" => {
        "kubernetesAPICall" => "5m0s",
      },
      "nodeRegistration" => {
        "name" => node_name,
        "kubeletExtraArgs" => [
          {
            "name" => "node-ip",
            "value" => "#{node_ipv4},#{node_ipv6}",
          },
        ],
      },
    }

    cluster_config = {
      "apiVersion" => "kubeadm.k8s.io/v1beta4",
      "kind" => "ClusterConfiguration",
      "clusterName" => cluster_name,
      "controlPlaneEndpoint" => "#{lb_hostname}:#{port}",
      "apiServer" => {
        "certSANs" => [lb_hostname],
        "extraArgs" => [
          {
            "name" => "bind-address",
            "value" => "::",
          },
        ],
      },
      "networking" => {
        "podSubnet" => "#{private_subnet_cidr4},#{private_subnet_cidr6}",
        "serviceSubnet" => "#{service_subnet_cidr4},#{service_subnet_cidr6}",
      },
      "controllerManager" => {
        "extraArgs" => [
          {
            "name" => "allocate-node-cidrs",
            "value" => "false",
          },
        ],
      },
      "etcd" => {
        "local" => {
          "dataDir" => "/var/lib/etcd",
        },
      },
    }
    # BYOH: the pinned patch. Without it kubeadm resolves its stable-1
    # label on dl.k8s.io and can start a newer, unpinned patch.
    cluster_config["kubernetesVersion"] = kubernetes_version if kubernetes_version

    kubelet_config = {
      "apiVersion" => "kubelet.config.k8s.io/v1beta1",
      "kind" => "KubeletConfiguration",
      "serverTLSBootstrap" => true,
      "imageGCHighThresholdPercent" => 60,
      "imageGCLowThresholdPercent" => 50,
      "imageMaximumGCAge" => "168h",
    }

    [init_config, cluster_config, kubelet_config]
  end

  # The three documents as one YAML file.
  def self.yaml(params)
    documents(params).map(&:to_yaml).join("---\n")
  end
end
