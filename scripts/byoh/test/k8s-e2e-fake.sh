#!/bin/bash
# A fake world for scripts/byoh/test/real/k8s-e2e.sh (run by
# k8s-e2e-stubs.sh): one script installed under the names admin, bundle,
# ubi, kubectl, curl, sudo, systemctl, pgrep and sleep. It keeps a fake
# control plane, site and cluster as files in $FAKE and answers the
# commands the e2e script sends the way the real ones answer on the happy
# path (or as the FAKE_* knobs below say). Nothing reaches a host, a
# cluster or the network.
#
# Knobs (environment): FAKE_NO_PIN=1 pins no minor; FAKE_ONE_PIN=1 pins
# only v1.37; FAKE_HA_ACCEPTED=1 accepts a 3-node control plane;
# FAKE_NO_INGRESS=1 never sets the Service's ingress; FAKE_PVC_LOSES_DATA=1
# loses the volume's file when its pod is recreated; FAKE_STALE_KUBECONFIG=1
# keeps the old apiserver address in the kubeconfig after an upgrade;
# FAKE_BILLING_VM=1 bills a node VM; FAKE_LEFTOVER_LB=1 leaves a load
# balancer behind a deleted cluster; FAKE_NO_MONITOR=1 runs no bin/monitor;
# FAKE_BUSY=N refuses the first N resize-nodepool requests as not ready;
# FAKE_CLUSTER_CHECKS_FAIL=1 makes every m2-checks k8s-cluster fail;
# FAKE_STOCK_KERNEL=1 has the nodes on the boot image's kernel;
# FAKE_UPSTREAM_ACCEPTED=1 accepts a cluster in eu-central-h1.
# The site before the run: FAKE_PRE_ENABLED=1 has the service project set,
# FAKE_PRE_ON=pool|public offers Kubernetes with that endpoint already,
# FAKE_PREGRANTED=1 has the project's grant.
set -uo pipefail

F=${FAKE:?}
SITE=byoh-k8s-e2e
HOST=vh0000000000000000000000ab
PROJECT_SVC=pj0000000000000000000000sv
CLUSTER_ID=kc0000000000000000000000c1
NP_ID=kn0000000000000000000000n1
NP_NAME=k8s-e2e-np

get() { cat "$F/$1" 2>/dev/null || true; }
put() { printf '%s' "$2" >"$F/$1"; }
has() { [[ -e $F/$1 ]]; }
log() { printf '%s\n' "$*" >>"$F/calls"; }
now() { date -u +%FT%TZ; }
mkdir -p "$F"
if [[ ! -e $F/init ]]; then
  touch "$F/init"
  [[ ${FAKE_PRE_ENABLED:-0} != 1 ]] || touch "$F/enabled"
  [[ ${FAKE_PREGRANTED:-0} != 1 ]] || touch "$F/granted"
  if [[ -n ${FAKE_PRE_ON:-} ]]; then
    printf on >"$F/site_k8s"
    printf '%s' "$FAKE_PRE_ON" >"$F/endpoint"
  fi
fi

full_of() { case $1 in v1.37) echo v1.37.1 ;; v1.36) echo v1.36.5 ;; esac; }

# A new node VM: "NODE VM IP PUBLIC_IP" with fresh ids and addresses.
new_node() {
  local n
  n=$(($(get seq) + 1))
  put seq "$n"
  printf 'kd%024d vm%024d 10.98.0.%d 3.6.0.%d\n' "$n" "$n" $((10 + n)) $((10 + n))
}
client_ip() { if [[ $(get endpoint) == public ]]; then cut -d' ' -f4 <<<"$1"; else cut -d' ' -f3 <<<"$1"; fi; }
cp_line() { get cp; }
worker_lines() { get workers | sed '/^$/d'; }
worker_ips() { # all addresses of the workers, pool and public
  worker_lines | awk '{print $3; print $4}'
}

# --- the cluster's life, one step per k8s-cluster poll -------------------

