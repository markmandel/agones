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

# Migrate an already-migrated pod again: run after receive-run.sh, which leaves mig-dst (node 2)
# holding the VM that started in mig-src. Moves it to a new pod, mig-dst2, back on node 1.
# The guest knows itself by the IDs it booted with, so mig-dst2 names the *original* sandbox and
# containers, copied from mig-dst's annotations, not mig-dst's own.
# Same P, RC, KIND and QKIND as receive-run.sh.
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-mig-docker} FROM=${P:-mig-docker}-m02 TO=${P:-mig-docker}
KIND=${KIND:-guest}; QKIND=${QKIND:-$KIND}
kubectl() { command kubectl --context "$P" "$@"; }
K=/home/docker/kmig.sh
on() { local n=$1; shift; minikube -p $P ssh -n "$n" -- "sudo $*"; }
q() {
  local r; for _ in 1 2 3; do r=$(on $FROM bash $K query - "$1" $QKIND | tr -d '\r'); [ -n "$r" ] && break; sleep 0.6; done
  echo "$r"
}
TOIP=$(kubectl get node "$TO" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
for n in $FROM $TO; do minikube -p $P cp kmig.sh "$n:$K" >/dev/null; done
kubectl delete pod mig-dst2 --ignore-not-found --wait=true --timeout=120s >/dev/null

S=$(on $FROM crictl pods --name '^mig-dst$' --state ready -q --no-trunc | tr -d '\r')
SIP=$(kubectl get pod mig-dst -o jsonpath='{.status.podIP}')
echo "before: $(q $SIP)"
on $TO "bash -c 'ss -tln | grep -q \":6000 \" || bash $K bridge-in - 6000'"
on $TO rm -f /run/vc/migrate-in.sock
kubectl get pod mig-dst -o json | jq --arg node $TO '
  {apiVersion, kind, metadata: {name: "mig-dst2", annotations: (.metadata.annotations
     | with_entries(select(.key | startswith("migrate.agones.dev/"))))},
   spec: (.spec | .nodeName = $node | del(.volumes, .containers[].volumeMounts))}' |
  kubectl apply -f - >/dev/null
D= W8=
for _ in $(seq 60); do
  D=$(on $TO crictl pods --name mig-dst2 --state ready -q --no-trunc 2>/dev/null | tr -d '\r')
  [ -n "$D" ] && on $TO test -S /run/vc/migrate-in.sock 2>/dev/null && W8=1 && break
  sleep 1
done
[ -n "$W8" ] || { echo "placeholder never started waiting"; exit 1; }
on $TO "bash -c '(setsid nohup bash $K diff-recv $D 6101 >/tmp/mig/kdiff.log 2>&1 </dev/null &); sleep 1'"
on $FROM bash $K diff-send "$S" $TOIP 6101
DIP=$(on $TO bash $K pod-ip "$D" | tr -d '\r')
echo "sandbox $S ($SIP) -> $D ($DIP)"
for p in src:$SIP dst:$DIP; do
  on $FROM "bash -c '(setsid nohup bash $K probe ${p%%:*} ${p#*:} $KIND >/dev/null 2>&1 </dev/null &)'"
done
sleep 2
T0=$(on $FROM date +%T.%3N | tr -d '\r')
on $FROM bash $K migrate-out "$S" $TOIP 6000
kubectl wait pod/mig-dst2 --for=condition=Ready --timeout=60s >/dev/null
on $TO bash $K drop-stale-ips "$D" "$DIP"
sleep 3
on $FROM bash $K probe-stop src
on $FROM bash $K probe-stop dst
on $FROM bash $K outage - "$T0"
echo "after, at $DIP: $(q $DIP)"
kubectl delete pod mig-dst --wait=true --timeout=60s
sleep 2
kubectl get pod mig-dst2 -o wide
echo "after deleting mig-dst: $(q $DIP)"
