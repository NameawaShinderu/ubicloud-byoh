#!/bin/bash
# Runs scripts/byoh/test/real/k8s-e2e.sh (the Kubernetes real-run script,
# the Kubernetes plan's WP13) against the fake world of k8s-e2e-fake.sh:
# admin, bundle, ubi, kubectl, curl, sudo, systemctl, pgrep and sleep are
# that one fake, so every phase runs its real logic against answers like
# the real ones, and nothing reaches a host, a cluster or the network. It
# proves the phases' flow, their checks and their failure paths, not the
# product: the real run stays UNVERIFIED until the lead runs it.
#
# One ubi-q-k8s-e2e container (ruby:alpine-based ubi-bundler-m1 or IMG,
# on ubi-test-net, no ports) with the worktree mounted read-only.
#
#   scripts/byoh/test/k8s-e2e-stubs.sh
set -euo pipefail

WT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
NAME=ubi-q-k8s-e2e
docker rm -f "$NAME" >/dev/null 2>&1 || true
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT

docker run -i --rm --name "$NAME" --network ubi-test-net -v "$WT:/w:ro" -w /w "${IMG:-ubi-bundler-m1}" sh -c '
apk add --quiet bash coreutils >/dev/null 2>&1 || exit 9
exec bash -s' <<'INNER'
set -euo pipefail
T=/tmp/t
fails=0
ok() { echo "ok   $*"; }
bad() {
  echo "FAIL $*"
  fails=$((fails + 1))
}

PROJECT=pj0000000000000000000000cu
# run NAME [ENV=VALUE...] -- PHASE...: a fresh fake world and work dir.
run() {
  local name=$1
  shift
  local envs=()
  while [[ $1 != -- ]]; do
    envs+=("$1")
    shift
  done
  shift
  rm -rf "$T"
  mkdir -p "$T/bin" "$T/fake" "$T/work"
  for b in admin bundle ubi kubectl curl sudo systemctl pgrep sleep; do ln -s /w/scripts/byoh/test/k8s-e2e-fake.sh "$T/bin/$b"; done
  set +e
  env PATH="$T/bin:$PATH" FAKE="$T/fake" FAKE_WORK="$T/work" \
    BYOH_REAL_E2E=1 K8S_E2E_SITE=byoh-k8s-e2e K8S_E2E_PROJECT=$PROJECT K8S_E2E_LAYOUT=dev \
    UBI_TOKEN=t UBI_URL=https://api.ctrl.example/cli K8S_E2E_UBI=ubi ADMIN=admin K8S_E2E_WORK="$T/work" \
    "${envs[@]}" timeout 300 scripts/byoh/test/real/k8s-e2e.sh "$@" >"$T/out" 2>&1
  RC=$?
  set -e
  cp "$T/out" "/tmp/out-$name"
}
report_has() {
  if grep -qF -- "$2" "$T/work/k8s-e2e-report.txt"; then ok "$1"; else
    bad "$1: no '$2' in the report"
    sed 's/^/     | /' "$T/out" | tail -40
  fi
}
report_lacks() {
  if grep -qF -- "$2" "$T/work/k8s-e2e-report.txt"; then
    bad "$1: '$2' is in the report"
  else ok "$1"; fi
}
rc_is() {
  if [[ $RC == "$2" ]]; then ok "$1 (exit $RC)"; else
    bad "$1: exit $RC, wanted $2"
    sed 's/^/     | /' "$T/out" | tail -60
  fi
}
calls_have() {
  if grep -qF -- "$2" "$T/fake/calls"; then ok "$1"; else bad "$1: no '$2' among the fake's calls"; fi
}

# The happy path: every phase passes, in order.
run all -- all
rc_is "all phases pass against the fake" 0
for p in preflight k8s-enable location create wait-running kubeconfig show nodes-ready deploy service-lb pvc upgrade scale \
  etcd-snapshot billing destroy teardown; do
  report_has "phase $p passed" "== $p: PASS"