advance() {
  has cluster || return 0
  local p
  if has creating; then
    p=$(get creating)
    if ((p > 0)); then put creating $((p - 1)); else
      rm -f "$F/creating"
      put cp "$(new_node)"
      : >"$F/workers"
      new_node >>"$F/workers"
      put running_since "$(now)"
      put label wait
    fi
  elif has upgrading; then
    p=$(get upgrading)
    if ((p > 0)); then put upgrading $((p - 1)); else
      rm -f "$F/upgrading"
      put old_cp "$(cp_line)"
      put cp "$(new_node)"
      put version "$(get target)"
    fi
  elif has np_upgrading; then
    p=$(get np_upgrading)
    if ((p > 0)); then put np_upgrading $((p - 1)); else
      rm -f "$F/np_upgrading"
      local count i
      count=$(worker_lines | wc -l)
      : >"$F/workers"
      for ((i = 0; i < count; i++)); do new_node >>"$F/workers"; done
      put np_version "$(get version)"
      put np_label wait
      put pvc_pod $(($(get pvc_pod) + 1))
    fi
  elif has resizing; then
    p=$(get resizing)
    if ((p > 0)); then put resizing $((p - 1)); else
      rm -f "$F/resizing"
      while (($(worker_lines | wc -l) < $(get np_count))); do new_node >>"$F/workers"; done
    fi
  elif has destroying; then
    p=$(get destroying)
    if ((p > 0)); then put destroying $((p - 1)); else
      rm -f "$F/destroying" "$F/cluster"
      put ended "$(now)"
    fi
  fi
}

display_state() {
  if has destroying; then echo deleting
  elif has creating; then echo creating
  elif has upgrading || has np_upgrading; then echo upgrading
  else echo running
  fi
}

billing() {
  local since state end n=0
  since=$(get running_since)
  [[ -n $since ]] || return 0
  if has cluster; then state=open end=-; else state=closed end=$(get ended); fi
  echo "billing=KubernetesControlPlaneVCpu standard $state $since $end 2"
  n=$(get np_count)
  for ((i = 0; i < n; i++)); do
    echo "billing=KubernetesWorkerVCpu standard $state $since $end 2"
    echo "billing=KubernetesWorkerStorage standard $state $since $end 40"
  done
}

checks_cluster() { # k8s-cluster --cluster UBID [--nodepool UBID]...
  [[ $2 == --cluster && $3 == "$CLUSTER_ID" ]] || { echo "! no cluster ${3:-}" >&2 && exit 1; }
  [[ ${FAKE_CLUSTER_CHECKS_FAIL:-0} != 1 ]] || { echo "! PG::ConnectionBad: connection to server failed" >&2 && exit 1; }
  advance
  if ! has cluster; then
    echo "exists=0"
    echo "leftover_vms=0"
    if [[ ${FAKE_LEFTOVER_LB:-0} == 1 ]]; then echo "leftover_lbs=1"; else echo "leftover_lbs=0"; fi
    echo "leftover_subnets=0"
    echo "leftover_firewalls=0"
    billing
    return
  fi
  local cp eps="" vms="" ports="" line
  cp=$(cp_line)
  while read -r line; do
    [[ -n $line ]] || continue
    eps+="$(client_ip "$line"),"
    vms+="$(cut -d' ' -f2 <<<"$line"),"
  done < <(worker_lines)
  has svc && ports="8080:30080"
  cat <<EOF
exists=1
name=k8s-e2e
location=$SITE
project=pj0000000000000000000000cu
version=$(get version)
label=$(get label)
display_state=$(display_state)
cp_node_count=1
single_host=1
kubeconfig=$([[ -n $cp ]] && echo 1 || echo 0)
api_server_url=$([[ -n $cp ]] && echo "https://$(client_ip "$cp"):443")
internal_endpoint=$CLUSTER_ID.k8s.internal
services_endpoints=$(tr , '\n' <<<"${eps%,}" | sort | paste -sd, -)
services_lb=1b0000000000000000000000s1
services_lb_vms=$(tr , '\n' <<<"${vms%,}" | sort | paste -sd, -)
services_lb_ports=$ports
services_lb_up=1
node_vm_billing_open=${FAKE_BILLING_VM:-0}
node_boot_images=$([[ -n $cp ]] && echo ubuntu-noble)
nodepool=$NP_ID $NP_NAME $(get np_count) $(get np_version) $(get np_label)
EOF
  if [[ -n $cp ]]; then
    read -r node vm ip pub <<<"$cp"
    echo "node=$node cp active $vm running $HOST $ip $pub"
  fi
  while read -r node vm ip pub; do
    [[ -n $node ]] && echo "node=$node $NP_NAME active $vm running $HOST $ip $pub"
  done < <(worker_lines)
  if [[ ${4:-} == --probe ]]; then
    local kernel=6.8.0-147-generic
    [[ ${FAKE_STOCK_KERNEL:-0} == 0 ]] || kernel=6.8.0-31-generic
    { [[ -z $cp ]] || echo "$cp"; worker_lines; } | while read -r node _; do
      echo "node_facts=$node $kernel 2.2.1-0ubuntu1~24.04.3 enabled"
    done
  fi
  billing
}

