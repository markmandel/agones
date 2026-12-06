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

# Migrate rx-src's Xonotic into rx-dst, which waits in the runc-mig runtime (rx-pods.yaml), with
# CRIU lazy pages. Then check kubelet manages the restored container, and that deleting the
# source and then the destination pod both work. Run from the host. P: minikube profile.
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-criu} N1=${P:-criu} N2=${P:-criu}-m02
kubectl() { command kubectl --context "$P" "$@"; }
on() { local n=$1; shift; minikube -p "$P" ssh -n "$n" -- "sudo $*"; }
K=/home/docker/cr.sh
for n in $N1 $N2; do
  minikube -p "$P" cp cr.sh "$n:$K" >/dev/null
  minikube -p "$P" cp probe.py "$n:/home/docker/probe.py" >/dev/null
  on $n mkdir -p /tmp/cr /run/runc-mig
done
ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }
N1IP=$(ip $N1) N2IP=$(ip $N2)
q() { local r; for _ in 1 2 3; do r=$(on $N1 bash $K query - "$1" "${2:-xonotic-status}" | tr -d '\r'); [ -n "$r" ] && break; sleep 0.6; done; echo "$r"; }
scores() { q "$1" | grep -o '|[0-9-]* [0-9]* "[^"]*"' | tr -d '|' | tr '\n' ' '; }

kubectl delete -f rx-pods.yaml --ignore-not-found --wait=true --timeout=120s >/dev/null
kubectl apply -f <(python3 -I -c "print(open('rx-pods.yaml').read().split('---')[0])") >/dev/null
kubectl wait pod/rx-src --for=condition=Ready --timeout=120s >/dev/null
SIP=$(kubectl get pod rx-src -o jsonpath='{.status.podIP}')
for _ in $(seq 120); do [ -n "$(q $SIP xonotic)" ] && break; sleep 1; done
sleep "${SETTLE:-15}"
echo "src $SIP: $(scores $SIP)"

kubectl apply -f <(python3 -I -c "print(open('rx-pods.yaml').read().split('---')[1])") >/dev/null
for _ in $(seq 120); do
  on $N2 grep -q waiting.for.a.migration /run/runc-mig/runc-mig.log 2>/dev/null && break; sleep 1
done
D=$(on $N2 crictl pods --name rx-dst -q --no-trunc | tr -d '\r')
DIP=$(on $N2 crictl inspectp "$D" | jq -r .status.network.ip | tr -d '\r')
echo "rx-dst waiting to receive, pod IP $DIP: $(kubectl get pod rx-dst -o jsonpath='{.status.containerStatuses[0].state}')"

for p in src:$SIP dst:$DIP; do
  on $N1 "bash -c '(setsid nohup bash $K probe ${p%%:*} ${p#*:} xonotic >/dev/null 2>&1 </dev/null &)'"
done
sleep 2
T0=$(on $N1 date +%T.%3N | tr -d '\r')
on $N1 bash $K lazysend xonotic "$N2IP" 6400 "$N1IP"
kubectl wait pod/rx-dst --for=condition=Ready --timeout=60s >/dev/null
sleep 3
on $N1 bash $K probe-stop src
on $N1 bash $K probe-stop dst
on $N1 bash $K outage - "$T0"
on $N2 tail -n 4 /run/runc-mig/runc-mig.log
echo "dst $DIP: $(scores $DIP)"
kubectl get pod rx-src rx-dst -o wide
kubectl get pod rx-dst -o jsonpath='{"rx-dst container: "}{.status.containerStatuses[0].state}{" restarts="}{.status.containerStatuses[0].restartCount}{"\n"}'
echo "rx-dst logs (kubectl logs, last 3 lines):"; kubectl logs rx-dst --tail=3 || true

sleep 5
time kubectl delete pod rx-src --wait=true --timeout=60s
echo "dst after deleting rx-src: $(scores $DIP)"