done
report_has "it creates the oldest minor with a pinned upgrade" "cluster k8s-e2e (v1.36)"
report_has "upstream's location is refused" "PASS  a cluster in eu-central-h1 (hetzner-fsn1) is refused"
report_has "and not offered" "PASS  the API's Kubernetes locations name neither eu-central-h1 nor us-east-a2"
report_has "the nodes took the first-boot path" "PASS  every node VM booted ubuntu-noble (the first-boot install)"
report_has "every node was probed" "PASS  every node was read over SSH"
report_has "the pinned kernel" "runs the pinned kernel 6.8.0-147-generic (6.8.0-147-generic)"
report_has "the pinned containerd" "runs the pinned containerd 2.2.1-0ubuntu1~24.04.3"
report_has "the etcd snapshot timer" "has ubicloud-etcd-snapshot.timer enabled (enabled)"
report_has "backup is not run in the development layout" "SKIP  ubicloud-admin backup now archiving the pulled snapshots (development layout)"
calls_have "nodes-ready probes the nodes" "checks k8s-cluster --cluster kc0000000000000000000000c1 --probe"
report_has "the 3-node control plane is refused" "PASS  a cluster with 3 control-plane nodes is refused on a single-host site"
report_has "the development layout asks for the .env.rb lines" "MANUAL add the lines k8s enable printed"
report_has "a rates copy asks for a restart" "MANUAL restart puma, respirate and bin/monitor (tmux) so that they load the new rates"
report_has "the kubeconfig names the control-plane node" "PASS  the kubeconfig names the apiserver at https://10.98.0.11:443"
report_has "kubectl reaches the pinned apiserver" "PASS  kubectl reaches the apiserver, which runs v1.36.5"
report_has "show lists the services endpoints" "PASS  show: services-endpoints 10.98.0.12"
report_has "the Service ingress is the worker" "PASS  the Service's ingress addresses are the services endpoints (10.98.0.12)"
report_has "the Service answers on the pool address" "PASS  the Service answers at 10.98.0.12:8080 (pool address)"
report_has "the public path is not run without K8S_E2E_PUBLIC" "SKIP  the Service through the workers' public addresses (K8S_E2E_PUBLIC is unset) (NOT RUN, UNVERIFIED)"
report_has "the volume keeps its data across a pod recreate" "PASS  the new pod reads the file back"
report_has "the upgrade re-syncs the kubeconfig" "PASS  the stored kubeconfig was re-synced to a current control-plane node (https://10.98.0.13:443)"
report_has "the moved apiserver address is explained" "a kubeconfig downloaded before the upgrade no longer reaches it"
report_has "the volume survives the worker replacement" "PASS  the volume's data survived the worker replacement"
report_has "the upgraded kubelets" "PASS  every kubelet runs v1.37.1"
report_has "the upgrade request is retried until accepted" "PASS  ubi kc upgrade is accepted (after 0s)"
report_has "the scale-up adds the worker to the load balancer" "PASS  every worker VM is in the services load balancer"
report_has "the new worker answers" "PASS  the Service answers on the new worker at 10.98.0.15:8080"
report_has "the snapshot is checked" "PASS  the snapshot matches its .sha256"
report_has "billing per worker" "PASS  one open KubernetesWorkerVCpu record per worker (2)"
report_has "the node VMs bill nothing" "PASS  the node VMs bill nothing of their own (service project)"
report_has "nothing is left" "PASS  no node VM, load balancer, subnet or firewall of the cluster is left"
report_has "records are closed" "PASS  every billing record is closed"
report_has "teardown turns the service off" "PASS  k8s status: the service project setting is gone"
report_has "the summary lists the public skip" "  service-lb: NOT RUN: the Service through the workers' public addresses"
report_has "the run always lists what it never covers" "== never run by this script (NOT RUN, UNVERIFIED):"
for item in "  multi-host:" "  3-node control plane:" "  node failure:" "  etcd restore:" "  etcd snapshot timer firing:" "  web UI:" \
  "  hostname suffix:" "  ULA return route:" "  metrics:" "  public endpoint:"; do
  report_has "the never-run list names${item%:}" "$item"
