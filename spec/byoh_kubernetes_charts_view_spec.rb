# frozen_string_literal: true

require_relative "spec_helper"

# rubocop:disable RSpec/DescribeClass
# U1: the cluster charts tab renders byte for byte as upstream's
# template (byoh-driver 085e09592) for every cluster but a BYOH one on a
# site without a metrics store.
RSpec.describe "Kubernetes cluster charts view" do
  # rubocop:enable RSpec/DescribeClass

  let(:upstream_charts) {
    <<~ERB
      <% @enable_echarts = true %>

      <%== part("components/metrics_charts", resource: @kc, metrics: Metrics::KUBERNETES_METRICS, running_subject: "cluster", nodes: @kc.all_nodes) %>
    ERB
  }

  let(:template) { File.read(File.join(Config.root, "views/kubernetes-cluster/charts.erb")) }

  def render(template, unavailable)
    scope = Object.new
    kc = instance_double(KubernetesCluster, byoh_metrics_unavailable?: unavailable, all_nodes: [])
    scope.instance_variable_set(:@kc, kc)
    scope.define_singleton_method(:part) { |name, **kw| "PART #{name} #{kw[:running_subject]}" }
    scope.instance_eval(Erubi::Engine.new(template, escape: true, freeze: true).src)
  end

  it "renders upstream's output when metrics are available" do
    expect(render(template, false)).to eq render(upstream_charts, false)
  end

  it "renders the notice instead when the site has no metrics store" do
    output = render(template, true)
    expect(output).to include 'id="metrics-unavailable"'
    expect(output).not_to include "PART"
  end
end
