#!/usr/bin/env bash
# The BYOH Kubernetes phase 1 end to end on a real site
# (docs/byoh/KUBERNETES.md, the Kubernetes plan's WP13): the service
# project, a location that offers Kubernetes, a cluster created through
# the API and the ubi CLI, its kubeconfig, a deployment, a Service
# through the services load balancer, a persistent volume, an upgrade,
# a node pool scale-up, an etcd snapshot, billing and deletion.
#
# Run it on the control plane, from the repository root, against a site
# that already has a KVM host at accepting with a pool of public or nat
# IPv4 addresses (at least 4 free: one control-plane node, two workers
# and the extra node an upgrade creates). scripts/byoh/test/aws-e2e
# launches such a host as role k8s (m8i.4xlarge, nested KVM, five
# secondary IPs with an EIP each) and writes its pools.yaml; host add it
# first (scripts/byoh/verify/m4-e2.sh or ubicloud-admin host add). The
# run creates and deletes one cluster. Teardown undoes only what the run
# turned on: the project's grant, the site's Kubernetes opt-in (or, when
# the site offered Kubernetes already, its endpoint mode) and the
# service project (k8s disable), each only when the run found it absent.
# The Kubernetes rates that `site rates --rates-from` copied into the
# site's rate file stay. It refuses to do anything unless
# BYOH_REAL_E2E=1, and while no Kubernetes version is pinned
# (lib/byoh_k8s_pins.rb).
#
#   BYOH_REAL_E2E=1 scripts/byoh/test/real/k8s-e2e.sh all
#   BYOH_REAL_E2E=1 scripts/byoh/test/real/k8s-e2e.sh pvc upgrade   # resume
#
# Phases, in this order (each needs the ones before it; `all` runs them
# all and stops at the first that fails; a phase can be rerun on its own):
#   preflight      the site, its host's room, kubectl, the API, the pins
#   k8s-enable     ubicloud-admin k8s enable: service project, monitor scope
#   location       rates, set --kubernetes --k8s-endpoint, grant
#   create         a cluster in eu-central-h1 (hetzner-fsn1) is refused and
#                  the API lists no upstream location (KUBERNETES_BYOH_ONLY);
#                  a 3-node control plane is refused on a single-host site;
#                  ubi kc create with 1 control-plane node and 1 worker
#   wait-running   the cluster reaches running with every node active
#   kubeconfig     ubi kc kubeconfig: server, tls-server-name, kubectl works
#   show           ubi kc show lists the BYOH endpoints
#   nodes-ready    every node is Ready on the pinned kubelet, booted
#                  ubuntu-noble (the first-boot install), runs the pinned
#                  kernel and containerd package and has the etcd snapshot
#                  timer enabled (read over SSH by m2-checks --probe)
#   deploy         an nginx deployment rolls out
#   service-lb     a LoadBalancer Service: its ingress addresses are the
#                  workers', and it answers on each (and on the EIPs with
#                  K8S_E2E_PUBLIC=1)
#   pvc            a ubicloud-standard volume keeps its data across a pod
#                  recreate
#   upgrade        the cluster and its node pool to the next pinned minor:
#                  the kubeconfig is re-synced, the volume's data survives
#   scale          the node pool from 1 to 2 workers: Ready, in the
#                  services load balancer, answering
#   etcd-snapshot  ubicloud-admin k8s etcd-snapshot copies a checked snapshot;
#                  on a packaged control plane ubicloud-admin backup now
#                  archives it as etcd-snapshots.tar.age
#   billing        the three Kubernetes resource types bill the customer,
#                  the node VMs bill nothing
#   destroy        nothing of the cluster is left; its records are closed
#   teardown       undo what location and k8s-enable turned on: set
#                  --no-kubernetes, revoke, k8s disable
#
# Steps the script cannot do itself (on a development control plane: the
# .env.rb lines and restarts after k8s enable and disable, a rates
# restart) print MANUAL: and wait for Enter (or, without a terminal, for
# the file $K8S_E2E_WORK/manual-done).
#
# Settings (environment; defaults in brackets):
#   K8S_E2E_SITE         the BYOH location (site) with the host, required
#   K8S_E2E_PROJECT      ubid of the project of UBI_TOKEN, required; the
#                        site is granted to it
#   UBI_TOKEN, UBI_URL   personal access token of K8S_E2E_PROJECT and the
#                        control plane's CLI endpoint (https://api.<host>/cli;
#                        the web host https://<host>/cli answers HTML)
#   K8S_E2E_UBI          the ubi command, split on spaces [bin/ubi]
#   K8S_E2E_UBI_LOCATION the site's name in the API [$K8S_E2E_SITE]
#   K8S_E2E_CLUSTER      the cluster's name [k8s-e2e]
#   K8S_E2E_VERSION      the minor to create [the oldest pinned minor whose
#                        next minor is pinned too, so that upgrade runs;
#                        else the newest pinned]
#   K8S_E2E_WORKER_SIZE  node size of the workers [standard-2]
#   K8S_E2E_RATES_FROM   location whose rates the site copies [hetzner-fsn1]
#   K8S_E2E_PUBLIC=1     endpoint public: kubeconfigs and Service ingress
#                        name the nodes' public (EIP) addresses, and the
#                        Service is also checked through them. Needs the
#                        data plane to take that traffic: up.sh's
#                        K8S_E2E_PUBLIC=1 adds a /32 rule for 443 and the
#                        Service port. Without it the endpoint is pool and
#                        the public checks are NOT RUN.
#   K8S_E2E_SERVICE_PORT the test Service's port [8080; up.sh opens the same]
#   K8S_E2E_IMAGE        the test workload's image, by tag
#                        [docker.io/library/nginx:1.27-alpine]
#   K8S_E2E_KUBECTL      the kubectl command, split on spaces [kubectl]; a
#                        client within one minor of the cluster's, e.g.
#                        sudo snap install kubectl --classic --channel=1.36/stable
#   K8S_E2E_WORK         state, the kubeconfig, logs and the report [var/k8s-e2e]
#   K8S_E2E_KEEP_ENABLED=1  teardown leaves k8s enabled even when this run
#                        enabled it (for a control plane where other
#                        locations offer Kubernetes, which k8s disable
#                        refuses)
#   K8S_E2E_LAYOUT       packaged or dev [packaged when /etc/ubicloud or
#                        /opt/ubicloud exists]
#   K8S_E2E_CREATE_WAIT  seconds a cluster may take to reach running
#                        [3600: a first-boot node install has 45 minutes]
#   K8S_E2E_UPGRADE_WAIT seconds each upgrade and the scale-up may take [3600]
#   K8S_E2E_WAIT         seconds for nodes, rollouts, the load balancer
#                        and volumes [900]
#   K8S_E2E_DESTROY_WAIT seconds the deletion may take [1800]
#   ADMIN                the ubicloud-admin command [sudo ubicloud-admin on a
#                        packaged control plane, else packaging/bin/ubicloud-admin --dev]
#
# Report: $K8S_E2E_WORK/k8s-e2e-report.txt, one block per phase run;
# every phase ends with a verdict line, also when a command fails that
# the phase did not expect to fail (an ERR trap logs it as a FAIL).
# Exit codes: 0 every phase given passed, 1 a phase failed, 2 refused or a
# usage error.
#
# The report ends with a summary of every check a phase skipped (NOT
# RUN), and always with what this run never covers (UNVERIFIED on a
# real site): clusters spread over several hosts (ROADMAP M10), a 3-node
# control plane, a node failure and its recovery, an etcd restore, the
# hourly etcd snapshot timer firing, the web UI, the hostname-suffix
# endpoint mode and ubicloud-admin k8s dns, the site-wide ULA return
# route, metrics-server (kubectl top) and the UI's metrics notice, the
# public endpoint without K8S_E2E_PUBLIC=1, and the upgrade while only
# one minor is pinned.
#
# UNVERIFIED: this script has never run against a real site. Only its
# refusals, its usage errors, its static checks
# (spec/lib/byoh_k8s_e2e_script_spec.rb, bash -n, shellcheck) and its
# flow against a fake world (scripts/byoh/test/k8s-e2e-stubs.sh) were run.

