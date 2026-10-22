#!/bin/bash
# Cases for ubicloud-admin k8s and install.sh --kubernetes without
# systemd, root or a database: k8s_plan (what bin/byoh-k8s may make it
# write), k8s_env_write against a temp env file, k8s_change enable and
# its undo with systemctl stubbed, take_lock under an inherited lock, the usage refusals of cmd_k8s, the --dev dry run,
# k8s etcd-snapshot's fixed directory, backup_etcd_snapshots with a
# real age, and install.sh's refusal of --kubernetes outside the
# default stage.
#
# The same command on a real systemd runs in run.sh k8s-enable
# (privileged harness containers).
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
ADMIN=$ROOT/packaging/bin/ubicloud-admin
INSTALL=$ROOT/scripts/byoh/install.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAILS=0
fail() {
  echo "FAIL $*" >&2
  FAILS=$((FAILS + 1))
}

cut_fn() {
  local body
  body=$(sed -n "/^$1() {\$/,/^}\$/p" "$ADMIN")
  [[ -n $body ]] || {
    echo "FAIL no $1 in $ADMIN" >&2
    exit 1
  }
  printf '%s\n' "$body"
}

# The functions under test, and the constants they read, in a file
# each case sources in a subshell.
LIB=$TMP/lib.sh
{
  grep -E "^readonly (KEY_RE|DENIED_KEY_RE|MONITOR_TYPES_RE|K8S_KEY_RE|K8S_LOG_RE|UUID_RE)=" "$ADMIN"
  echo 'declare -A KV=(); KV_KEYS=() KV_LINES=() K8S_SET=() K8S_UNSET=() WORK=""'
  cut_fn kv_read
  cut_fn k8s_plan
  cut_fn k8s_env_write
  cut_fn take_lock
} >"$LIB"
LIB_CHANGE=$TMP/lib_change.sh
{
  echo 'K8S_ENABLED_MONITOR=0'
  cut_fn k8s_env_undo
  cut_fn k8s_change
} >"$LIB_CHANGE"
[[ $(grep -c '^readonly' "$LIB") == 6 ]] || {
  echo "FAIL the constants of k8s_plan are not all in $ADMIN" >&2
  exit 1
}

stubs() {
  # Called by the sourced functions.
  # shellcheck disable=SC2329
  die() {
    echo "die: $1"
    exit 3
  }
  # shellcheck disable=SC2329
  make_work() {
    WORK=$TMP/work
    mkdir -p "$WORK"
  }
  # The real install sets root:root, which needs root.
  # shellcheck disable=SC2329
  install() {
    local a=()
    while [[ $# -gt 0 ]]; do
      case $1 in
        -o | -g) shift ;;
        *) a+=("$1") ;;
      esac
      shift
    done
    command install "${a[@]}"
  }
}

UUID=0f8d0e3c-1d5a-4a3e-9b1e-2a7f5c6d8e90
ENABLE_OUT="KUBERNETES_SERVICE_PROJECT_ID='$UUID'
KUBERNETES_BYOH_ONLY='true'
MONITOR_RESOURCE_TYPES='LoadBalancerVmPort,KubernetesCluster,KubernetesNode'"

# plan OUTPUT: prints K8S_SET and K8S_UNSET, or the die line.
plan() {
  (
    stubs
    # shellcheck source=/dev/null
    . "$LIB"
    k8s_plan "$1"
    printf 'set %s\n' "${K8S_SET[@]}"
    printf 'unset %s\n' "${K8S_UNSET[@]}"
  ) 2>&1 || true
}

