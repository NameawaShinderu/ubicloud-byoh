#!/bin/bash
# Cases for the scoped monitor (MONITOR_RESOURCE_TYPES) in
# packaging/bin/ubicloud-admin, without systemd or root: the status
# check status_monitor (with monitor_scope_run) and the env set value
# pattern MONITOR_TYPES_RE are cut out of the script and run against a
# stub systemctl and journalctl. Likewise the scoped-monitor branch of
# install.sh's step_units, and the UBI_MONITOR_RESOURCE_TYPES refusal
# and step 8 (.env.rb) of bootstrap-dev-ctrl-plane.sh, run in a temp
# directory.
#
# The same checks on a real systemd run in m4-admin.sh (privileged
# harness containers).
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
ADMIN=$ROOT/packaging/bin/ubicloud-admin
INSTALL=$ROOT/scripts/byoh/install.sh
BOOT=$ROOT/scripts/byoh/bootstrap-dev-ctrl-plane.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILS=0
fail() {
  echo "FAIL $*" >&2
  FAILS=$((FAILS + 1))
}

body=$(sed -n '/^status_monitor() {$/,/^}$/p' "$ADMIN")
run_body=$(sed -n '/^monitor_scope_run() {$/,/^}$/p' "$ADMIN")
[[ -n $body && -n $run_body ]] || {
  echo "FAIL no status_monitor or monitor_scope_run in $ADMIN" >&2
  exit 1
}
re_line=$(grep -E "^readonly MONITOR_TYPES_RE=" "$ADMIN") || {
  echo "FAIL no MONITOR_TYPES_RE in $ADMIN" >&2
  exit 1
}

# check_status SCOPE ENABLED ACTIVE RESTARTS LOGGED EXPECTED: the line
# status_monitor prints. RESTARTS is systemd's NRestarts; LOGGED=1 makes
# the current invocation's journal hold bin/monitor's "monitor scoped".
check_status() {
  local out
  out=$(
    SCOPE=$1 ENABLED=$2 ACTIVE=$3 RESTARTS=$4 LOGGED=$5
    # The stubs are called by the functions eval'd below.
    # shellcheck disable=SC2329
    env_value() { printf '%s' "$SCOPE"; }
    # shellcheck disable=SC2329
    systemctl() {
      case $1 in
        is-enabled) echo "$ENABLED" ;;
        is-active) echo "$ACTIVE" ;;
        show)
          case $3 in
            InvocationID) echo 0123abcd ;;
            NRestarts) echo "$RESTARTS" ;;
          esac
          ;;
      esac
    }
    # shellcheck disable=SC2329
    journalctl() {
      [[ " $* " == *" _SYSTEMD_INVOCATION_ID=0123abcd "* ]] || return 0
      echo '{"message":"loading"}'
      if [[ $LOGGED == 1 ]]; then
        echo '{"monitor_scope":{"types":["KubernetesNode"]},"message":"monitor scoped"}'
      fi
    }
    # shellcheck disable=SC2329
    unit_state() { systemctl is-active "$1"; }
    # shellcheck disable=SC2329
    report() { printf '%s %s\n' "$1" "$2"; }
    # shellcheck disable=SC2329
    warn_line() { report warn "$1"; }
    eval "$run_body"
    eval "$body"
    status_monitor
  )
  [[ $out == "$6" ]] || fail "status scope='$1' enabled=$2 active=$3 restarts=$4 logged=$5: got '$out', want '$6'"
}