set -Eeuo pipefail

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  sed -n '2,/^# (spec/p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

if [[ ${BYOH_REAL_E2E:-0} != 1 ]]; then
  echo "k8s-e2e: refusing: this creates and deletes Kubernetes clusters, node VMs and load balancers on a real site." >&2
  echo "Run it only against a test site, with BYOH_REAL_E2E=1 (see the header of $0)." >&2
  exit 2
fi

PHASES=(preflight k8s-enable location create wait-running kubeconfig show nodes-ready deploy service-lb pvc upgrade scale
  etcd-snapshot billing destroy teardown)

usage_die() {
  echo "k8s-e2e: $*" >&2
  echo "usage: BYOH_REAL_E2E=1 $0 all | PHASE... (phases: ${PHASES[*]})" >&2
  exit 2
}

(($#)) || usage_die "name the phases to run, or all"
RUN=()
for arg in "$@"; do
  if [[ $arg == all ]]; then
    RUN+=("${PHASES[@]}")
  elif [[ " ${PHASES[*]} " == *" $arg "* ]]; then
    RUN+=("$arg")
  else
    usage_die "unknown phase $arg"
  fi
done

[[ -f loader.rb && -d scripts/byoh ]] || usage_die "run it from the repository root on the control plane"

need() {
  local v
  for v in "$@"; do
    [[ -n ${!v:-} ]] || usage_die "$v is not set; see the header of $0"
  done
}

need K8S_E2E_SITE K8S_E2E_PROJECT UBI_TOKEN UBI_URL
[[ $K8S_E2E_PROJECT =~ ^pj[0-9a-z]{24}$ ]] || usage_die "K8S_E2E_PROJECT must be a project ubid (pj...)"
[[ $UBI_URL == */cli ]] || usage_die "UBI_URL must end in /cli (https://api.<host>/cli)"

SITE=$K8S_E2E_SITE
PROJECT=$K8S_E2E_PROJECT
UBI_LOCATION=${K8S_E2E_UBI_LOCATION:-$SITE}
CLUSTER=${K8S_E2E_CLUSTER:-k8s-e2e}
NP_NAME=$CLUSTER-np
WORKER_SIZE=${K8S_E2E_WORKER_SIZE:-standard-2}
RATES_FROM=${K8S_E2E_RATES_FROM:-hetzner-fsn1}
PUBLIC=0
[[ ${K8S_E2E_PUBLIC:-0} != 1 ]] || PUBLIC=1
SERVICE_PORT=${K8S_E2E_SERVICE_PORT:-8080}
[[ $SERVICE_PORT =~ ^[0-9]+$ ]] || usage_die "K8S_E2E_SERVICE_PORT must be a port number"
IMAGE=${K8S_E2E_IMAGE:-docker.io/library/nginx:1.27-alpine}
WORK=${K8S_E2E_WORK:-var/k8s-e2e}
read -ra UBI_CMD <<<"${K8S_E2E_UBI:-bin/ubi}"
read -ra KUBECTL <<<"${K8S_E2E_KUBECTL:-kubectl}"
CREATE_WAIT=${K8S_E2E_CREATE_WAIT:-3600}
UPGRADE_WAIT=${K8S_E2E_UPGRADE_WAIT:-3600}
WAIT=${K8S_E2E_WAIT:-900}
DESTROY_WAIT=${K8S_E2E_DESTROY_WAIT:-1800}
# One control-plane node, two workers after the scale-up, and the node
# an upgrade creates before it retires an old one.
NEED_IP4=4

case ${K8S_E2E_LAYOUT:-} in
  packaged) PACKAGED=1 ;;
  dev) PACKAGED=0 ;;
  "")
    PACKAGED=0
    [[ ! -e /etc/ubicloud && ! -e /opt/ubicloud ]] || PACKAGED=1
    ;;
  *) usage_die "K8S_E2E_LAYOUT must be packaged or dev" ;;
esac
if [[ -z ${ADMIN:-} ]]; then
  if ((PACKAGED)); then ADMIN="sudo ubicloud-admin"; else ADMIN="packaging/bin/ubicloud-admin --dev"; fi
fi
read -ra ADMIN_CMD <<<"$ADMIN"

mkdir -p "$WORK"
chmod 0700 "$WORK"
REPORT=$WORK/k8s-e2e-report.txt
STATE=$WORK/state
KCFG=$WORK/kubeconfig
SITE_KV=$WORK/site.kv
CLUSTER_KV=$WORK/cluster.kv

# --- output -------------------------------------------------------------

FAILS=0
PASSES=0
NOTES=()
log() { printf '%s\n' "$*" | tee -a "$REPORT"; }
pass() {
  log "  PASS  $*"
  PASSES=$((PASSES + 1))
}
fail() {
  log "  FAIL  $*"
  FAILS=$((FAILS + 1))
}
info() { log "  info  $*"; }
# A check the phase could not run here: it never counts as a PASS. A
# phase whose checks were all skipped is NOT RUN, and the run's summary
# lists every skip.
skip() {
  log "  SKIP  $* (NOT RUN, UNVERIFIED)"
  NOTES+=("NOT RUN: $*")
}
check() { # what command...: PASS when the command succeeds, else FAIL
  local what=$1
  shift
  if "$@"; then pass "$what"; else fail "$what"; fi
}

# What this script never covers, at the end of every report.
never_run() {
  log "== never run by this script (NOT RUN, UNVERIFIED):"
  log "  multi-host: a cluster spread over several hosts (ROADMAP M10)"
  log "  3-node control plane: high availability, refused on single-host sites"
  log "  node failure: a node VM or host lost and replaced"
  log "  etcd restore: from a k8s etcd-snapshot file"
  log "  etcd snapshot timer firing: only that it is enabled, not its hourly runs"
  log "  web UI: the create form, the overview's endpoints, the nodes and charts tabs"
  log "  hostname suffix: the k8s-hostname-suffix endpoint mode and ubicloud-admin k8s dns"
  log "  ULA return route: the host and same-site VMs reaching a VM's ULA address"
  log "  metrics: metrics-server (kubectl top) and the metrics-unavailable notice"
  ((PUBLIC)) || log "  public endpoint: kubeconfig and Services through the EIPs (K8S_E2E_PUBLIC is unset)"
  if [[ -n ${VERSION:-} && -z ${UPGRADE_TO:-} ]]; then log "  upgrade: only one Kubernetes minor is pinned after $VERSION"; fi
  log "report: $REPORT"
}