done
report_lacks "the upgrade ran, so it is not in the never-run list" "  upgrade: only one Kubernetes minor"
calls_have "the scale goes through the CLI" "ubi kc byoh-k8s-e2e/k8s-e2e resize-nodepool k8s-e2e-np 2"
calls_have "the snapshot goes to the work dir in the development layout" "admin k8s etcd-snapshot --cluster kc0000000000000000000000c1 --dir $T/work/etcd-snapshots"
grep -q 'unhandled' "$T/out" && bad "the fake met a command it does not know: $(grep unhandled "$T/out" | head -3)" || ok "the fake knew every command"
[[ ! -e $T/work/kubeconfig ]] && ok "teardown removes the kubeconfig" || bad "the kubeconfig is left"
calls_have "the run grants the site it found ungranted" "admin site grant byoh-k8s-e2e --project $PROJECT"
calls_have "and revokes that grant" "admin site revoke byoh-k8s-e2e --project $PROJECT"
calls_have "teardown turns Kubernetes off, which the run turned on" "admin site set byoh-k8s-e2e --no-kubernetes"
calls_have "and disables k8s, which the run enabled" "admin k8s disable"
report_has "teardown says the copied rates stay" "the Kubernetes rates copied into byoh-k8s-e2e's rate file stay"
grep -qE '^(k8s_was_on|k8s_old_endpoint|grant_existed|k8s_was_enabled)=' "$T/work/state" && bad "a clean teardown kept the site records: $(cat "$T/work/state")" || ok "a clean teardown forgets the site records"
grep -qx "nodepools=kn0000000000000000000000n1" "$T/work/state" && ok "the node pool is recorded" || bad "state: $(cat "$T/work/state")"

# A site that had the grant, Kubernetes (endpoint public) and the service
# project before the run keeps them: teardown undoes only what it did.
run pre FAKE_PREGRANTED=1 FAKE_PRE_ENABLED=1 FAKE_PRE_ON=public -- all
rc_is "all phases pass on a site that had Kubernetes already" 0
report_has "the existing grant is kept" "$PROJECT was granted byoh-k8s-e2e before this run; teardown keeps the grant"
grep -qF "admin site grant" "$T/fake/calls" && bad "it granted again" || ok "no second grant"
grep -qF "admin site revoke" "$T/fake/calls" && bad "it revoked a grant it did not make" || ok "no revoke"
grep -qF -- "--no-kubernetes" "$T/fake/calls" && bad "it turned off Kubernetes the site had before" || ok "Kubernetes stays on"
report_has "the endpoint mode goes back" "PASS  set --k8s-endpoint public (as before the run)"
[[ $(cat "$T/fake/endpoint") == public && $(cat "$T/fake/site_k8s") == on ]] && ok "the site is as it was" || bad "site: $(cat "$T/fake/site_k8s") $(cat "$T/fake/endpoint")"
grep -qF "admin k8s disable" "$T/fake/calls" && bad "it disabled k8s it found enabled" || ok "no k8s disable"
report_has "teardown says why k8s stays" "k8s was enabled before this run (or k8s-enable never ran)"

# m2-checks failing inside a phase is a FAIL of that phase, with its
# stderr in the report and the never-run list at the end.
run checksfail FAKE_CLUSTER_CHECKS_FAIL=1 -- preflight k8s-enable location create show
rc_is "a failing m2-checks k8s-cluster fails show" 1
report_has "create carries on without the node pool record" "info  m2-checks k8s-cluster failed right after create"
report_has "show names the failure" "FAIL  m2-checks k8s-cluster exited 1: ! PG::ConnectionBad: connection to server failed"
report_has "its stderr is in the report" "  | ! PG::ConnectionBad: connection to server failed"
report_has "the phase ends with its verdict" "== show: FAIL (1 failed)"
report_has "the never-run list follows a failure" "== never run by this script (NOT RUN, UNVERIFIED):"

