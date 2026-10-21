# frozen_string_literal: true

# The pinned node packages of each Kubernetes minor version that BYOH
# nodes install on first boot (docs/byoh/KUBERNETES.md). A BYOH location
# offers only the minors pinned here: without a pin a node would install
# whatever the package repositories serve that day.
#
# Each value is the minor's pin set, or nil while it has not been fetched
# and checked. The first-boot install fills these in; until then BYOH
# locations offer no version, and bin/byoh-location warns about it.
#
# No minor may be pinned before nodes take the location's service
# network (--k8s-service-cidr): init-cluster and the CNI still use
# kubeadm's 10.96.0.0/12, and spec/lib/byoh_k8s_pins_spec.rb fails while
# they do and a pin is set.
module ByohK8sPins
  PINS = {
    "v1.37" => nil,
    "v1.36" => nil,
  }.freeze

  def self.pinned?(version)
    !PINS[version].nil?
  end

  def self.pinned_versions
    PINS.keys.select { pinned?(it) }
  end
end