# A command that failed where no phase checks it (errexit would stop the
# run silently): log it as a FAIL, end the phase with its verdict and the
# report with the never-run list. Subshells leave it to their parent.
on_err() { # status line command
  ((BASH_SUBSHELL == 0)) || return 0
  trap - ERR
  log "  FAIL  unexpected: line $2: '$3' exited $1"
  [[ -z ${phase:-} ]] || log "== $phase: FAIL (an unexpected error) after $((SECONDS - ${t0:-0}))s"
  never_run
  exit 1
}
trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR

state_get() {
  if [[ -f $STATE ]]; then sed -n "s/^$1=//p" "$STATE" | tail -1; fi
}
state_set() {
  touch "$STATE"
  sed -i "/^$1=/d" "$STATE"
  printf '%s=%s\n' "$1" "$2" >>"$STATE"
}
state_del() {
  local k
  [[ ! -f $STATE ]] || for k in "$@"; do sed -i "/^$k=/d" "$STATE"; done
}
# state_once KEY VALUE: records what the site was like before the run
# first changed it; a rerun of the phase keeps the first record.
state_once() { [[ -n $(state_get "$1") ]] || state_set "$1" "$2"; }

# MANUAL steps: the lead does them on the control plane.
manual() {
  log "  MANUAL $*"
  if [[ -t 0 ]]; then
    read -r -p "  press Enter once done " _
  else
    echo "  touch $WORK/manual-done once done" >&2
    until [[ -e $WORK/manual-done ]]; do sleep 10; done
    rm -f "$WORK/manual-done"
  fi
}

# wait_until SECONDS WHAT COMMAND...: retries the command every 10 s.
wait_until() {
  local limit=$1 what=$2 t0=$SECONDS
  shift 2
  until "$@"; do
    if ((SECONDS - t0 >= limit)); then
      fail "$what (not within ${limit}s)"
      return 1
    fi
    sleep 10
  done
  pass "$what (after $((SECONDS - t0))s)"
}

quiet() { "$@" >/dev/null 2>&1; }

# Both are set and equal.
same() { [[ -n $1 && $1 == "$2" ]]; }
lacks() { ! grep -Eq -- "$1" <<<"$2"; } # regex text

# ISO 8601 UTC times compare as strings.
not_before() { [[ -n $1 && -n $2 && ! $1 < $2 ]]; }
now() { date -u +%FT%TZ; }

# --- the control plane ----------------------------------------------------

cpadmin() { "${ADMIN_CMD[@]}" "$@"; }

checks() {
  if ((PACKAGED)); then
    cpadmin run m2-checks "$@"
  else
    bundle exec scripts/byoh/verify/m2-checks "$@"
  fi
}

# Root for the files ubicloud-admin k8s etcd-snapshot writes as user
# ubicloud on a packaged control plane.
as_root() {
  if ((PACKAGED)); then sudo -n "$@"; else "$@"; fi
}

ubicli() { "${UBI_CMD[@]}" "$@"; }
kc_ref() { echo "$UBI_LOCATION/$CLUSTER"; }
kc() { "${KUBECTL[@]}" --kubeconfig "$KCFG" --request-timeout=30s "$@"; }

kv() { sed -n "s/^$1=//p" "${2:-$CLUSTER_KV}" | sed -n 1p; }

site_kv() { checks k8s-site --location "$SITE" >"$SITE_KV" 2>"$WORK/checks.err" </dev/null; }
# The cluster with each node's facts read over SSH (node_facts= lines).
probe_kv() { checks k8s-cluster --cluster "$(cluster_ubid)" --probe >"$CLUSTER_KV" 2>"$WORK/checks.err" </dev/null; }

# kv_or_fail site_kv|cluster_kv: inside a phase, m2-checks failing (the
# database, sudo, an exception) is a FAIL of the phase with its stderr in
# the report; the caller returns.
kv_or_fail() {
  local rc=0
  "$1" || rc=$?
  ((rc)) || return 0
  sed 's/^/  | /' "$WORK/checks.err" >>"$REPORT"
  fail "m2-checks k8s-${1%_kv} exited $rc: $(tail -1 "$WORK/checks.err")"
  return 1
}

# The full version a pinned minor installs, from k8s-site's version= lines.
full_version() { sed -n "s/^version=$1 \([^ ]*\) .*/\1/p" "$SITE_KV" | sed -n 1p; }
upgrade_of() { sed -n "s/^version=$1 [^ ]* \([^ ]*\)$/\1/p" "$SITE_KV" | sed -n 1p | sed 's/^-$//'; }

# The rates of a location changed: a packaged control plane restarted its
# services already; a development one is restarted by hand.
rates_note() {
  if ((PACKAGED == 0)) && grep -q '^Wrote [1-9]' <<<"$1"; then
    manual "restart puma, respirate and bin/monitor (tmux) so that they load the new rates"
  fi
}

monitor_running() {
  if ((PACKAGED)); then
    systemctl is-active --quiet ubicloud-monitor
  else
    pgrep -f 'bin/monitor' >/dev/null
  fi
}

# --- the cluster --------------------------------------------------------------

cluster_ubid() {
  local c
  c=$(state_get cluster)
  [[ -n $c ]] || usage_die "no cluster recorded in $STATE; run create first"
  echo "$c"
}

# Every read of a live cluster records its node pools, so that destroy
# counts their worker VMs (named after the node pool) as left over even
# when no phase after create passed.
cluster_kv() {
  local args=(--cluster "$(cluster_ubid)") np
  for np in $(state_get nodepools | tr , ' '); do args+=(--nodepool "$np"); done
  checks k8s-cluster "${args[@]}" >"$CLUSTER_KV" 2>"$WORK/checks.err" </dev/null || return
  if [[ $(kv exists) == 1 ]]; then remember_nodepools; fi
}

# node= lines: UBID ROLE STATE VM VM_STATE HOST IP4 PUBLIC_IP4.
nodes() { sed -n 's/^node=//p' "$CLUSTER_KV"; }
workers() { nodes | awk '$2 != "cp"'; }
cp_nodes() { nodes | awk '$2 == "cp"'; }
# The address customers use for a node: its pool address, or with
# K8S_E2E_PUBLIC=1 (endpoint public) its public one.
client_field() { if ((PUBLIC)); then echo 8; else echo 7; fi; }
nodepool_field() { sed -n "s/^nodepool=[^ ]* $NP_NAME //p" "$CLUSTER_KV" | sed -n 1p | cut -d' ' -f"$1"; }

remember_nodepools() { # adds the node pools in $CLUSTER_KV to those recorded
  local nps
  nps=$({
    state_get nodepools | tr , '\n'
    sed -n 's/^nodepool=\([^ ]*\) .*/\1/p' "$CLUSTER_KV"
  } | sed '/^$/d' | sort -u | paste -sd, -)
  [[ -z $nps ]] || state_set nodepools "$nps"
}