checks_site() {
  local on pinned
  on=$(get site_k8s)
  pinned=v1.37,v1.36
  [[ ${FAKE_ONE_PIN:-0} == 0 ]] || pinned=v1.37
  [[ ${FAKE_NO_PIN:-0} == 0 ]] || pinned=""
  echo "byoh=1"
  echo "kubernetes=${on:-off}"
  echo "endpoint=$(get endpoint)"
  echo "hostname_suffix="
  echo "service_cidr4=$([[ $on == on ]] && echo 10.96.0.0/12)"
  echo "single_host=1"
  echo "held="
  echo "pinned=$pinned"
  echo "selectable=$pinned"
  echo "service_project=$(has enabled && echo $PROJECT_SVC)"
  echo "service_project_billable=$(has enabled && echo false)"
  echo "node_kernel=6.8.0-147-generic"
  echo "node_containerd=2.2.1-0ubuntu1~24.04.3"
  echo "monitor_scope=$(has enabled && echo LoadBalancerVmPort,KubernetesCluster,KubernetesNode)"
  echo "k8s_rates_missing=$(has rates || echo KubernetesControlPlaneVCpu/standard)"
  echo "granted=$(has granted && echo pj0000000000000000000000cu)"
  [[ $pinned != *v1.37* ]] || echo "version=v1.37 v1.37.1 -"
  [[ $pinned != *v1.36* ]] || echo "version=v1.36 v1.36.5 v1.37"
  echo "host=$HOST accepting kvm 8 50 5"
}

cmd_checks() { # m2-checks argv
  log "checks $*"
  case $1 in
    k8s-site) checks_site ;;
    k8s-cluster) checks_cluster "$@" ;;
    *) echo "fake checks: unhandled $*" >&2 && exit 97 ;;
  esac
}

cmd_bundle() {
  [[ $1 == exec && $2 == scripts/byoh/verify/m2-checks ]] || { echo "fake bundle: unhandled $*" >&2 && exit 97; }
  shift 2
  cmd_checks "$@"
}