out=$(plan "$ENABLE_OUT")
[[ $out == "set KUBERNETES_SERVICE_PROJECT_ID=$UUID
set KUBERNETES_BYOH_ONLY=true
set MONITOR_RESOURCE_TYPES=LoadBalancerVmPort,KubernetesCluster,KubernetesNode
unset " ]] || fail "plan of enable's output: $out"
out=$(plan "MONITOR_RESOURCE_TYPES='PostgresServer'
unset KUBERNETES_SERVICE_PROJECT_ID
unset KUBERNETES_BYOH_ONLY")
[[ $out == "set MONITOR_RESOURCE_TYPES=PostgresServer
unset KUBERNETES_SERVICE_PROJECT_ID
unset KUBERNETES_BYOH_ONLY" ]] || fail "plan of disable's output: $out"

out=$(plan "{\"byoh_operator_action\":{\"command\":\"byoh-k8s enable\",\"result\":\"ok\"},\"message\":\"byoh operator action\",\"time\":\"2026-10-22 07:00:00 +0000\"}
$ENABLE_OUT")
[[ $out == "set KUBERNETES_SERVICE_PROJECT_ID=$UUID
set KUBERNETES_BYOH_ONLY=true
set MONITOR_RESOURCE_TYPES=LoadBalancerVmPort,KubernetesCluster,KubernetesNode
unset " ]] || fail "plan skips a JSON log line before the settings: $out"

check_refused() {
  local out
  out=$(plan "$1")
  [[ $out == "die: $2" ]] || fail "plan '$1': got '$out', want 'die: $2'"
}
check_refused "BASE_URL='https://evil.example'" "bin/byoh-k8s printed BASE_URL, which k8s does not write"
check_refused "unset CLOVER_DATABASE_URL" "bin/byoh-k8s printed unset CLOVER_DATABASE_URL, which k8s does not write"
check_refused "KUBERNETES_SERVICE_PROJECT_ID='not-a-uuid'" "bin/byoh-k8s printed a KUBERNETES_SERVICE_PROJECT_ID that is not a UUID"
check_refused "KUBERNETES_BYOH_ONLY='yes'" "bin/byoh-k8s printed a KUBERNETES_BYOH_ONLY that is not true or false"
check_refused "MONITOR_RESOURCE_TYPES='a b'" "bin/byoh-k8s printed a malformed MONITOR_RESOURCE_TYPES"
check_refused "created service project" "bin/byoh-k8s printed a line that is neither KEY='value' nor unset KEY"
check_refused "" "bin/byoh-k8s printed no setting"

# change WEB_RC_SEQ ENABLED_BEFORE: runs k8s_change enable against a
# temp env file with systemctl, bin/byoh-k8s and wait_web stubbed.
# wait_web returns the codes of WEB_RC_SEQ in turn; the monitor unit is
# ENABLED_BEFORE (enabled or disabled). Prints the report lines, the
# systemctl calls and the env file.
change() {
  (
    exec 2>&1
    stubs
    ENV_FILE=$TMP/env.change
    printf "RACK_ENV='production'\n" >"$ENV_FILE"
    # shellcheck source=/dev/null
    . "$LIB"
    # shellcheck source=/dev/null
    . "$LIB_CHANGE"
    read -ra web_rcs <<<"$1"
    printf '%s\n' "${web_rcs[@]}" >"$TMP/web_rcs"
    : >"$TMP/systemctl.log"
    # shellcheck disable=SC2329
    take_lock() { :; }
    # shellcheck disable=SC2329
    ruby_as() { printf '%s\n' "$ENABLE_OUT"; }
    # shellcheck disable=SC2329
    report() { echo "report $1 $2"; }
    # shellcheck disable=SC2329
    unit_state() { echo active; }
    # shellcheck disable=SC2329
    wait_web() {
      local rc
      rc=$(head -n1 "$TMP/web_rcs")
      sed -i 1d "$TMP/web_rcs"
      return "$rc"
    }
    # is-enabled answers ENABLED_BEFORE.
    # shellcheck disable=SC2329
    systemctl() {
      echo "systemctl $*" >>"$TMP/systemctl.log"
      if [[ $1 == is-enabled ]]; then echo "$ENABLED_BEFORE"; fi
    }
    ENABLED_BEFORE=$2
    # die exits; the subshell keeps the lines after it.
    (k8s_change enable 1) || true
    echo "--"
    grep -v is-enabled "$TMP/systemctl.log"
    echo "--"
    cat "$ENV_FILE"
  ) || true
}

out=$(change "1 0" disabled)
[[ $out == *"report fail services: web does not answer 120 s after the restart; putting the old $TMP/env.change back"* ]] || fail "undo: no fail report: $out"
[[ $out == *"die: k8s enable is undone: web did not answer with the new settings"* ]] || fail "undo: no die: $out"
[[ $out == *"--
systemctl enable ubicloud-monitor
systemctl try-restart ubicloud.target
systemctl disable --now ubicloud-monitor
systemctl try-restart ubicloud.target
--
RACK_ENV='production'" ]] || fail "undo after this run enabled the monitor: $out"
out=$(change "1 0" enabled)
[[ $out == *"--
systemctl try-restart ubicloud.target
systemctl try-restart ubicloud.target
--
RACK_ENV='production'" ]] || fail "undo leaves a monitor that was enabled before: $out"
out=$(change "0" disabled)
[[ $out == *"report changed services: restarted ubicloud.target; web answers"* && $out == *"--
systemctl enable ubicloud-monitor
systemctl try-restart ubicloud.target
--"* ]] || fail "enable with web answering: $out"

# write ENV_CONTENT OUTPUT: applies OUTPUT to an env file holding
# ENV_CONTENT; prints "changed" or "same", then the file.
write() {
  (
    stubs
    ENV_FILE=$TMP/env
    printf '%s' "$1" >"$ENV_FILE"
    # shellcheck source=/dev/null
    . "$LIB"
    k8s_plan "$2"
    if k8s_env_write; then echo changed; else echo same; fi
    cat "$ENV_FILE"
  ) 2>&1
}

BASE="# Written by scripts/byoh/install.sh
RACK_ENV='production'
MONITOR_RESOURCE_TYPES='PostgresServer'
"
out=$(write "$BASE" "$ENABLE_OUT")
[[ $out == "changed
# Written by scripts/byoh/install.sh
RACK_ENV='production'
MONITOR_RESOURCE_TYPES='LoadBalancerVmPort,KubernetesCluster,KubernetesNode'
KUBERNETES_SERVICE_PROJECT_ID='$UUID'
KUBERNETES_BYOH_ONLY='true'" ]] || fail "write enable: $out"
[[ -f $TMP/work/env.before && $(cat "$TMP/work/env.before") == "${BASE%$'\n'}" ]] || fail "write enable kept no copy of the old file"
[[ $(stat -c %a "$TMP/env") == 600 ]] || fail "write enable: the env file is not 0600"
done_env=${out#changed$'\n'}
out=$(write "$done_env"$'\n' "$ENABLE_OUT")
[[ $out == "same
$done_env" ]] || fail "write enable again: $out"
out=$(write "$done_env"$'\n' "unset KUBERNETES_SERVICE_PROJECT_ID
unset KUBERNETES_BYOH_ONLY
unset MONITOR_RESOURCE_TYPES")
[[ $out == "changed
# Written by scripts/byoh/install.sh
RACK_ENV='production'" ]] || fail "write disable: $out"
out=$(write "RACK_ENV='production'"$'\n' "unset KUBERNETES_BYOH_ONLY")
[[ $out == "same
RACK_ENV='production'" ]] || fail "write unset of a missing key: $out"

# take_lock: an inherited, held lock is taken as is; with the flag but
# no lock of its own on fd 9, it waits for the holder and gives up.
LOCK_FILE=$TMP/lock
out=$(
  exec 2>&1
  stubs
  # shellcheck source=/dev/null
  . "$LIB"
  LOCK=$LOCK_FILE
  exec 9>>"$LOCK"
  flock -n 9
  # take_lock reopening the file would fail now, so "taken" proves it
  # kept the inherited descriptor.
  chmod 400 "$LOCK"
  UBICLOUD_ADMIN_LOCK_INHERITED=1 take_lock 1 && echo taken
) || true
[[ $out == taken ]] || fail "take_lock under an inherited lock: $out"
chmod 600 "$LOCK_FILE"
out=$(
  exec 2>&1
  exec 8>>"$LOCK_FILE"
  flock -n 8
  (
    stubs
    # shellcheck source=/dev/null
    . "$LIB"
    LOCK=$LOCK_FILE
    exec 8>&-
    UBICLOUD_ADMIN_LOCK_INHERITED=1 take_lock 1 && echo taken
  )
) || true
[[ $out == *"die: another install.sh or ubicloud-admin run still holds $LOCK_FILE after 1 s"* ]] ||
  fail "take_lock with the flag but another holder: $out"

# cmd_k8s: usage refusals exit 2 before any layout or root check.
adm_rc() {
  local rc=0
  env -u UBICLOUD_ADMIN_DEV "$@" >"$TMP/adm.out" 2>&1 || rc=$?
  echo "$rc"
}
[[ $(adm_rc bash "$ADMIN" k8s) == 2 ]] || fail "k8s with no verb"
[[ $(adm_rc bash "$ADMIN" k8s bogus) == 2 ]] || fail "k8s bogus"
grep -q 'k8s does not take bogus; it takes one of: enable status disable dns etcd-snapshot' "$TMP/adm.out" || fail "k8s bogus message: $(cat "$TMP/adm.out")"
[[ $(adm_rc bash "$ADMIN" k8s etcd-snapshot --no-restart) == 2 ]] || fail "k8s etcd-snapshot --no-restart"
[[ $(adm_rc bash "$ADMIN" k8s enable extra) == 2 ]] || fail "k8s enable extra"
[[ $(adm_rc bash "$ADMIN" k8s status --no-restart) == 2 ]] || fail "k8s status --no-restart"
[[ $(adm_rc env UBICLOUD_ADMIN_DRYRUN=1 bash "$ADMIN" k8s disable) == 2 ]] || fail "k8s disable under UBICLOUD_ADMIN_DRYRUN"
if [[ ! -e /etc/ubicloud && ! -e /opt/ubicloud ]]; then
  out=$(cd "$TMP" && UBICLOUD_ADMIN_DRYRUN=1 bash "$ADMIN" --dev k8s dns --cluster kc0123 2>&1) || fail "--dev k8s dns dry run: $out"
  [[ $out == *"  bundle exec bin/byoh-k8s dns --cluster kc0123" ]] || fail "--dev k8s dns dry run: $out"
  out=$(cd "$TMP" && UBICLOUD_ADMIN_DRYRUN=1 bash "$ADMIN" --dev k8s etcd-snapshot --cluster kc0123 --dir snaps 2>&1) || fail "--dev k8s etcd-snapshot dry run: $out"
  [[ $out == *"  bundle exec bin/byoh-k8s etcd-snapshot --cluster kc0123 --dir snaps" ]] || fail "--dev k8s etcd-snapshot dry run: $out"
  out=$(cd "$TMP" && UBICLOUD_ADMIN_DRYRUN=1 bash "$ADMIN" k8s status 2>&1) && fail "k8s status with no layout and no --dev ran"
  [[ $out == *"no control plane here"* ]] || fail "k8s status with no layout: $out"
else
  echo "skip the --dev cases: this machine has a packaged layout"
fi

# k8s_etcd_snapshot: the packaged layout always writes into
# $STATE/etcd-snapshots, which backup now archives.
LIB_SNAP=$TMP/lib_snap.sh
{
  cut_fn k8s_etcd_snapshot
  cut_fn backup_etcd_snapshots
} >"$LIB_SNAP"
snap() {
  (
    stubs
    STATE=$TMP/state
    mkdir -p "$STATE"
    # shellcheck disable=SC2329
    usage_die() {
      echo "usage_die: $1"
      exit 2
    }
    # shellcheck disable=SC2329
    tool_run() { echo "tool_run $*"; }
    # shellcheck disable=SC2329
    take_lock() { echo "take_lock $1"; }
    # shellcheck source=/dev/null
    . "$LIB_SNAP"
    k8s_etcd_snapshot "$@"
    stat -c '%a' "$STATE/etcd-snapshots"
  ) 2>&1 || true
}
out=$(snap --cluster kc0123 --keep 3)
[[ $out == "take_lock 7200
tool_run byoh-k8s etcd-snapshot --cluster kc0123 --keep 3 --dir $TMP/state/etcd-snapshots
700" ]] || fail "k8s_etcd_snapshot: $out"
out=$(snap --cluster kc0123 --dir /tmp/x)
[[ $out == "usage_die: k8s etcd-snapshot writes into $TMP/state/etcd-snapshots; it takes no --dir" ]] || fail "k8s_etcd_snapshot --dir: $out"
out=$(snap --dir=/tmp/x)
[[ $out == usage_die:* ]] || fail "k8s_etcd_snapshot --dir=: $out"
rm -rf "$TMP/state/etcd-snapshots"
ln -s /tmp "$TMP/state/etcd-snapshots"
out=$(snap --cluster kc0123)
[[ $out == "take_lock 7200
die: $TMP/state/etcd-snapshots is a symlink; it must be a directory" ]] || fail "k8s_etcd_snapshot symlink: $out"
rm -f "$TMP/state/etcd-snapshots"

# backup_etcd_snapshots PARTIAL: prints the manifest entry, or null.
archive() {
  (
    stubs
    STATE=$TMP/state
    # Read by the sourced backup_etcd_snapshots.
    # shellcheck disable=SC2034
    BACKUP_RECIPIENTS=$TMP/recipients
    # shellcheck disable=SC2329
    report() { printf '%-7s %s\n' "$1" "$2"; }
    # shellcheck disable=SC2329
    sha_of() { sha256sum "$1" | cut -d' ' -f1; }
    # shellcheck source=/dev/null
    . "$LIB_SNAP"
    rm -rf "$TMP/partial"
    mkdir -p "$TMP/partial"
    backup_etcd_snapshots "$TMP/partial"
  ) 2>&1 || true
}
: >"$TMP/recipients"
[[ $(archive) == null ]] || fail "backup_etcd_snapshots without a directory: $(archive)"
mkdir -p "$TMP/state/etcd-snapshots/kc0123"
echo note >"$TMP/state/etcd-snapshots/kc0123/README"
[[ $(archive) == null ]] || fail "backup_etcd_snapshots without a snapshot: $(archive)"
printf 'snap' >"$TMP/state/etcd-snapshots/kc0123/etcd-snapshot-20261022T130509Z-vm0123.db"
out=$(archive)
[[ $out == "warn    backup: no recipient in $TMP/recipients, so the etcd snapshots in $TMP/state/etcd-snapshots are NOT in this backup
null" ]] || fail "backup_etcd_snapshots without a recipient: $out"
if command -v age-keygen >/dev/null && command -v age >/dev/null; then
  age-keygen -o "$TMP/age-key" 2>/dev/null
  age-keygen -y "$TMP/age-key" >"$TMP/recipients"
  # A pull in progress: left out, so tar never reads a growing file.
  printf 'half' >"$TMP/state/etcd-snapshots/kc0123/etcd-snapshot-20261022T140000Z-vm0123.db.partial"
  printf 'x' >"$TMP/state/etcd-snapshots/kc0123/etcd-snapshot-20261022T140000Z-vm0123.db.partial.sha256"
  out=$(archive)
  want_sha=$(sha256sum "$TMP/partial/etcd-snapshots.tar.age" | cut -d' ' -f1)
  [[ $(jq -c . <<<"$out") == "{\"file\":\"etcd-snapshots.tar.age\",\"sha256\":\"$want_sha\"}" ]] || fail "backup_etcd_snapshots entry: $out"
  [[ $(stat -c '%a' "$TMP/partial/etcd-snapshots.tar.age") == 600 ]] || fail "backup_etcd_snapshots: the archive is not 0600"
  [[ $(age -d -i "$TMP/age-key" "$TMP/partial/etcd-snapshots.tar.age" | tar -xOf - etcd-snapshots/kc0123/etcd-snapshot-20261022T130509Z-vm0123.db) == snap ]] ||
    fail "backup_etcd_snapshots: the archive does not decrypt to the snapshot"
  listing=$(age -d -i "$TMP/age-key" "$TMP/partial/etcd-snapshots.tar.age" | tar -tf -)
  [[ $listing != *partial* ]] || fail "backup_etcd_snapshots: the archive holds a .partial file: $listing"
else
  echo "skip the age case of backup_etcd_snapshots: no age here"
fi

# install.sh: --kubernetes only with the default stage.
for stage in tools release; do
  rc=0
  bash "$INSTALL" --stage "$stage" --version v0.0.1 --source-git "$ROOT" --ref HEAD --kubernetes >"$TMP/install.out" 2>&1 || rc=$?
  if [[ $rc != 2 ]] || ! grep -q -- "--kubernetes changes settings, so it goes with the default stage (all), not --stage $stage" "$TMP/install.out"; then
    fail "install.sh --stage $stage --kubernetes: exit $rc, $(cat "$TMP/install.out")"
  fi
done
grep -q '^  step_kubernetes$' "$INSTALL" || fail "install.sh main does not run step_kubernetes"

if ((FAILS)); then
  echo "k8s-admin-stubs: $FAILS failures" >&2
  exit 1
fi
echo "k8s-admin-stubs: ok"