S=LoadBalancerVmPort,KubernetesNode
check_status "" disabled inactive 0 0 "ok unit: ubicloud-monitor disabled (expected until M9)"
check_status "" enabled active 0 0 "warn unit: ubicloud-monitor is enabled; host health checks are meant to start with M9"
check_status "$S" enabled active 0 1 "ok unit: ubicloud-monitor active, scoped: $S"
# Earlier restarts do not matter once the current run applied the scope.
check_status "$S" enabled active 3 1 "ok unit: ubicloud-monitor active, scoped: $S"
check_status "KubernetesNode" disabled active 0 1 "warn unit: ubicloud-monitor active, scoped: KubernetesNode, but not enabled, so it does not start at boot (systemctl enable ubicloud-monitor)"
# A crash loop on a bad name: active between restarts, never logs the scope.
check_status "LoadBalancer,KubernetesNode" enabled active 7 0 "warn unit: ubicloud-monitor restarted 7 times and its current run has not applied the scope LoadBalancer,KubernetesNode; bin/monitor stops at start on a name it does not know (ubicloud-admin logs monitor)"
check_status "$S" enabled active 0 0 "warn unit: ubicloud-monitor active, but it has not logged its scope $S yet; it may still be loading (run status again in a minute; ubicloud-admin logs monitor)"
check_status "$S" enabled active "" 0 "warn unit: ubicloud-monitor active, but it has not logged its scope $S yet; it may still be loading (run status again in a minute; ubicloud-admin logs monitor)"
check_status "KubernetesNode" enabled activating 4 0 "warn unit: ubicloud-monitor activating, but MONITOR_RESOURCE_TYPES scopes it to KubernetesNode (systemctl enable --now ubicloud-monitor; ubicloud-admin logs monitor)"
check_status "KubernetesNode" disabled inactive 0 0 "warn unit: ubicloud-monitor inactive, but MONITOR_RESOURCE_TYPES scopes it to KubernetesNode (systemctl enable --now ubicloud-monitor; ubicloud-admin logs monitor)"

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

# --- install.sh step_units: the monitor lines ---------------------------
units_body=$(sed -n '/^  # MONITOR_RESOURCE_TYPES scopes the monitor (ubicloud-admin env), so$/,/^}$/p' "$INSTALL")
[[ -n $units_body ]] || fail "no scoped-monitor branch in install.sh step_units"
# check_units SCOPE ENABLED EXPECTED: what the branch reports.
check_units() {
  local out
  out=$(
    SCOPE=$1 ENABLED=$2
    # ENV_FILE and KV are read by the eval'd branch.
    # shellcheck disable=SC2034
    ENV_FILE=/nonexistent
    declare -A KV=()
    # shellcheck disable=SC2329
    kv_read() {
      KV=()
      # shellcheck disable=SC2034
      [[ -z $SCOPE ]] || KV[MONITOR_RESOURCE_TYPES]=$SCOPE
    }
    # shellcheck disable=SC2329
    systemctl() { [[ $1 == is-enabled ]] && echo "$ENABLED"; }
    # shellcheck disable=SC2329
    report() { printf '%s %s\n' "$1" "$2"; }
    eval "units_monitor() {
$units_body"
    units_monitor
  )
  [[ $out == "$3" ]] || fail "install.sh units scope='$1' enabled=$2: got '$out', want '$3'"
}
check_units "" disabled ""
check_units "KubernetesNode" disabled ""
check_units "" enabled "warn units: ubicloud-monitor is enabled; it is meant to stay disabled until M9"
check_units "LoadBalancerVmPort,KubernetesNode" enabled "ok units: ubicloud-monitor enabled, scoped: LoadBalancerVmPort,KubernetesNode"

# --- bootstrap-dev-ctrl-plane.sh: refusal and .env.rb --------------------
refusal=$(sed -n '/^monitor_types_re=/,/^fi$/p' "$BOOT")
[[ -n $refusal ]] || fail "no UBI_MONITOR_RESOURCE_TYPES refusal in the dev bootstrap"
# boot_refuses VALUE: whether the refusal stops a run with VALUE.
boot_refuses() {
  (
    UBI_MONITOR_RESOURCE_TYPES=$1
    # shellcheck disable=SC2329
    refuse() {
      echo "refused: $*"
      exit 1
    }
    eval "$refusal"
  ) >/dev/null
  (($? == 1))
}
for v in "" KubernetesNode LoadBalancerVmPort,KubernetesCluster,KubernetesNode KubernetesNode:metrics; do
  ! boot_refuses "$v" || fail "dev bootstrap refuses UBI_MONITOR_RESOURCE_TYPES='$v'"