# A command no phase checks failing (upgrade without the kubeconfig
# phase: no kubeconfig file) is logged as a FAIL by the ERR trap.
run errtrap -- preflight k8s-enable location create wait-running upgrade
rc_is "an unexpected error fails the phase" 1
report_has "the trap names the command" "FAIL  unexpected: line"
report_has "the phase ends with its verdict" "== upgrade: FAIL (an unexpected error)"
report_has "the never-run list follows" "  etcd restore:"

# A cluster that never reaches running: its node pool is still recorded,
# so destroy counts the worker VMs.
run slow K8S_E2E_CREATE_WAIT=0 -- preflight k8s-enable location create wait-running
rc_is "a cluster not running in time fails wait-running" 1
grep -qx "nodepools=kn0000000000000000000000n1" "$T/work/state" && ok "the node pool was recorded at create" || bad "state: $(cat "$T/work/state")"
calls_have "the next read passes it to m2-checks" "checks k8s-cluster --cluster kc0000000000000000000000c1 --nodepool kn0000000000000000000000n1"

# A packaged control plane: checks through ubicloud-admin run, the
# snapshot in the state directory, no MANUAL step, the public endpoint.
run packaged K8S_E2E_LAYOUT=packaged K8S_E2E_PUBLIC=1 -- all
rc_is "all phases pass on a packaged layout with K8S_E2E_PUBLIC=1" 0
calls_have "checks run through ubicloud-admin run" "admin run m2-checks k8s-site --location byoh-k8s-e2e"
calls_have "the snapshot takes no --dir" "admin k8s etcd-snapshot --cluster kc0000000000000000000000c1"
report_lacks "no MANUAL step" "MANUAL"
calls_have "backup now runs" "admin backup now"
report_has "the backup holds the snapshots" "PASS  backup now archived the snapshots ($T/fake/backups/20261022T120000Z/etcd-snapshots.tar.age)"
report_has "its manifest lists them" "PASS  its manifest lists them"
report_has "the endpoint is public" "PASS  set --kubernetes --k8s-endpoint public"
report_has "the kubeconfig names the public address" "PASS  the kubeconfig names the apiserver at https://3.6.0.11:443"
report_has "the Service answers on the EIP" "PASS  the Service answers at 3.6.0.12:8080 (public address)"
report_lacks "the public endpoint is not in the never-run list" "  public endpoint:"
report_has "every phase passed" "== summary: every phase given passed"

# A busy node pool refuses the resize for a while; teardown can keep k8s.
run busy FAKE_BUSY=2 K8S_E2E_KEEP_ENABLED=1 -- all
rc_is "a resize refused while the node pool is busy is retried" 0
report_has "the resize was retried" "PASS  ubi kc resize-nodepool k8s-e2e-np 2 is accepted"
report_has "teardown keeps k8s" "K8S_E2E_KEEP_ENABLED=1: the service project and the monitor scope stay"
report_lacks "no k8s disable" "PASS  k8s disable"
[[ $(grep -c 'resize-nodepool' "$T/fake/calls") == 3 ]] && ok "two refusals, then the resize" || bad "resize calls: $(grep -c resize-nodepool "$T/fake/calls")"

# With one pinned minor the upgrade is reported as not run.
run onepin FAKE_ONE_PIN=1 -- all
rc_is "with one pinned minor the run passes" 0
report_has "it creates the only pinned minor" "cluster k8s-e2e (v1.37)"
report_has "the upgrade is skipped" "SKIP  upgrade (v1.37 has no pinned next minor"
report_has "the phase line says NOT RUN" "== upgrade: NOT RUN (UNVERIFIED)"
report_has "the never-run list names the upgrade" "  upgrade: only one Kubernetes minor is pinned after v1.37"

