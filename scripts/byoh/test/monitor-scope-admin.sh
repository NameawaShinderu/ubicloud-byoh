#!/bin/bash
# Cases for the scoped monitor (MONITOR_RESOURCE_TYPES) in
# packaging/bin/ubicloud-admin, without systemd or root: the status
# check status_monitor and the env set value pattern MONITOR_TYPES_RE
# are cut out of the script and run against a stub systemctl.
#
# The same checks on a real systemd run in m4-admin.sh (privileged
# harness containers).
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
ADMIN=$ROOT/packaging/bin/ubicloud-admin

FAILS=0
fail() {
  echo "FAIL $*" >&2
  FAILS=$((FAILS + 1))
}

body=$(sed -n '/^status_monitor() {$/,/^}$/p' "$ADMIN")
[[ -n $body ]] || {
  echo "FAIL no status_monitor in $ADMIN" >&2
  exit 1
}
re_line=$(grep -E "^readonly MONITOR_TYPES_RE=" "$ADMIN") || {
  echo "FAIL no MONITOR_TYPES_RE in $ADMIN" >&2
  exit 1
}

# case SCOPE ENABLED ACTIVE EXPECTED: the line status_monitor prints.
check_status() {
  local out
  out=$(
    SCOPE=$1 ENABLED=$2 ACTIVE=$3
    # The stubs are called by the status_monitor eval'd below.
    # shellcheck disable=SC2329
    env_value() { printf '%s' "$SCOPE"; }
    # shellcheck disable=SC2329
    systemctl() {
      case $1 in
        is-enabled) echo "$ENABLED" ;;
        is-active) echo "$ACTIVE" ;;
      esac
    }
    # shellcheck disable=SC2329
    unit_state() { systemctl is-active "$1"; }
    # shellcheck disable=SC2329
    report() { printf '%s %s\n' "$1" "$2"; }
    # shellcheck disable=SC2329
    warn_line() { report warn "$1"; }
    eval "$body"
    status_monitor
  )
  [[ $out == "$4" ]] || fail "status scope='$1' enabled=$2 active=$3: got '$out', want '$4'"
}

check_status "" disabled inactive "ok unit: ubicloud-monitor disabled (expected until M9)"
check_status "" enabled active "warn unit: ubicloud-monitor is enabled; host health checks are meant to start with M9"
check_status "LoadBalancerVmPort,KubernetesNode" enabled active "ok unit: ubicloud-monitor active, scoped: LoadBalancerVmPort,KubernetesNode"
check_status "KubernetesNode" disabled active "warn unit: ubicloud-monitor active, scoped: KubernetesNode, but not enabled, so it does not start at boot (systemctl enable ubicloud-monitor)"
check_status "KubernetesNode" enabled activating "warn unit: ubicloud-monitor activating, but MONITOR_RESOURCE_TYPES scopes it to KubernetesNode (systemctl enable --now ubicloud-monitor; ubicloud-admin logs monitor)"
check_status "KubernetesNode" disabled inactive "warn unit: ubicloud-monitor inactive, but MONITOR_RESOURCE_TYPES scopes it to KubernetesNode (systemctl enable --now ubicloud-monitor; ubicloud-admin logs monitor)"

eval "$re_line"
for v in LoadBalancerVmPort LoadBalancerVmPort,KubernetesCluster,KubernetesNode VmHost,Vm KubernetesNode:metrics KubernetesNode,KubernetesNode:metrics; do
  [[ $v =~ $MONITOR_TYPES_RE ]] || fail "pattern refuses '$v'"
done
for v in "" "LoadBalancerVmPort," ",KubernetesNode" "KubernetesNode, Vm" "kubernetesNode" "Kubernetes-Node" "A,,B" "KubernetesNode:metric" ":metrics" "KubernetesNode:metrics:metrics"; do
  [[ ! $v =~ $MONITOR_TYPES_RE ]] || fail "pattern accepts '$v'"
done

# env set refuses a malformed value before it touches the env file.
# shellcheck disable=SC2016
grep -q 'key != MONITOR_RESOURCE_TYPES || $value =~ $MONITOR_TYPES_RE' "$ADMIN" ||
  fail "env set does not check MONITOR_RESOURCE_TYPES against MONITOR_TYPES_RE"

if ((FAILS)); then
  echo "monitor-scope-admin: $FAILS failure(s)" >&2
  exit 1
fi
echo "monitor-scope-admin: all cases pass"