done
for v in "kubernetes node" "KubernetesNode," $'KubernetesNode\n"; system("id") #' 'Kubernetes"Node'; do
  boot_refuses "$v" || fail "dev bootstrap takes UBI_MONITOR_RESOURCE_TYPES='$v'"
done
# The refusal comes before anything changes: before step 1.
[[ $(grep -n '^monitor_types_re=' "$BOOT" | cut -d: -f1) -lt $(grep -n '^step "1' "$BOOT" | head -1 | cut -d: -f1) ]] ||
  fail "the UBI_MONITOR_RESOURCE_TYPES refusal is not before step 1"

step8=$(sed -n '/^step "8. .env.rb"$/,/^# --- Step 9/p' "$BOOT")
[[ -n $step8 ]] || fail "no step 8 in the dev bootstrap"
# run_step8 DIR VALUE: step 8 in DIR with UBI_MONITOR_RESOURCE_TYPES=VALUE.
run_step8() {
  (
    cd "$1"
    # The variables step 8 reads.
    # shellcheck disable=SC2034
    UBI_MONITOR_RESOURCE_TYPES=$2 UBI_BILLING_RATES_DIR=$1/rates UBI_RACK_ENV=development
    # shellcheck disable=SC2034
    UBI_DB_NAME=clover_test UBI_BASE_URL=http://192.0.2.1:3000
    # shellcheck disable=SC2329
    step() { :; }
    eval "$step8"
  )
}
mkdir "$TMP/new" "$TMP/plain" "$TMP/old"
out=$(run_step8 "$TMP/new" KubernetesNode,LoadBalancerVmPort)
grep -qx 'ENV\["MONITOR_RESOURCE_TYPES"\] ||= "KubernetesNode,LoadBalancerVmPort"' "$TMP/new/.env.rb" ||
  fail "a new .env.rb does not set the scope: $(cat "$TMP/new/.env.rb")"
[[ $(stat -c %a "$TMP/new/.env.rb") == 600 ]] || fail "the new .env.rb is not 0600"
grep -q 'WARNING' <<<"$out" && fail "a new .env.rb warned: $out"
ruby_ok=1
command -v ruby >/dev/null || ruby_ok=0
if ((ruby_ok)); then
  ruby -e 'load ARGV[0]; exit(ENV["MONITOR_RESOURCE_TYPES"] == "KubernetesNode,LoadBalancerVmPort" ? 0 : 1)' "$TMP/new/.env.rb" ||
    fail "the new .env.rb does not load with the scope"
fi
run_step8 "$TMP/plain" "" >/dev/null
grep -q MONITOR_RESOURCE_TYPES "$TMP/plain/.env.rb" && fail "a new .env.rb without UBI_MONITOR_RESOURCE_TYPES names the key"
printf '# frozen_string_literal: true\nENV["BASE_URL"] ||= "x"\nENV["BILLING_RATES_EXTRA_DIR"] ||= "y"\n' >"$TMP/old/.env.rb"
before=$(sha256sum <"$TMP/old/.env.rb")
out=$(run_step8 "$TMP/old" KubernetesNode)
[[ $(sha256sum <"$TMP/old/.env.rb") == "$before" ]] || fail "step 8 rewrote an existing .env.rb"
if ! grep -q 'WARNING: UBI_MONITOR_RESOURCE_TYPES is set, but the existing .env.rb is not rewritten' <<<"$out" ||
  ! grep -qF 'Add: ENV["MONITOR_RESOURCE_TYPES"] ||= "KubernetesNode"' <<<"$out"; then
  fail "an existing .env.rb without the key got no warning: $out"
fi
out=$(run_step8 "$TMP/old" "")
grep -q 'MONITOR_RESOURCE_TYPES' <<<"$out" && fail "an unset UBI_MONITOR_RESOURCE_TYPES warned: $out"

if ((FAILS)); then
  echo "monitor-scope-admin: $FAILS failure(s)" >&2
  exit 1
fi
echo "monitor-scope-admin: all cases pass"