# Failures stop the run with exit 1 at the phase that failed.
run ha FAKE_HA_ACCEPTED=1 -- preflight k8s-enable location create wait-running
rc_is "an accepted 3-node control plane fails create" 1
report_has "create names it" "FAIL  a cluster with 3 control-plane nodes was accepted on a single-host site"
grep -q '== wait-running' "$T/work/k8s-e2e-report.txt" && bad "wait-running ran after a failed phase" || ok "no phase runs after a failure"

run stock FAKE_STOCK_KERNEL=1 -- preflight k8s-enable location create wait-running kubeconfig nodes-ready
rc_is "nodes on another kernel fail nodes-ready" 1
report_has "nodes-ready names it" "FAIL  node kd000000000000000000000001 runs the pinned kernel 6.8.0-147-generic (6.8.0-31-generic)"

run upstream FAKE_UPSTREAM_ACCEPTED=1 -- preflight k8s-enable location create
rc_is "an accepted cluster in eu-central-h1 fails create" 1
report_has "create names it" "FAIL  a cluster in eu-central-h1 (hetzner-fsn1) was accepted (KUBERNETES_BYOH_ONLY)"
calls_have "and deletes it" "ubi kc eu-central-h1/k8s-e2e-upstream destroy -f"

run ingress FAKE_NO_INGRESS=1 K8S_E2E_WAIT=0 -- preflight k8s-enable location create wait-running kubeconfig deploy service-lb
rc_is "a Service without ingress fails service-lb" 1
report_has "service-lb names it" "FAIL  the Service's ingress addresses are the services endpoints (10.98.0.12) (not within 0s)"

run pvc FAKE_PVC_LOSES_DATA=1 -- preflight k8s-enable location create wait-running kubeconfig pvc
rc_is "a volume that loses its file fails pvc" 1
report_has "pvc names it" "FAIL  the new pod reads the file back"

run stale FAKE_STALE_KUBECONFIG=1 -- preflight k8s-enable location create wait-running kubeconfig pvc upgrade
rc_is "a kubeconfig not re-synced after the upgrade fails upgrade" 1
report_has "upgrade names it" "FAIL  the stored kubeconfig was re-synced to a current control-plane node (it names https://10.98.0.11:443, the cluster's is https://10.98.0.13:443)"

run vmbill FAKE_BILLING_VM=1 -- preflight k8s-enable location create wait-running billing
rc_is "a billed node VM fails billing" 1
report_has "billing names it" "FAIL  the node VMs bill nothing of their own (service project)"

run leftover FAKE_LEFTOVER_LB=1 K8S_E2E_DESTROY_WAIT=0 -- preflight k8s-enable location create wait-running destroy
rc_is "a load balancer left behind fails destroy" 1
report_has "destroy names it" "FAIL  no node VM, load balancer, subnet or firewall of the cluster is left (not within 0s)"
report_has "destroy shows what is left" "  leftover_lbs=1"

run monitor FAKE_NO_MONITOR=1 -- preflight k8s-enable
rc_is "no running bin/monitor fails k8s-enable" 1
report_has "k8s-enable names it" "FAIL  the scoped bin/monitor runs"