show_cluster_state() {
  {
    grep -E '^(label|display_state|version)=' "$CLUSTER_KV"
    grep -E '^(nodepool|node|page)=' "$CLUSTER_KV"
  } | sed 's/^/  /' | tee -a "$REPORT" || true
}

cluster_running() { cluster_kv && [[ $(kv display_state) == running ]]; }

all_active() { # count of workers
  local n
  n=$(workers | awk '$3 == "active" && $5 == "running"' | wc -l)
  [[ $n -eq $1 && $(workers | wc -l) -eq $1 ]] &&
    [[ $(cp_nodes | awk '$3 == "active" && $5 == "running"' | wc -l) -eq 1 && $(cp_nodes | wc -l) -eq 1 ]]
}

# --- kubectl ------------------------------------------------------------------

fetch_kubeconfig() {
  local out
  if out=$(ubicli kc "$(kc_ref)" kubeconfig 2>&1) && grep -q '^apiVersion:' <<<"$out"; then
    (
      umask 077
      printf '%s\n' "$out" >"$KCFG"
    )
    pass "ubi kc kubeconfig wrote $KCFG"
  else
    fail "ubi kc kubeconfig: $(tail -1 <<<"$out")"
    return 1
  fi
}
kubeconfig_field() { sed -n "s/^ *$1: //p" "$KCFG" | sed -n 1p; }

server_version() {
  kc version -o json 2>/dev/null | awk '/"serverVersion"/ {f = 1} f && /"gitVersion"/ {sub(/.*"gitVersion": *"/, ""); sub(/".*/, ""); print; exit}'
}
server_version_is() { [[ $(server_version) == "$1" ]]; }

nodes_ready() { # count
  local out
  out=$(kc get nodes --no-headers 2>/dev/null) || return 1
  awk -v n="$1" '{c++; if ($2 != "Ready") bad = 1} END {exit !(c == n && !bad)}' <<<"$out"
}
kubelets_are() {
  [[ $(kc get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort -u | paste -sd, -) == "$1" ]]
}
expect_nodes() { # count full-version
  wait_until "$WAIT" "kubectl lists $1 nodes, all Ready" nodes_ready "$1" || return 1
  check "every kubelet runs $2" kubelets_are "$2"
}

svc_ingress() {
  kc get svc e2e-web -o jsonpath='{range .status.loadBalancer.ingress[*]}{.ip}{.hostname}{"\n"}{end}' 2>/dev/null | sed '/^$/d' | sort | paste -sd, -
}
svc_ingress_is() { [[ -n $1 && $(svc_ingress) == "$1" ]]; }
services_endpoints() { kv services_endpoints | tr , '\n' | sort | paste -sd, -; }
worker_client_ips() { workers | awk -v f="$(client_field)" '$f != "-" {print $f}' | sort -u | paste -sd, -; }