cmd_admin() {
  log "admin $*"
  if [[ $1 == run && $2 == m2-checks ]]; then
    shift 2
    cmd_checks "$@"
    return
  fi
  case "$1 ${2:-}" in
    "k8s enable")
      touch "$F/enabled"
      echo "ok      env: wrote KUBERNETES_SERVICE_PROJECT_ID, KUBERNETES_BYOH_ONLY, MONITOR_RESOURCE_TYPES"
      ;;
    "k8s disable")
      has cluster && { echo "! 1 Kubernetes clusters exist; delete them first" && exit 2; }
      rm -f "$F/enabled"
      echo "ok      env: removed the Kubernetes settings"
      ;;
    "k8s status")
      if has enabled; then
        echo "ok      service project: $PROJECT_SVC (ubicloud-kubernetes-service), 0 VMs"
        echo "ok      KUBERNETES_BYOH_ONLY: only BYOH locations that offer Kubernetes are listed"
        echo "ok      MONITOR_RESOURCE_TYPES covers LoadBalancerVmPort, KubernetesCluster, KubernetesNode"
      else
        echo "off     service project: KUBERNETES_SERVICE_PROJECT_ID is unset (ubicloud-admin k8s enable)"
      fi
      ;;
    "k8s etcd-snapshot")
      local dir="" cluster="" a
      shift 2
      while (($#)); do
        a=$1
        shift
        case $a in
          --dir) dir=$1 && shift ;;
          --cluster) cluster=$1 && shift ;;
        esac
      done
      [[ -n $dir ]] || dir=$F/etcd-snapshots
      mkdir -p "$dir/$cluster"
      local name=etcd-snapshot-20261022T120000Z-vm000000000000000000000001.db
      echo "fake etcd snapshot" >"$dir/$cluster/$name"
      (cd "$dir/$cluster" && sha256sum "$name" >"$name.sha256")
      echo "pulled 19 bytes from $cluster-aaaaa" >&2
      echo "$dir/$cluster/$name"
      ;;
    "backup now")
      local dir=$F/backups/20261022T120000Z
      mkdir -p "$dir"
      echo age >"$dir/etcd-snapshots.tar.age"
      echo '{"etcd_snapshots": {"file": "etcd-snapshots.tar.age"}}' >"$dir/manifest.json"
      echo "ok      backup: $dir (1.0M)"
      ;;
    "site rates")
      if has rates; then echo "Wrote 0 rates copied from hetzner-fsn1"; else
        touch "$F/rates"
        echo "Wrote 12 rates copied from hetzner-fsn1"
      fi
      ;;
    "site set")
      local args=" ${*:4} "
      if [[ $args == *" --kubernetes "* ]]; then
        has enabled || { echo "! cannot turn Kubernetes on: KUBERNETES_SERVICE_PROJECT_ID is unset" && exit 1; }
        put site_k8s on
      elif [[ $args == *" --no-kubernetes "* ]]; then
        put site_k8s off
      fi
      [[ $args != *" --k8s-endpoint "* ]] || put endpoint "$(sed -n 's/.* --k8s-endpoint \([a-z]*\) .*/\1/p' <<<"$args")"
      echo "Updated location $3."
      ;;
    "site grant") touch "$F/granted" && echo "Project ${*: -1} can now use location $3." ;;
    "site revoke") rm -f "$F/granted" && echo "Revoked." ;;
    "site show")
      echo "Location      $3"
      if [[ $(get site_k8s) == on ]]; then
        echo "Kubernetes    on (endpoint $(get endpoint), service CIDR 10.96.0.0/12 (default), hostname suffix none (IP endpoints))"
      else
        echo "Kubernetes    off"
      fi
      ;;
    *) echo "fake admin: unhandled $*" >&2 && exit 97 ;;
  esac
}

kubeconfig() {
  local cp=$1
  cat <<EOF
apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: ZmFrZQ==
    server: https://$(client_ip "$cp"):443
    tls-server-name: $CLUSTER_ID.k8s.internal
  name: k8s-e2e
kind: Config
EOF
}

cmd_ubi() {
  log "ubi $*"
  [[ $1 == kc ]] || { echo "fake ubi: unhandled $*" >&2 && exit 97; }
  if [[ $2 == list ]]; then
    echo "location name id display_state version cp_node_count"
    return
  fi
  local ref=$2 verb=$3
  case $verb in
    create)
      if [[ $ref == eu-central-h1/* ]]; then
        if [[ ${FAKE_UPSTREAM_ACCEPTED:-0} == 1 ]]; then echo "Kubernetes cluster created with id: kc0000000000000000000000up" && return; fi
        echo "! Unexpected response status: 400"
        echo "Details: Validation failed for following fields: location"
        echo "  location: Kubernetes clusters are not supported in this location. Available locations: $SITE"
        exit 1
      fi
      if [[ $ref == */k8s-e2e-ha ]]; then
        if [[ ${FAKE_HA_ACCEPTED:-0} == 1 ]]; then echo "Kubernetes cluster created with id: kc0000000000000000000000ha" && return; fi
        echo "! Unexpected response status: 400"
        echo "Details: Validation failed for following fields: cp_nodes"
        echo "  cp_nodes: This location keeps every node of a cluster on one host, so 3 control-plane nodes give no high availability; use 1"
        exit 1
      fi
      [[ $(get site_k8s) == on ]] || { echo "! Kubernetes clusters are not supported in this location" && exit 1; }
      local v
      v=$(sed -n 's/.* -v \([^ ]*\) .*/\1/p' <<<" $* ")
      touch "$F/cluster"
      put version "$v"
      put np_version "$v"
      put np_count 1
      put np_label wait
      put label start
      put creating 2
      echo "Kubernetes cluster created with id: $CLUSTER_ID"
      ;;
    kubeconfig)
      has cluster || exit 1
      if [[ ${FAKE_STALE_KUBECONFIG:-0} == 1 ]] && has old_cp; then kubeconfig "$(get old_cp)"; else kubeconfig "$(cp_line)"; fi
      ;;
    show)
      local cp eps
      cp=$(cp_line)
      eps=$(while read -r line; do [[ -n $line ]] && client_ip "$line"; done < <(worker_lines) | sort | paste -sd, - | sed 's/,/, /g')
      cat <<EOF