# Usage and refusals.
run refuse BYOH_REAL_E2E=0 -- all
rc_is "refuses without BYOH_REAL_E2E=1" 2
grep -q "refusing: this creates and deletes Kubernetes clusters" "$T/out" && ok "says why" || bad "no refusal text"
run nopin FAKE_NO_PIN=1 -- preflight
rc_is "refuses while no minor is pinned" 2
grep -q "refusing: no Kubernetes minor has a complete pin set" "$T/out" && ok "names the pins" || bad "no pin refusal: $(cat "$T/out")"
run nophase -- frob
rc_is "an unknown phase is a usage error" 2
run nosite K8S_E2E_SITE= -- preflight
rc_is "K8S_E2E_SITE is required" 2
run badproject K8S_E2E_PROJECT=nope -- preflight
rc_is "K8S_E2E_PROJECT must be a project ubid" 2
run badurl UBI_URL=https://api.ctrl.example -- preflight
rc_is "UBI_URL must end in /cli" 2
run badversion K8S_E2E_VERSION=v1.35 -- preflight
rc_is "an unpinned K8S_E2E_VERSION is a usage error" 2
run nostate -- kubeconfig
rc_is "a phase whose cluster is not recorded is a usage error" 2
grep -q "run create first" "$T/out" && ok "it names the phase to run" || bad "no hint: $(cat "$T/out")"

# --- aws-e2e up.sh, role k8s, against a fake aws ----------------------------
# A copy of the harness (up.sh writes var/aws-e2e under the repository)
# and an aws that keeps security groups, rules, one instance per role and
# EIPs as files and prints what the queries up.sh sends would print.
R=/tmp/r
A=/tmp/aws
up() { # [ENV=VALUE...]: runs up.sh k8s in the copy
  set +e
  env PATH="$T/bin:$PATH" AWS_STATE=$A E2E_RUN=k8s1 E2E_VPC=vpc-1 E2E_SUBNET=subnet-1 E2E_KEY_NAME=k E2E_KEY=/dev/null \
    E2E_OPERATOR_CIDR=203.0.113.7/32 "$@" "$R/scripts/byoh/test/aws-e2e/up.sh" k8s >"$T/out" 2>&1
  RC=$?
  set -e
}
rm -rf "$R" "$A" "$T"
mkdir -p "$R/scripts/byoh/test" "$R/terraform/aws-byoh" "$A" "$T/bin"
cp -r /w/scripts/byoh/test/aws-e2e "$R/scripts/byoh/test/"
cp /w/terraform/aws-byoh/user-data-data.sh "$R/terraform/aws-byoh/"
cat >"$T/bin/aws" <<'AWS'
#!/bin/bash
# Fake aws for up.sh: state in $AWS_STATE.
S=${AWS_STATE:?}
all=" $* "
echo "aws $*" >>"$S/calls"
val() { sed -n "s/.* $1 \([^ ]*\) .*/\1/p" <<<"$all"; }
filter() { sed -n "s/.*Name=$1,Values=\([^ ]*\) .*/\1/p" <<<"$all"; }
case "$1 $2" in
  "ec2 describe-vpcs") echo ubicloud-byoh-test ;;
  "ec2 describe-security-groups") cat "$S/sg-$(filter group-name)" 2>/dev/null || true ;;
  "ec2 create-security-group") echo "sg-$(val --group-name)" | tee "$S/sg-$(val --group-name)" ;;
  "ec2 authorize-security-group-ingress") echo "$(val --group-id) $(val --ip-permissions)" >>"$S/rules" ;;
  "ssm get-parameter") echo ami-1 ;;
  "ec2 run-instances") echo "$*" >"$S/run" && touch "$S/instance" && echo i-k8s ;;
  "ec2 wait") ;;
  "ec2 describe-instances")
    if [[ $all == *" --instance-ids "* ]]; then printf '10.98.0.5\t13.0.0.5\teni-1\n'
    elif [[ -e $S/instance ]]; then echo i-k8s; fi
    ;;
  "ec2 describe-network-interfaces") printf '10.98.0.6\t10.98.0.7\t10.98.0.8\t10.98.0.9\t10.98.0.10\n' ;;
  "service-quotas get-service-quota")
    [[ -n ${FAKE_EIP_QUOTA:-} ]] || { echo "AccessDeniedException" >&2 && exit 254; }
    echo "$FAKE_EIP_QUOTA"
    ;;
  "ec2 describe-addresses")
    n=$(ls "$S" | grep -c '^alloc-')
    if [[ $all == *"length(Addresses)"* ]]; then
      if [[ $all == *"tag:E2E"* ]]; then echo "$n"; else echo $((n + ${FAKE_EIPS_ELSEWHERE:-0})); fi
    elif [[ $all == *" --allocation-ids "* ]]; then cut -d' ' -f2 "$S/alloc-$(val --allocation-ids)"
    else
      ip=$(filter private-ip-address)
      hit=$(grep -l " $ip\$" "$S"/alloc-* 2>/dev/null | head -1)
      if [[ -n $hit ]]; then cut -d' ' -f2 "$hit"; else echo None; fi
    fi
    ;;
  "ec2 allocate-address")
    n=$(($(ls "$S" | grep -c '^alloc-') + 1))
    echo "- 3.6.1.$n -" >"$S/alloc-eipalloc-$n"
    echo "eipalloc-$n"
    ;;
  "ec2 associate-address")
    f=$S/alloc-$(val --allocation-id)
    echo "- $(cut -d' ' -f2 "$f") $(val --private-ip-address)" >"$f"
    ;;
  *) echo "fake aws: unhandled $*" >&2 && exit 97 ;;
