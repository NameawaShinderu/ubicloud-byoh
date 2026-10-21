# frozen_string_literal: true

# Narrows what bin/monitor watches to the model types named in
# MONITOR_RESOURCE_TYPES (Config.monitor_resource_types). A BYOH control
# plane uses it to run the load balancer and Kubernetes checks without
# the VmHost checks, which misjudge hosts without by-id disk links.
#
# A plain name ("KubernetesNode") keeps that type's pulse checks (the
# monitor and host-attached lists). Metric export is a separate opt-in,
# "KubernetesNode:metrics": without a metrics store (VictoriaMetrics,
# which BYOH sites do not run) an exported type only logs that the
# store is missing and pages about its growing backlog.
#
# Unset, bin/monitor's lists come back as they are.
module MonitorScope
  # Types of host_attached_types: they are scanned only for the VmHost
  # resources of the monitor list.
  HOST_PARENT = "VmHost"
  METRICS_SUFFIX = ":metrics"

  # apply(names, monitor_models:, host_attached_types:, metric_export_models:)
  # returns [monitor_models, host_attached_types, metric_export_models],
  # each keeping only the entries whose model is named. A name the lists
  # do not hold raises, so a typo stops the monitor at start instead of
  # silently watching nothing.
  def self.apply(names, monitor_models:, host_attached_types:, metric_export_models:)
    return [monitor_models, host_attached_types, metric_export_models] if names.nil?

    names = names.map(&:strip).reject(&:empty?).uniq
    raise ArgumentError, "MONITOR_RESOURCE_TYPES names no type" if names.empty?

    exported, checked = names.partition { it.end_with?(METRICS_SUFFIX) }
    exported = exported.map { it.delete_suffix(METRICS_SUFFIX) }

    pulse_known = (monitor_models + host_attached_types).map { model_name(it) }.uniq
    export_known = metric_export_models.map { model_name(it) }.uniq
    unknown = (checked - pulse_known) + (exported - export_known).map { it + METRICS_SUFFIX }
    unless unknown.empty?
      known = pulse_known + export_known.map { it + METRICS_SUFFIX }
      raise ArgumentError, "MONITOR_RESOURCE_TYPES names unknown types #{unknown.join(", ")}; bin/monitor knows #{known.sort.join(", ")}"
    end

    monitor_models, host_attached_types = [monitor_models, host_attached_types].map { |list| list.select { checked.include?(model_name(it)) } }
    metric_export_models = metric_export_models.select { exported.include?(model_name(it)) }
    if !host_attached_types.empty? && !checked.include?(HOST_PARENT)
      raise ArgumentError, "MONITOR_RESOURCE_TYPES names #{host_attached_types.map { model_name(it) }.join(", ")}, which bin/monitor checks only through #{HOST_PARENT}; name #{HOST_PARENT} too"
    end

    Clog.emit("monitor scoped", {monitor_scope: {types: names, monitor: monitor_models.map { model_name(it) }, metric_export: metric_export_models.map { model_name(it) }}})
    [monitor_models, host_attached_types, metric_export_models]
  end

  def self.model_name(type)
    (type.is_a?(Sequel::Dataset) ? type.model : type).name
  end
end
