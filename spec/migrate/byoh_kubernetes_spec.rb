# frozen_string_literal: true

Sequel.extension :migration

# rubocop:disable RSpec/DescribeClass
# There is no class in this case.
RSpec.describe "migrate/20261021_byoh_kubernetes.rb" do
  # rubocop:enable RSpec/DescribeClass
  let(:migration) {
    # Sequel.migration registers each migration it defines; take ours back out.
    load File.expand_path("../../migrate/20261021_byoh_kubernetes.rb", __dir__)
    Sequel::Migration.descendants.pop
  }

  let(:location) { create_byoh_location }

  def set(id, value)
    DB.transaction(savepoint: true) { DB[:location].where(id:).update(byoh_kubernetes: value && Sequel.pg_jsonb(value)) }
  end

  it "migrates down and up again while no location has a setting" do
    location
    migration.apply(DB, :down)
    expect(DB[:location].columns!).not_to include(:byoh_kubernetes)
    migration.apply(DB, :up)
    expect(DB[:location].columns!).to include(:byoh_kubernetes)
  end

  it "refuses to migrate down while a location has a setting" do
    set(location.id, {"enabled" => false})
    expect { migration.apply(DB, :down) }.to raise_error(RuntimeError, /\Arefusing to migrate down: there are locations with a byoh_kubernetes setting/)
  end

  it "accepts a setting only on a BYOH location, with a boolean enabled and a known endpoint" do
    [{"enabled" => true}, {"enabled" => false, "endpoint" => "pool"}, {"enabled" => true, "endpoint" => "public", "hostname_suffix" => "k8s.example.com"}, nil].each do
      expect(set(location.id, it)).to eq 1
    end
    [{"enabled" => "true"}, {"endpoint" => "public"}, {"enabled" => true, "endpoint" => "vip"}, ["enabled"]].each do |value|
      expect { set(location.id, value) }.to raise_error(Sequel::CheckConstraintViolation, /location_byoh_kubernetes_check/)
    end
    expect { set(Location::HETZNER_FSN1_ID, {"enabled" => true}) }.to raise_error(Sequel::CheckConstraintViolation, /location_byoh_kubernetes_check/)
  end
end