esac
AWS
chmod +x "$T/bin/aws"
mkdir -p "$R/var/aws-e2e/k8s1"
echo "CTRL_PUB=13.0.0.9" >"$R/var/aws-e2e/k8s1/state"

up FAKE_EIP_QUOTA=5 FAKE_EIPS_ELSEWHERE=1
rc_is "up.sh k8s refuses when its five EIPs do not fit the quota" 2
grep -q "need 5 more Elastic IPs, and ap-south-1 has 1 of its 5" "$T/out" && ok "it says how many it needs and has" || bad "no quota refusal: $(cat "$T/out")"
grep -q -- "--desired-value 6" "$T/out" && ok "and the increase to ask for" || bad "no increase hint: $(cat "$T/out")"
grep -qE '^aws ec2 (run-instances|create-security-group|allocate-address)' "$A/calls" && bad "it created something before refusing" || ok "nothing is created before the refusal"
: >"$A/calls"

(cd "$R/scripts/byoh/test/aws-e2e" && E2E_RUN=k8s1 E2E_VPC=vpc-1 E2E_SUBNET=subnet-1 E2E_KEY_NAME=k E2E_KEY=/dev/null E2E_OPERATOR_CIDR=203.0.113.7/32 \
  bash -c 'source ./lib.sh; default_roles | paste -sd" " -; role_eip_count ctrl; role_eip_count kvm; role_eip_count k8s; role_eip_count emu') >"$T/roles" 2>&1
[[ $(cat "$T/roles") == "$(printf 'ctrl kvm ct emu pvm pvme\n1\n1\n5\n0')" ]] && ok "the default roles leave k8s out; ctrl, kvm, k8s, emu hold 1, 1, 5, 0 EIPs" || bad "roles: $(cat "$T/roles")"

