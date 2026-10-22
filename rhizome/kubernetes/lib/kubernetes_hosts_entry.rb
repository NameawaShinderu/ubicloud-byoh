# frozen_string_literal: true

require "ipaddr"
require_relative "../../common/lib/util"

# A marked block in /etc/hosts that maps a BYOH cluster's internal
# apiserver name to its control-plane nodes (bin/sync-hosts-entry). The
# block is replaced as a whole, so running it again changes nothing.
class KubernetesHostsEntry
  BEGIN_MARKER = "# BEGIN Ubicloud Kubernetes endpoint"
  END_MARKER = "# END Ubicloud Kubernetes endpoint"
  NAME = /\A(?=.{1,253}\z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

  def initialize(name, ips, path: "/etc/hosts")
    raise ArgumentError, "invalid name #{name.inspect}" unless name.is_a?(String) && NAME.match?(name)
    raise ArgumentError, "ips must be a list" unless ips.is_a?(Array)
    ips.each do |ip|
      raise ArgumentError, "invalid IPv4 address #{ip.inspect}" unless ip.is_a?(String) && ipv4?(ip)
    end
    @name = name
    @ips = ips.uniq
    @path = path
  end

  # The file with the block replaced; without addresses, removed.
  def render(text)
    lines = text.lines
    if (first = lines.index { |l| l.chomp == BEGIN_MARKER })
      last = lines[first..].index { |l| l.chomp == END_MARKER }
      raise "#{@path} has #{BEGIN_MARKER.inspect} without #{END_MARKER.inspect}" unless last
      lines.slice!(first, last + 1)
    end
    kept = lines.join
    return kept if @ips.empty?

    kept += "\n" unless kept.empty? || kept.end_with?("\n")
    kept + [BEGIN_MARKER, *@ips.map { |ip| "#{ip} #{@name}" }, END_MARKER].join("\n") + "\n"
  end

  # Writes the file only when the block changes; true when it did.
  def sync
    text = File.read(@path)
    updated = render(text)
    return false if updated == text

    safe_write_to_file(@path, updated, perm: 0o644)
    true
  end

  private

  def ipv4?(ip)
    return false unless ip.match?(/\A\d{1,3}(?:\.\d{1,3}){3}\z/)

    IPAddr.new(ip)
    true
  rescue IPAddr::InvalidAddressError
    false
  end
end