http_ok() { grep -q 'Welcome to nginx' <<<"$(curl -fsS -m 10 "http://$1:$2/" 2>/dev/null || true)"; }

pvc_pod() { # the name of the Ready e2e-pvc pod other than $1, if any
  kc get pods -l app=e2e-pvc -o jsonpath='{range .items[*]}{.metadata.name} {.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
    awk -v old="$1" '$1 != old && $2 == "True" {print $1; exit}'
}
pvc_pod_ready() { [[ -n $(pvc_pod "$1") ]]; }
pvc_bound() { [[ $(kc get pvc e2e-data -o jsonpath='{.status.phase}' 2>/dev/null) == Bound ]]; }
pvc_read() { kc exec deploy/e2e-pvc -- cat /data/probe 2>/dev/null; }
pvc_has() { [[ -n $1 && $(pvc_read) == "$1" ]]; }

# --- phases -----------------------------------------------------------------

host_room() { # a kvm host at accepting with NEED_IP4 free public or nat addresses
  awk -v need="$NEED_IP4" '/^host=/ {split($0, f, " "); if (f[2] == "accepting" && f[3] == "kvm" && f[6] >= need) ok = 1} END {exit !ok}' "$SITE_KV"
}

phase_preflight() {
  kv_or_fail site_kv || return 0
  check "site $SITE is a BYOH location" [ "$(kv byoh "$SITE_KV")" = 1 ]
  grep '^host=' "$SITE_KV" | sed 's/^/  /' | tee -a "$REPORT" || true
  check "a kvm host of $SITE accepts VMs and has $NEED_IP4 free public or nat IPv4 addresses" host_room
  if [[ $(kv single_host "$SITE_KV") == 1 ]]; then
    info "the site keeps every node of a cluster on one host (ULA IPv6, no operator underlay): multi-host clusters are not tested"
  else
    info "the site may spread a cluster over several hosts; this run does not check that it works (ROADMAP M10)"
  fi
  info "pinned minors: $(kv pinned "$SITE_KV"); creating $VERSION (${FULL_VERSION})${UPGRADE_TO:+, upgrading to $UPGRADE_TO ($UPGRADE_FULL)}"
  sed -n 's/^pin_warning=/  warn  /p' "$SITE_KV" | tee -a "$REPORT" || true
  check "kubectl runs (${KUBECTL[*]})" quiet "${KUBECTL[@]}" version --client
  check "curl runs" quiet curl --version
  local out
  if out=$(ubicli kc list 2>&1); then pass "the API answers ubi kc list at $UBI_URL"; else fail "ubi kc list: $(tail -1 <<<"$out")"; fi
  if ((PUBLIC)); then
    info "K8S_E2E_PUBLIC=1: endpoint public; the data plane must take 443 and $SERVICE_PORT from this control plane's public address (up.sh K8S_E2E_PUBLIC=1)"
  fi
}

phase_k8s_enable() {
  local out
  kv_or_fail site_kv || return 0
  # Whether the service project was set before the run first enabled k8s:
  # teardown runs k8s disable only when it was not.
  if [[ -n $(kv service_project "$SITE_KV") ]]; then state_once k8s_was_enabled 1; else state_once k8s_was_enabled 0; fi
  if out=$(cpadmin k8s enable 2>&1); then pass "k8s enable"; else
    printf '%s\n' "$out" >>"$REPORT"
    fail "k8s enable: $(tail -1 <<<"$out")"
    return 0
  fi
  printf '%s\n' "$out" >>"$REPORT"
  if ((PACKAGED == 0)); then
    manual "add the lines k8s enable printed (in $REPORT) to .env.rb, then restart puma, respirate and bin/monitor"
  fi
  cpadmin k8s status >"$WORK/k8s-status.txt" 2>&1 || true
  tee -a "$REPORT" <"$WORK/k8s-status.txt" >/dev/null
  check "k8s status: the service project is set" grep -Eq '^ok +service project:' "$WORK/k8s-status.txt"
  check "k8s status: KUBERNETES_BYOH_ONLY lists only BYOH locations" grep -Eq '^ok +KUBERNETES_BYOH_ONLY' "$WORK/k8s-status.txt"
  check "k8s status: MONITOR_RESOURCE_TYPES covers the Kubernetes checks" grep -Eq '^ok +MONITOR_RESOURCE_TYPES covers' "$WORK/k8s-status.txt"
  kv_or_fail site_kv || return 0
  check "the service project $(kv service_project "$SITE_KV") is not billable" [ "$(kv service_project_billable "$SITE_KV")" = false ]
  check "the scoped bin/monitor runs (load balancer health, Service and kubeconfig syncs)" monitor_running
}

phase_location() {
  local out endpoint=pool
  ((PUBLIC == 0)) || endpoint=public
  kv_or_fail site_kv || return 0
  # The site before the run first changed it, for teardown.
  state_once k8s_was_on "$([[ $(kv kubernetes "$SITE_KV") == on ]] && echo 1 || echo 0)"
  state_once k8s_old_endpoint "$(kv endpoint "$SITE_KV")"
  if grep -qw "$PROJECT" <<<"$(kv granted "$SITE_KV" | tr , ' ')"; then state_once grant_existed 1; else state_once grant_existed 0; fi
  if out=$(cpadmin site rates "$SITE" --rates-from "$RATES_FROM" 2>&1); then pass "rates from $RATES_FROM"; else fail "rates: $(tail -1 <<<"$out")"; fi
  printf '%s\n' "$out" >>"$REPORT"
  rates_note "$out"
  if out=$(cpadmin site set "$SITE" --kubernetes --k8s-endpoint "$endpoint" 2>&1); then
    pass "set --kubernetes --k8s-endpoint $endpoint"
  else
    fail "set --kubernetes: $(tail -1 <<<"$out")"
  fi
  printf '%s\n' "$out" >>"$REPORT"
  if [[ $(state_get grant_existed) == 1 ]]; then
    info "$PROJECT was granted $SITE before this run; teardown keeps the grant"
  elif out=$(cpadmin site grant "$SITE" --project "$PROJECT" 2>&1); then
    pass "granted to $PROJECT"
    state_set granted 1
  else
    fail "grant: $(tail -1 <<<"$out")"
  fi
  cpadmin site show "$SITE" 2>&1 | tee -a "$REPORT" >"$WORK/site-show.txt" || true
  check "show says Kubernetes is on with endpoint $endpoint" grep -q "^Kubernetes  *on (endpoint $endpoint" "$WORK/site-show.txt"
  kv_or_fail site_kv || return 0
  check "the site is granted to $PROJECT" grep -qw "$PROJECT" <<<"$(kv granted "$SITE_KV" | tr , ' ')"
  check "the site offers Kubernetes" [ "$(kv kubernetes "$SITE_KV")" = on ]
  check "the rate files have every Kubernetes rate of the site ($(kv k8s_rates_missing "$SITE_KV"))" [ -z "$(kv k8s_rates_missing "$SITE_KV")" ]
  check "the API offers $VERSION in the site" grep -qw "$VERSION" <<<"$(kv selectable "$SITE_KV" | tr , ' ')"
}

phase_create() {
  local out id
  kv_or_fail site_kv || return 0
  # KUBERNETES_BYOH_ONLY, as the API applies it: upstream's locations are
  # refused and not offered.
  if out=$(ubicli kc "eu-central-h1/$CLUSTER-upstream" create -v "$VERSION" -c 1 -w 1 -z "$WORKER_SIZE" 2>&1); then
    fail "a cluster in eu-central-h1 (hetzner-fsn1) was accepted (KUBERNETES_BYOH_ONLY)"
    ubicli kc "eu-central-h1/$CLUSTER-upstream" destroy -f >/dev/null 2>&1 || true
  else
    printf '%s\n' "$out" >>"$REPORT"
    check "a cluster in eu-central-h1 (hetzner-fsn1) is refused" grep -q 'not supported in this location' <<<"$out"
    check "the API's Kubernetes locations name neither eu-central-h1 nor us-east-a2" lacks 'Available locations:.*(eu-central-h1|us-east-a2)' "$out"
  fi
  if [[ $(kv single_host "$SITE_KV") == 1 ]]; then
    if out=$(ubicli kc "$UBI_LOCATION/$CLUSTER-ha" create -v "$VERSION" -c 3 -w 1 -z "$WORKER_SIZE" 2>&1); then
      fail "a cluster with 3 control-plane nodes was accepted on a single-host site"
      ubicli kc "$UBI_LOCATION/$CLUSTER-ha" destroy -f >/dev/null 2>&1 || true
    else
      printf '%s\n' "$out" >>"$REPORT"
      check "a cluster with 3 control-plane nodes is refused on a single-host site" grep -q 'give no high availability' <<<"$out"
    fi
  fi
  if ! out=$(ubicli kc "$(kc_ref)" create -v "$VERSION" -c 1 -w 1 -z "$WORKER_SIZE" 2>&1); then
    printf '%s\n' "$out" >>"$REPORT"
    fail "ubi kc create: $(tail -1 <<<"$out")"
    return 0
  fi
  id=$(grep -oE 'kc[0-9a-z]{24}' <<<"$out" | sed -n 1p || true)
  if [[ -z $id ]]; then
    fail "ubi kc create printed no cluster id: $out"
    return 0
  fi
  state_set cluster "$id"
  state_del nodepools
  state_set created "$(now)"
  pass "ubi kc create $(kc_ref): $id, $VERSION, 1 control-plane node, 1 $WORKER_SIZE worker"
  # Records the node pool now, for destroy's leftover check.
  cluster_kv || info "m2-checks k8s-cluster failed right after create; the node pool is recorded at the next read"
}

phase_wait_running() {
  local c
  c=$(cluster_ubid)
  if ! wait_until "$CREATE_WAIT" "cluster $c is running" cluster_running; then
    show_cluster_state
    return 0
  fi
  show_cluster_state
  check "the cluster runs $VERSION" [ "$(kv version)" = "$VERSION" ]
  check "1 control-plane node and 1 worker, active and running" all_active 1
  check "no page is open for the cluster or its nodes" sh -c "! grep -q '^page=' '$CLUSTER_KV'"
  if [[ $(kv single_host) == 1 ]]; then
    check "every node VM is on one host" [ "$(nodes | awk '{print $6}' | sort -u | wc -l)" -eq 1 ]
  fi
}

phase_kubeconfig() {
  local server want
  cluster_ubid >/dev/null
  fetch_kubeconfig || return 0
  kv_or_fail cluster_kv || return 0
  server=$(kubeconfig_field server)
  want=$(kv api_server_url)
  check "the kubeconfig names the apiserver at $want" same "$server" "$want"
  check "its tls-server-name is the internal endpoint $(kv internal_endpoint)" [ "$(kubeconfig_field tls-server-name)" = "$(kv internal_endpoint)" ]
  check "kubectl reaches the apiserver, which runs $FULL_VERSION" server_version_is "$FULL_VERSION"
  state_set kubeconfig_server "$server"
}

phase_show() {
  cluster_ubid >/dev/null
  kv_or_fail cluster_kv || return 0
  if ! ubicli kc "$(kc_ref)" show >"$WORK/show.txt" 2>&1; then
    fail "ubi kc show: $(tail -1 "$WORK/show.txt")"
    return 0
  fi
  tee -a "$REPORT" <"$WORK/show.txt" >/dev/null
  check "show: display-state running" grep -qxF "display-state: running" "$WORK/show.txt"
  check "show: version $(kv version)" grep -qxF "version: $(kv version)" "$WORK/show.txt"
  check "show: api-server-endpoint $(kv api_server_url)" grep -qxF "api-server-endpoint: $(kv api_server_url)" "$WORK/show.txt"
  check "show: services-endpoints $(kv services_endpoints)" grep -qxF "services-endpoints: $(kv services_endpoints | sed 's/,/, /g')" "$WORK/show.txt"
}

phase_nodes_ready() {
  local node kernel containerd timer want_kernel want_containerd
  cluster_ubid >/dev/null
  expect_nodes 2 "$FULL_VERSION" || true
  kv_or_fail site_kv || return 0
  kv_or_fail probe_kv || return 0
  want_kernel=$(kv node_kernel "$SITE_KV")
  want_containerd=$(kv node_containerd "$SITE_KV")
  check "every node VM booted ubuntu-noble (the first-boot install)" [ "$(kv node_boot_images)" = ubuntu-noble ]
  check "every node was read over SSH" [ "$(grep -c '^node_facts=' "$CLUSTER_KV")" -eq "$(nodes | wc -l)" ]
  while read -r node kernel containerd timer; do
    if [[ $kernel == error ]]; then
      fail "node $node could not be read over SSH: $containerd"
      continue
    fi
    check "node $node runs the pinned kernel $want_kernel ($kernel)" same "$kernel" "$want_kernel"
    check "node $node runs the pinned containerd $want_containerd ($containerd)" same "$containerd" "$want_containerd"
    check "node $node has ubicloud-etcd-snapshot.timer enabled ($timer)" same "$timer" enabled
  done < <(sed -n 's/^node_facts=//p' "$CLUSTER_KV")
}

phase_deploy() {
  cluster_ubid >/dev/null
  if ! kc apply -f - >>"$REPORT" 2>&1 <<EOF; then
apiVersion: apps/v1
kind: Deployment
metadata:
  name: e2e-web
spec:
  replicas: 2
  selector:
    matchLabels:
      app: e2e-web
  template:
    metadata:
      labels:
        app: e2e-web
    spec:
      containers:
        - name: web
          image: $IMAGE
          ports:
            - containerPort: 80
EOF
    fail "kubectl apply of the e2e-web deployment"
    return 0
  fi
  check "the e2e-web deployment rolls out ($IMAGE)" kc rollout status deploy/e2e-web --timeout="${WAIT}s"
}

phase_service_lb() {
  local want ip f
  cluster_ubid >/dev/null
  if ! kc apply -f - >>"$REPORT" 2>&1 <<EOF; then
apiVersion: v1
kind: Service
metadata:
  name: e2e-web
spec:
  type: LoadBalancer
  selector:
    app: e2e-web
  ports:
    - port: $SERVICE_PORT
      targetPort: 80
EOF
    fail "kubectl apply of the e2e-web LoadBalancer Service"
    return 0
  fi
  kv_or_fail cluster_kv || return 0
  want=$(services_endpoints)
  check "the services endpoints are the workers' addresses ($want)" same "$want" "$(worker_client_ips)"
  wait_until "$WAIT" "the Service's ingress addresses are the services endpoints ($want)" svc_ingress_is "$want" || return 0
  kv_or_fail cluster_kv || return 0
  check "the services load balancer forwards port $SERVICE_PORT" grep -Eq "^services_lb_ports=(.*,)?$SERVICE_PORT:" "$CLUSTER_KV"
  for ip in $(workers | awk '$7 != "-" {print $7}'); do
    wait_until "$WAIT" "the Service answers at $ip:$SERVICE_PORT (pool address)" http_ok "$ip" "$SERVICE_PORT" || true
  done
  if ((PUBLIC)); then
    f=$(workers | awk '$8 != "-" && $8 != $7 {print $8}')
    [[ -n $f ]] || fail "no worker has a public address apart from its pool address"
    for ip in $f; do
      wait_until "$WAIT" "the Service answers at $ip:$SERVICE_PORT (public address)" http_ok "$ip" "$SERVICE_PORT" || true
    done
  else
    skip "the Service through the workers' public addresses (K8S_E2E_PUBLIC is unset)"
  fi
}

phase_pvc() {
  local token old
  cluster_ubid >/dev/null
  if ! kc apply -f - >>"$REPORT" 2>&1 <<EOF; then
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: e2e-data
spec:
  storageClassName: ubicloud-standard
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: e2e-pvc
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: e2e-pvc
  template:
    metadata:
      labels:
        app: e2e-pvc
    spec:
      containers:
        - name: data
          image: $IMAGE
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: e2e-data
EOF
    fail "kubectl apply of the e2e-data claim and the e2e-pvc deployment"
    return 0
  fi
  wait_until "$WAIT" "the e2e-pvc pod is Ready" pvc_pod_ready "" || return 0
  check "the claim is Bound" pvc_bound
  check "its volume is provisioned by csi.ubicloud.com" \
    [ "$(kc get pv "$(kc get pvc e2e-data -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.driver}')" = csi.ubicloud.com ]
  token="k8s-e2e-$(date +%s)-$RANDOM"
  check "a file is written to the volume" kc exec deploy/e2e-pvc -- sh -c "echo $token >/data/probe && sync"
  state_set pvc_token "$token"
  old=$(pvc_pod "" || true)
  check "the pod $old is deleted" kc delete pod "$old" --wait=true --timeout="${WAIT}s"
  wait_until "$WAIT" "a new e2e-pvc pod is Ready" pvc_pod_ready "$old" || return 0
  check "the new pod reads the file back" pvc_has "$token"
}

cluster_upgraded() { # minor old-cp-vm
  cluster_kv && [[ $(kv version) == "$1" && $(kv display_state) == running ]] &&
    [[ -n $(cp_nodes) ]] && ! cp_nodes | awk -v old="$2" '$4 == old {f = 1} END {exit !f}' && all_cp_active
}
all_cp_active() { [[ $(cp_nodes | awk '$3 != "active" || $5 != "running"' | wc -l) -eq 0 ]]; }
nodepool_upgraded() { # minor old-worker-vms (comma separated)
  cluster_kv && [[ $(nodepool_field 2) == "$1" && $(nodepool_field 3) == wait ]] || return 1
  local vm
  for vm in ${2//,/ }; do
    workers | awk -v old="$vm" '$4 == old {f = 1} END {exit !f}' && return 1
  done
  all_active "$(nodepool_field 1)"
}

phase_upgrade() {
  local old_cp old_workers old_server server token
  if [[ -z $UPGRADE_TO ]]; then
    skip "upgrade ($VERSION has no pinned next minor; pin two minors in lib/byoh_k8s_pins.rb)"
    return 0
  fi
  cluster_ubid >/dev/null
  kv_or_fail cluster_kv || return 0
  old_cp=$(cp_nodes | awk '{print $4}' | sed -n 1p)
  old_workers=$(workers | awk '{print $4}' | paste -sd, -)
  old_server=$(kubeconfig_field server)
  kc_request upgrade || return 0
  if ! wait_until "$UPGRADE_WAIT" "the control plane runs $UPGRADE_TO on a new node VM" cluster_upgraded "$UPGRADE_TO" "$old_cp"; then
    show_cluster_state
    return 0
  fi
  fetch_kubeconfig || return 0
  server=$(kubeconfig_field server)
  # Every later step talks to the cluster through this file.
  if same "$server" "$(kv api_server_url)"; then
    pass "the stored kubeconfig was re-synced to a current control-plane node ($server)"
  else
    fail "the stored kubeconfig was re-synced to a current control-plane node (it names $server, the cluster's is $(kv api_server_url))"
    return 0
  fi
  if [[ $server != "$old_server" ]]; then
    info "the apiserver address moved from $old_server to $server: a kubeconfig downloaded before the upgrade no longer reaches it (no stable VIP; docs/byoh/KUBERNETES.md)"
  fi
  check "kubectl reaches the upgraded apiserver ($UPGRADE_FULL)" server_version_is "$UPGRADE_FULL"
  kc_request upgrade-nodepool "$NP_NAME" || return 0
  if ! wait_until "$UPGRADE_WAIT" "the node pool runs $UPGRADE_TO on new worker VMs" nodepool_upgraded "$UPGRADE_TO" "$old_workers"; then
    show_cluster_state
    return 0
  fi
  expect_nodes 2 "$UPGRADE_FULL" || return 0
  wait_until "$WAIT" "the e2e-pvc pod is Ready on an upgraded worker" pvc_pod_ready "" || return 0
  token=$(state_get pvc_token)
  if [[ -n $token ]]; then
    check "the volume's data survived the worker replacement" pvc_has "$token"
  else
    skip "the volume across the upgrade (the pvc phase recorded no file)"
  fi
  check "no page is open for the cluster or its nodes" sh -c "! grep -q '^page=' '$CLUSTER_KV'"
}

# kc_request ARGS...: a ubi kc request on the cluster, retried while the
# API refuses it because the cluster or its node pool is busy (a sync
# still running): upgrade, upgrade-nodepool and resize-nodepool need both
# idle.
kc_request() {
  if wait_until "$WAIT" "ubi kc $* is accepted" ubi_kc_ok "$@"; then
    info "$(tail -1 "$WORK/ubi.out")"
  else
    sed 's/^/  /' "$WORK/ubi.out" | tee -a "$REPORT"
    return 1
  fi
}
ubi_kc_ok() { ubicli kc "$(kc_ref)" "$@" >"$WORK/ubi.out" 2>&1; }

workers_active() { cluster_kv && [[ $(nodepool_field 1) == "$1" ]] && all_active "$1"; }
lb_has_workers() {
  cluster_kv && [[ $(kv services_lb_vms) == "$(workers | awk '{print $4}' | sort | paste -sd, -)" ]]
}

phase_scale() {
  local full ip before
  cluster_ubid >/dev/null
  kv_or_fail cluster_kv || return 0
  before=$(workers | awk '{print $4}' | paste -sd, -)
  kc_request resize-nodepool "$NP_NAME" 2 || return 0
  if ! wait_until "$UPGRADE_WAIT" "the node pool has 2 active workers" workers_active 2; then
    show_cluster_state
    return 0
  fi
  full=$(full_version "$(kv version)")
  expect_nodes 3 "$full" || return 0
  wait_until "$WAIT" "every worker VM is in the services load balancer" lb_has_workers || return 0
  check "the services endpoints list both workers ($(kv services_endpoints))" same "$(services_endpoints)" "$(worker_client_ips)"
  check "the cluster has 2 workers" [ "$(workers | wc -l)" -eq 2 ]
  wait_until "$WAIT" "the Service's ingress addresses list both workers" svc_ingress_is "$(services_endpoints)" || return 0
  for ip in $(workers | awk -v before=",$before," 'index(before, "," $4 ",") == 0 && $7 != "-" {print $7}'); do
    wait_until "$WAIT" "the Service answers on the new worker at $ip:$SERVICE_PORT" http_ok "$ip" "$SERVICE_PORT" || true
  done
}

phase_etcd_snapshot() {
  local c out path args
  c=$(cluster_ubid)
  args=(--cluster "$c")
  ((PACKAGED)) || args+=(--dir "$WORK/etcd-snapshots")
  if ! out=$(cpadmin k8s etcd-snapshot "${args[@]}" 2>&1); then
    printf '%s\n' "$out" >>"$REPORT"
    fail "k8s etcd-snapshot: $(tail -1 <<<"$out")"
    return 0
  fi
  printf '%s\n' "$out" >>"$REPORT"
  path=$(tail -1 <<<"$out")
  check "k8s etcd-snapshot wrote $path" as_root test -s "$path"
  # shellcheck disable=SC2016 # expanded by the inner sh
  check "the snapshot matches its .sha256" as_root sh -c 'cd "$(dirname "$1")" && sha256sum -c --quiet "$(basename "$1").sha256"' _ "$path"
  info "the snapshot holds every Secret of the cluster; delete it once done (etcd restore is not tested)"
  if ((PACKAGED == 0)); then
    skip "ubicloud-admin backup now archiving the pulled snapshots (development layout)"
    return 0
  fi
  local dir
  if ! out=$(cpadmin backup now 2>&1); then
    printf '%s\n' "$out" >>"$REPORT"
    fail "ubicloud-admin backup now: $(tail -1 <<<"$out")"
    return 0
  fi
  printf '%s\n' "$out" >>"$REPORT"
  dir=$(sed -n 's|.*backup: \(/[^ ]*\) (.*|\1|p' <<<"$out" | sed -n 1p)
  check "backup now archived the snapshots ($dir/etcd-snapshots.tar.age)" as_root test -s "$dir/etcd-snapshots.tar.age"
  check "its manifest lists them" as_root grep -q '"etcd-snapshots.tar.age"' "$dir/manifest.json"
  info "backup now left $dir; ubicloud-admin backup prune removes old backups"
}

billing_lines() { grep -c "^billing=$1 standard $2 " "$CLUSTER_KV" || true; }

phase_billing() {
  local n first
  cluster_ubid >/dev/null
  kv_or_fail cluster_kv || return 0
  grep '^billing=' "$CLUSTER_KV" | sed 's/^/  /' | tee -a "$REPORT" || true
  n=$(workers | wc -l)
  check "an open KubernetesControlPlaneVCpu record" [ "$(billing_lines KubernetesControlPlaneVCpu open)" -eq 1 ]
  check "one open KubernetesWorkerVCpu record per worker ($n)" [ "$(billing_lines KubernetesWorkerVCpu open)" -eq "$n" ]
  check "one open KubernetesWorkerStorage record per worker ($n)" [ "$(billing_lines KubernetesWorkerStorage open)" -eq "$n" ]
  check "the node VMs bill nothing of their own (service project)" [ "$(kv node_vm_billing_open)" = 0 ]
  first=$(sed -n 's/^billing=[^ ]* [^ ]* [^ ]* \([^ ]*\) .*/\1/p' "$CLUSTER_KV" | sort | sed -n 1p)
  check "billing began after the create request ($first, created $(state_get created))" not_before "$first" "$(state_get created)"
}

cluster_gone() {
  cluster_kv && [[ $(kv exists) == 0 && $(kv leftover_vms) == 0 && $(kv leftover_lbs) == 0 ]] &&
    [[ $(kv leftover_subnets) == 0 && $(kv leftover_firewalls) == 0 ]]
}

phase_destroy() {
  local deleted last
  cluster_ubid >/dev/null
  deleted=$(now)
  state_set deleted "$deleted"
  check "ubi kc destroy" ubicli kc "$(kc_ref)" destroy -f
  if ! wait_until "$DESTROY_WAIT" "no node VM, load balancer, subnet or firewall of the cluster is left" cluster_gone; then
    grep -E '^(exists|leftover_[a-z]+)=' "$CLUSTER_KV" | sed 's/^/  /' | tee -a "$REPORT" || true
    return 0
  fi
  grep '^billing=' "$CLUSTER_KV" | sed 's/^/  /' | tee -a "$REPORT" || true
  check "every billing record is closed" sh -c "! grep -q '^billing=.* open ' '$CLUSTER_KV'"
  last=$(sed -n 's/^billing=[^ ]* [^ ]* closed [^ ]* \([^ ]*\) .*/\1/p' "$CLUSTER_KV" | sort | tail -1)
  check "billing ran until the delete request ($last, deleted $deleted)" not_before "$last" "$deleted"
}

phase_teardown() {
  local out old
  case $(state_get k8s_was_on) in
    0)
      if out=$(cpadmin site set "$SITE" --no-kubernetes 2>&1); then pass "set --no-kubernetes"; else fail "set --no-kubernetes: $(tail -1 <<<"$out")"; fi
      ;;
    1)
      old=$(state_get k8s_old_endpoint)
      if [[ -n $old ]] && kv_or_fail site_kv && [[ $(kv endpoint "$SITE_KV") != "$old" ]]; then
        if out=$(cpadmin site set "$SITE" --k8s-endpoint "$old" 2>&1); then pass "set --k8s-endpoint $old (as before the run)"; else fail "set --k8s-endpoint $old: $(tail -1 <<<"$out")"; fi
      fi
      info "$SITE offered Kubernetes before this run; it still does"
      ;;
    *) info "the location phase recorded nothing; the site's Kubernetes setting is left as it is" ;;
  esac
  if [[ $(state_get granted) == 1 ]]; then
    if out=$(cpadmin site revoke "$SITE" --project "$PROJECT" 2>&1); then
      pass "revoked the grant to $PROJECT"
      state_set granted 0
    else
      fail "revoke: $(tail -1 <<<"$out")"
    fi
  fi
  if [[ $(state_get k8s_was_enabled) != 0 ]]; then
    info "k8s was enabled before this run (or k8s-enable never ran): the service project and the monitor scope stay (k8s disable not run)"
  elif [[ ${K8S_E2E_KEEP_ENABLED:-0} == 1 ]]; then
    info "K8S_E2E_KEEP_ENABLED=1: the service project and the monitor scope stay (k8s disable not run)"
  else
    if out=$(cpadmin k8s disable 2>&1); then pass "k8s disable"; else fail "k8s disable: $(tail -1 <<<"$out")"; fi
    printf '%s\n' "$out" >>"$REPORT"
    if ((PACKAGED == 0)); then
      manual "remove the lines k8s disable printed (in $REPORT) from .env.rb, then restart puma, respirate and bin/monitor"
    fi
    cpadmin k8s status >"$WORK/k8s-status.txt" 2>&1 || true
    tee -a "$REPORT" <"$WORK/k8s-status.txt" >/dev/null
    check "k8s status: the service project setting is gone" grep -Eq '^off +service project:' "$WORK/k8s-status.txt"
  fi
  rm -f "$KCFG"
  info "removed $KCFG; the etcd snapshots stay where etcd-snapshot wrote them"
  info "the Kubernetes rates copied into $SITE's rate file stay"
  # Only after a clean teardown: a later run records the site afresh.
  ((FAILS)) || state_del k8s_was_on k8s_old_endpoint grant_existed k8s_was_enabled
}