id: $CLUSTER_ID
name: k8s-e2e
location: $SITE
display-state: $(display_state)
cp-node-count: 1
node-size: standard-2
version: $(get version)
api-server-endpoint: https://$(client_ip "$cp"):443
services-endpoints: $eps
EOF
      ;;
    upgrade)
      put target v1.37
      put upgrading 2
      echo "Scheduled version upgrade of Kubneretes cluster with id $CLUSTER_ID to version v1.37."
      ;;
    upgrade-nodepool)
      put np_upgrading 2
      put np_label upgrade
      echo "Scheduled version upgrade of nodepool $4 to version $(get version)."
      ;;
    resize-nodepool)
      local busy
      busy=$(get busy_refusals)
      if ((${busy:-0} < ${FAKE_BUSY:-0})); then
        put busy_refusals $((${busy:-0} + 1))
        echo "! Unexpected response status: 422"
        echo "Details: Nodepool is not ready to be resized"
        exit 1
      fi
      put np_count "$5"
      put resizing 2
      echo "Resized nodepool $4 to $5 nodes."
      ;;
    destroy)
      if [[ $ref == eu-central-h1/* ]]; then echo "Kubernetes cluster, if it exists, is now scheduled for destruction" && return; fi
      # A destroy that leaves something behind is seen at the first poll.
      if [[ ${FAKE_LEFTOVER_LB:-0} == 1 ]]; then put destroying 0; else put destroying 2; fi
      echo "Kubernetes cluster, if it exists, is now scheduled for destruction"
      ;;
    *) echo "fake ubi: unhandled $*" >&2 && exit 97 ;;
  esac
}

cmd_kubectl() {
  local kcfg="" args=()
  while (($#)); do
    case $1 in
      --kubeconfig) kcfg=$2 && shift 2 ;;
      --request-timeout=*) shift ;;
      *) args+=("$1") && shift ;;
    esac
  done
  set -- "${args[@]}"
  log "kubectl $*"
  [[ "$*" == "version --client" ]] && { echo "Client Version: v1.36.5" && return; }
  has cluster || { echo "Unable to connect to the server" >&2 && exit 1; }
  # The apiserver answers only on the current control-plane node.
  local server
  server=$(sed -n 's/^ *server: https:\/\/\([^:]*\):443$/\1/p' "$kcfg")
  [[ $server == "$(client_ip "$(cp_line)")" ]] || { echo "Unable to connect to the server: dial tcp $server:443: no route to host" >&2 && exit 1; }
  case "$*" in
    "version -o json")
      printf '{\n  "clientVersion": {\n    "gitVersion": "v1.36.5"\n  },\n  "serverVersion": {\n    "major": "1",\n    "gitVersion": "%s",\n    "platform": "linux/amd64"\n  }\n}\n' "$(full_of "$(get version)")"
      ;;
    "get nodes --no-headers")
      echo "cp Ready control-plane 1h $(full_of "$(get version)")"
      worker_lines | awk '{print $2 " Ready <none> 1h"}'
      ;;
    "get nodes -o jsonpath="*)
      full_of "$(get version)"
      worker_lines | while read -r _; do full_of "$(get np_version)"; done
      ;;
    "apply -f -")
      local manifest
      manifest=$(cat)
      grep -q '^kind: Service$' <<<"$manifest" && touch "$F/svc"
      grep -q '^kind: PersistentVolumeClaim$' <<<"$manifest" && { touch "$F/pvc" && put pvc_pod 1; }
      grep -q '^  name: e2e-web$' <<<"$manifest" && touch "$F/web"
      echo "applied"
      ;;
    "rollout status "*) echo "deployment successfully rolled out" ;;
    "get svc e2e-web -o jsonpath="*)
      if has svc && [[ ${FAKE_NO_INGRESS:-0} == 0 ]]; then
        worker_lines | while read -r line; do client_ip "$line"; done
      fi
      ;;
    "get pods -l app=e2e-pvc -o jsonpath="*) has pvc && echo "e2e-pvc-$(get pvc_pod) True" ;;
    "get pvc e2e-data -o jsonpath={.status.phase}") has pvc && echo Bound ;;
    "get pvc e2e-data -o jsonpath={.spec.volumeName}") echo pvc-0001 ;;
    "get pv pvc-0001 -o jsonpath={.spec.csi.driver}") echo csi.ubicloud.com ;;
    "exec deploy/e2e-pvc -- sh -c echo "*)
      put pvc_data "$(sed -n 's/.*echo \([^ ]*\) >.*/\1/p' <<<"$*")"
      put pvc_data_pod "$(get pvc_pod)"
      ;;
    "exec deploy/e2e-pvc -- cat /data/probe")
      if [[ ${FAKE_PVC_LOSES_DATA:-0} == 1 && $(get pvc_pod) != "$(get pvc_data_pod)" ]]; then
        echo "cat: can't open '/data/probe': No such file or directory" >&2
        exit 1
      fi
      get pvc_data && echo
      ;;
    "delete pod e2e-pvc-"*)
      put pvc_pod $(($(get pvc_pod) + 1))
      echo "pod deleted"
      ;;
    *) echo "fake kubectl: unhandled $*" >&2 && exit 97 ;;
  esac
}

