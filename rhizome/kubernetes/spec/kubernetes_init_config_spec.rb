# frozen_string_literal: true

require_relative "../lib/kubernetes_init_config"

RSpec.describe KubernetesInitConfig do
  let(:params) {
    {
      "cluster_name" => "kc1", "lb_hostname" => "kc1.k8s.internal", "port" => 443,
      "private_subnet_cidr4" => "172.20.0.0/16", "private_subnet_cidr6" => "fd10::/64",
      "node_name" => "node-1", "node_ipv4" => "172.20.0.5", "node_ipv6" => "fd10::5",
      "service_subnet_cidr6" => "fdaa::/108",
    }
  }

  # What upstream's bin/init-cluster wrote for these parameters, byte for
  # byte.
  let(:upstream_yaml) {
    <<~YAML
      ---
      apiVersion: kubeadm.k8s.io/v1beta4
      kind: InitConfiguration
      timeouts:
        kubernetesAPICall: 5m0s
      nodeRegistration:
        name: node-1
        kubeletExtraArgs:
        - name: node-ip
          value: 172.20.0.5,fd10::5
      ---
      ---
      apiVersion: kubeadm.k8s.io/v1beta4
      kind: ClusterConfiguration
      clusterName: kc1
      controlPlaneEndpoint: kc1.k8s.internal:443
      apiServer:
        certSANs:
        - kc1.k8s.internal
        extraArgs:
        - name: bind-address
          value: "::"
      networking:
        podSubnet: 172.20.0.0/16,fd10::/64
        serviceSubnet: 10.96.0.0/12,fdaa::/108
      controllerManager:
        extraArgs:
        - name: allocate-node-cidrs
          value: 'false'
      etcd:
        local:
          dataDir: "/var/lib/etcd"
      ---
      ---
      apiVersion: kubelet.config.k8s.io/v1beta1
      kind: KubeletConfiguration
      serverTLSBootstrap: true
      imageGCHighThresholdPercent: 60
      imageGCLowThresholdPercent: 50
      imageMaximumGCAge: 168h
    YAML
  }

  describe ".yaml" do
    it "is upstream's configuration, with kubeadm's service network, without service_subnet_cidr4" do
      expect(described_class.yaml(params)).to eq upstream_yaml
    end

    it "gives kubeadm the cluster's service network when service_subnet_cidr4 is given" do
      byoh = params.merge("service_subnet_cidr4" => "10.96.0.0/16")
      expect(described_class.yaml(byoh)).to eq upstream_yaml.sub("serviceSubnet: 10.96.0.0/12,fdaa::/108", "serviceSubnet: 10.96.0.0/16,fdaa::/108")
      expect(described_class.documents(byoh)[1]["networking"]).to eq("podSubnet" => "172.20.0.0/16,fd10::/64", "serviceSubnet" => "10.96.0.0/16,fdaa::/108")
    end

    it "pins kubeadm to the given kubernetes_version" do
      byoh = params.merge("kubernetes_version" => "v1.37.1")
      expect(described_class.yaml(byoh)).to eq upstream_yaml.sub(%(dataDir: "/var/lib/etcd"\n), %(dataDir: "/var/lib/etcd"\nkubernetesVersion: v1.37.1\n))
      expect(described_class.documents(byoh)[1]["kubernetesVersion"]).to eq "v1.37.1"
      expect(described_class.documents(params)[1]).not_to have_key("kubernetesVersion")
    end
  end

  describe ".documents" do
    it "raises KeyError naming a missing parameter" do
      expect { described_class.documents(params.except("node_ipv6")) }.to raise_error(KeyError) { |e| expect(e.key).to eq "node_ipv6" }
    end
  end
end