# --- main -------------------------------------------------------------------

# The pins decide the versions; without one nothing can be created.
site_kv || usage_die "m2-checks k8s-site --location $SITE failed ($(tail -1 "$WORK/checks.err")); is $SITE a location and the database reachable?"
[[ -z $(kv held "$SITE_KV") ]] || {
  echo "k8s-e2e: refusing: the Kubernetes pins are held: $(kv held "$SITE_KV")" >&2
  exit 2
}
[[ -n $(kv pinned "$SITE_KV") ]] || {
  echo "k8s-e2e: refusing: no Kubernetes minor has a complete pin set (lib/byoh_k8s_pins.rb), so no cluster can be created" >&2
  exit 2
}
if [[ -n ${K8S_E2E_VERSION:-} ]]; then
  VERSION=$K8S_E2E_VERSION
  [[ -n $(full_version "$VERSION") ]] || usage_die "K8S_E2E_VERSION $VERSION is not pinned (pinned: $(kv pinned "$SITE_KV"))"
else
  VERSION=$(awk '/^version=/ && $3 != "-" {v = $1} END {sub(/^version=/, "", v); print v}' "$SITE_KV")
  [[ -n $VERSION ]] || VERSION=$(kv pinned "$SITE_KV" | cut -d, -f1)
fi
FULL_VERSION=$(full_version "$VERSION")
UPGRADE_TO=$(upgrade_of "$VERSION")
UPGRADE_FULL=""
[[ -z $UPGRADE_TO ]] || UPGRADE_FULL=$(full_version "$UPGRADE_TO")

