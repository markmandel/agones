#!/bin/bash
# Copyright Contributors to Agones a Series of LF Projects, LLC.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Live-migrate a real Agones GameServer's pod (xonotic-gameserver.yaml: game + SDK sidecar, an
# init container with SidecarContainers) into a hand-built placeholder pod on node 2, without
# any Agones changes. Allocates the GameServer first (only Allocated ones get migrated). The
# placeholder is pod 1's spec with receive annotations for every container, pinned to node 2,
# with no Agones labels or owner, so Agones doesn't know about it. Pod 1 is left running:
# inspect what kubelet and Agones do once its VM has left, then delete it by hand.
# Needs Agones and the kata-clh-mig runtime class (see the plan). P picks the minikube profile.
# RC=<runtime class> overrides kata-clh-mig (e.g. kata-clh-rs-mig, the runtime-rs shim).
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-mig-docker} N1=${P:-mig-docker} N2=${P:-mig-docker}-m02
GS=xonotic-mig DST=xonotic-mig-dst
kubectl() { command kubectl --context "$P" "$@"; }
N2IP=$(kubectl get node "$N2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
K=/home/docker/kmig.sh
on() { local n=$1; shift; minikube -p $P ssh -n "$n" -- "sudo $*"; }
ts() { date +%T.%3N; }

for n in $N1 $N2; do
  on $n mkdir -p /tmp/mig
  minikube -p $P cp kmig.sh "$n:$K" >/dev/null
done
for old in $(on $N1 crictl pods --name $GS -q --no-trunc 2>/dev/null | tr -d '\r'); do
  on $N1 bash $K thaw "$old" >/dev/null 2>&1 || true
done
kubectl delete gs $GS --ignore-not-found --wait=true --timeout=120s >/dev/null
kubectl delete pod $DST --ignore-not-found --wait=true --timeout=120s >/dev/null

sed -e "s/NODE/$N1/" -e "s/runtimeClassName: kata-clh-mig$/runtimeClassName: ${RC:-kata-clh-mig}/" xonotic-gameserver.yaml | kubectl apply -f - >/dev/null
kubectl label gs $GS mig=xonotic --overwrite >/dev/null
echo "$(ts) waiting for $GS to be Ready"
kubectl wait gs/$GS --for=jsonpath='{.status.state}'=Ready --timeout=300s >/dev/null
kubectl create -f - -o jsonpath='{"allocation: "}{.status.state}{" "}{.status.gameServerName}{"\n"}' <<'EOF'
apiVersion: allocation.agones.dev/v1
kind: GameServerAllocation
spec:
  selectors:
    - matchLabels: {mig: xonotic}
EOF
kubectl get gs $GS -o jsonpath='{"gs: "}{.status.state}{" "}{.status.address}{":"}{.status.ports[0].port}{"\n"}'

SIP=$(kubectl get pod $GS -o jsonpath='{.status.podIP}')
S=$(on $N1 crictl pods --name $GS --state ready -q --no-trunc | tr -d '\r')
# Every container in the VM, the restartable init (SDK sidecar) one included: name=ID,...
MAP=$(on $N1 crictl ps --pod "$S" -o json | tr -d '\r' |
  jq -r '[.containers[] | "\(.metadata.name)=\(.id)"] | join(",")')
echo "source sandbox $S, ip $SIP, containers $MAP"
q() {
  local r; for _ in 1 2 3; do r=$(on $N1 bash $K query - "$1" xonotic-status | tr -d '\r'); [ -n "$r" ] && break; sleep 0.6; done
  echo "$r" | sed -E 's/\\d0_blind_id.*@[^|]*\|/ ... |/'
}
sleep 20   # let the bots play a bit
echo "before: $(q $SIP)"

on $N2 "bash -c 'ss -tln | grep -q \":6000 \" || bash $K bridge-in - 6000'"
on $N2 rm -f /run/vc/migrate-in.sock
kubectl get pod $GS -o json | jq --arg dst $DST --arg node $N2 --arg src "$S" --arg map "$MAP" '
  {apiVersion, kind,
   metadata: {name: $dst, namespace: .metadata.namespace, annotations: {
     "migrate.agones.dev/receive": "unix:/run/vc/migrate-in.sock",
     "migrate.agones.dev/source-sandbox": $src,
     "migrate.agones.dev/containers": $map}},
   spec: (.spec | del(.nodeSelector) | .nodeName = $node)}' | kubectl apply -f - >/dev/null
D=
for _ in $(seq 90); do
  D=$(on $N2 crictl pods --name $DST --state ready -q --no-trunc 2>/dev/null | tr -d '\r')
  [ -n "$D" ] && on $N2 test -S /run/vc/migrate-in.sock 2>/dev/null && break
  sleep 1
done
[ -n "$D" ] && on $N2 test -S /run/vc/migrate-in.sock || { echo "placeholder never started waiting"; exit 1; }
echo "$(ts) placeholder sandbox $D is waiting to receive"

on $N2 "bash -c '(setsid nohup bash $K diff-recv $D 6101 >/tmp/mig/kdiff.log 2>&1 </dev/null &); sleep 1'"
on $N1 bash $K diff-send "$S" $N2IP 6101
sleep 1
on $N2 cat /tmp/mig/kdiff.log

DIP=$(on $N2 bash $K pod-ip "$D" | tr -d '\r')
echo "placeholder pod IP $DIP"
for p in src:$SIP dst:$DIP; do
  on $N1 "bash -c '(setsid nohup bash $K probe ${p%%:*} ${p#*:} xonotic >/dev/null 2>&1 </dev/null &)'"
done
sleep 2
T0=$(on $N1 date +%T.%3N | tr -d '\r')
on $N1 bash $K migrate-out "$S" $N2IP 6000
kubectl wait pod/$DST --for=condition=Ready --timeout=90s >/dev/null || echo "placeholder not Ready"
on $N2 bash $K drop-stale-ips "$D" "$DIP"
sleep 3
on $N1 bash $K probe-stop src
on $N1 bash $K probe-stop dst
echo "CH migration events (source):"
on $N1 bash $K mig-events "$S"
on $N1 bash $K outage - "$T0"
echo "after, at pod 2 IP $DIP: $(q $DIP)"
kubectl get pod $GS $DST -o wide
kubectl get gs $GS
echo "src sandbox $S on $N1, dst sandbox $D on $N2"