up FAKE_EIP_QUOTA=5
rc_is "up.sh k8s runs against the fake aws" 0
STATE_FILE=$R/var/aws-e2e/k8s1/state
POOLS=$R/var/aws-e2e/k8s1/k8s-pools.yaml
grep -q -- '--instance-type m8i.4xlarge' "$A/run" && ok "the k8s role launches an m8i.4xlarge" || bad "instance type: $(cat "$A/run")"
grep -q -- 'NestedVirtualization=enabled' "$A/run" && ok "with nested virtualization" || bad "no nested virtualization"
grep -q '"SecondaryPrivateIpAddressCount":5' "$A/run" && ok "and five secondary IPs" || bad "secondary IPs: $(cat "$A/run")"
[[ $(grep -c '^aws ec2 allocate-address' "$A/calls") == 5 ]] && ok "five EIPs are allocated" || bad "allocations: $(grep -c allocate-address "$A/calls")"
grep -qx 'K8S_EIPS=10.98.0.6=3.6.1.1,10.98.0.7=3.6.1.2,10.98.0.8=3.6.1.3,10.98.0.9=3.6.1.4,10.98.0.10=3.6.1.5' "$STATE_FILE" && ok "the state maps each secondary IP to its EIP" || bad "state: $(cat "$STATE_FILE")"
grep -qx 'K8S_EIP=3.6.1.1' "$STATE_FILE" && ok "K8S_EIP is the first EIP" || bad "no K8S_EIP"
[[ $(grep -c 'exposure: nat' "$POOLS") == 5 ]] && ok "the pools.yaml has five nat /32s" || bad "pools: $(cat "$POOLS")"
grep -qF '    external: {"10.98.0.10": "3.6.1.5"}' "$POOLS" && ok "each with its EIP as external" || bad "pools: $(cat "$POOLS")"
grep -qx '  - cidr: 10.98.0.6/32' "$POOLS" && grep -qx '    delivery: fabric' "$POOLS" && ok "fabric /32s" || bad "pools: $(cat "$POOLS")"
grep -q '"FromPort":8080' "$A/rules" && bad "the data plane took 8080 without K8S_E2E_PUBLIC" || ok "no data-plane ingress without K8S_E2E_PUBLIC"
if command -v ruby >/dev/null; then
  ruby -ryaml -e 'd = YAML.safe_load(File.read(ARGV[0])); exit(d["version"] == 2 && d["routed_networks"].size == 5 && d["routed_networks"][4]["external"] == {"10.98.0.10" => "3.6.1.5"} ? 0 : 1)' "$POOLS" &&
    ok "the pools.yaml parses as YAML" || bad "the pools.yaml does not parse as expected"
fi

up K8S_E2E_PUBLIC=1 FAKE_EIP_QUOTA=5 FAKE_EIPS_ELSEWHERE=3
rc_is "a rerun with K8S_E2E_PUBLIC=1 runs (it needs no further EIP, so the quota is not asked)" 0
grep -q '^aws service-quotas' "$A/calls" && [[ $(grep -c '^aws service-quotas' "$A/calls") == 1 ]] && ok "only the first run read the quota" || bad "quota reads: $(grep -c '^aws service-quotas' "$A/calls")"
[[ $(grep -c '^aws ec2 allocate-address' "$A/calls") == 5 ]] && ok "a rerun allocates no further EIP" || bad "a rerun allocated more"
[[ $(grep -c '^aws ec2 run-instances' "$A/calls") == 1 ]] && ok "a rerun launches nothing" || bad "a rerun launched again"
for src in 203.0.113.7/32 13.0.0.9/32; do
  for port in 443 8080; do
    grep -q "^sg-ubi-e2e-k8s1-data .*\"FromPort\":$port,.*\"CidrIp\":\"$src\"" "$A/rules" && ok "K8S_E2E_PUBLIC=1 opens $port to $src" || bad "no rule for $port from $src: $(cat "$A/rules")"
  done
done
[[ $(grep -c '"FromPort":8080' "$A/rules") == 2 ]] && ok "only those /32s" || bad "rules: $(cat "$A/rules")"

rm -rf "$A"/* "$R/var/aws-e2e/k8s1"
up E2E_TYPE_K8S=m8i.2xlarge
rc_is "E2E_TYPE_K8S runs (without quota access it only warns)" 0
grep -q "warning: could not read the Elastic IP quota" "$T/out" && ok "it warns that the quota is unknown" || bad "no warning: $(cat "$T/out")"
grep -q -- '--instance-type m8i.2xlarge' "$A/run" && ok "E2E_TYPE_K8S overrides the instance type" || bad "instance type: $(cat "$A/run")"

echo "$fails failed"
((fails == 0))
INNER