log "== k8s-e2e $(now): site $SITE, cluster $CLUSTER ($VERSION), phases: ${RUN[*]}"
SUMMARY=()
for phase in "${RUN[@]}"; do
  FAILS=0
  PASSES=0
  NOTES=()
  log "== $phase $(now)"
  t0=$SECONDS
  "phase_${phase//-/_}"
  if ((FAILS)); then
    log "== $phase: FAIL ($FAILS failed) after $((SECONDS - t0))s"
    never_run
    exit 1
  fi
  if ((PASSES == 0 && ${#NOTES[@]})); then
    log "== $phase: NOT RUN (UNVERIFIED) after $((SECONDS - t0))s"
    SUMMARY+=("$phase: NOT RUN (UNVERIFIED)")
  elif ((${#NOTES[@]})); then
    log "== $phase: PASS with ${#NOTES[@]} note(s) after $((SECONDS - t0))s"
    for n in "${NOTES[@]}"; do SUMMARY+=("$phase: $n"); done
  else
    log "== $phase: PASS after $((SECONDS - t0))s"
  fi
done
if ((${#SUMMARY[@]})); then
  log "== summary: no phase failed, but not every check ran:"
  for n in "${SUMMARY[@]}"; do log "  $n"; done
else
  log "== summary: every phase given passed"
fi
never_run