cmd_curl() {
  log "curl $*"
  [[ $1 == --version ]] && { echo "curl 8.5.0" && return; }
  local url=${*: -1} ip port
  ip=$(sed -n 's|^http://\([^:]*\):\([0-9]*\)/$|\1|p' <<<"$url")
  port=$(sed -n 's|^http://\([^:]*\):\([0-9]*\)/$|\2|p' <<<"$url")
  if has svc && [[ $port == 8080 ]] && grep -qx "$ip" <<<"$(worker_ips)"; then
    echo "<title>Welcome to nginx!</title>"
  else
    echo "curl: (7) Failed to connect to $ip port $port" >&2
    exit 7
  fi
}

# The e2e waits in sleep: each MANUAL step it printed is done here.
cmd_sleep() {
  local work=${FAKE_WORK:?} manuals handled
  manuals=$(grep -c '  MANUAL ' "$work/k8s-e2e-report.txt" 2>/dev/null || true)
  handled=$(get manuals_done)
  if ((${manuals:-0} > ${handled:-0})); then
    put manuals_done "$manuals"
    touch "$work/manual-done"
  fi
  local n
  n=$(($(get sleeps) + 1))
  put sleeps "$n"
  ((n < 500)) || {
    echo "fake sleep: the e2e waited 500 times; it never ends" >&2
    kill -TERM "$PPID"
    exit 1
  }
}

case "$(basename "$0")" in
  admin) cmd_admin "$@" ;;
  bundle) cmd_bundle "$@" ;;
  ubi) cmd_ubi "$@" ;;
  kubectl) cmd_kubectl "$@" ;;
  curl) cmd_curl "$@" ;;
  sudo)
    [[ $1 == -n ]] && shift
    exec "$@"
    ;;
  systemctl) [[ "$*" == "is-active --quiet ubicloud-monitor" && ${FAKE_NO_MONITOR:-0} == 0 ]] ;;
  pgrep) [[ ${FAKE_NO_MONITOR:-0} == 0 ]] ;;
  sleep) cmd_sleep ;;
  *) exit 97 ;;
esac
