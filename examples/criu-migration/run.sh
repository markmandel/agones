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

# CRIU spike: move cr-src's container (node 1) into cr-dst's network namespace (node 2) with a
# stop-and-copy checkpoint, probing both pod IPs to measure the outage. Run from the host.
# P picks the minikube profile (default criu); PODS the pod file (default criu-pods.yaml), CN the
# container to move (default guest), KIND the probe (guest or xonotic) and QKIND the before/after
# query (default KIND; xonotic-status shows the match).
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-criu} N1=${P:-criu} N2=${P:-criu}-m02 PODS=${PODS:-criu-pods.yaml}
CN=${CN:-guest} KIND=${KIND:-guest}; QKIND=${QKIND:-$KIND}
kubectl() { command kubectl --context "$P" "$@"; }
on() { local n=$1; shift; minikube -p "$P" ssh -n "$n" -- "sudo $*"; }
K=/home/docker/cr.sh
for n in $N1 $N2; do
  minikube -p "$P" cp cr.sh "$n:$K" >/dev/null
  minikube -p "$P" cp probe.py "$n:/home/docker/probe.py" >/dev/null
  on $n mkdir -p /tmp/cr
done
N2IP=$(kubectl get node "$N2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')

on $N2 runc --root /run/crmig delete -f migrated >/dev/null 2>&1 || true
kubectl delete -f "$PODS" --ignore-not-found --wait=true --timeout=120s >/dev/null
kubectl apply -f "$PODS" >/dev/null
kubectl wait pod cr-src cr-dst --for=condition=Ready --timeout=180s >/dev/null
SIP=$(kubectl get pod cr-src -o jsonpath='{.status.podIP}')
DIP=$(kubectl get pod cr-dst -o jsonpath='{.status.podIP}')
q() {   # retried: Xonotic rate-limits getstatus
  local r; for _ in 1 2 3; do r=$(on $N1 bash $K query - "$1" "${2:-$QKIND}" | tr -d '\r'); [ -n "$r" ] && break; sleep 0.6; done
  echo "$r"
}
for _ in $(seq 120); do [ -n "$(q $SIP $KIND)" ] && break; sleep 1; done   # e.g. Xonotic loading a map
sleep "${SETTLE:-0}"
echo "before, at src $SIP: $(q $SIP)"

# PRE=<n>: pre-copy with n pre-dumps (CRIU page server on node 2), instead of stop-and-copy.
# LAZY=1: post-copy (CRIU lazy pages), after PRE pre-dumps (0 for pure post-copy).
PRE=${PRE:-0} LAZY=${LAZY:-0}
N1IP=$(kubectl get node "$N1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
if [ "$LAZY" = 1 ]; then
  on $N2 "bash -c '(setsid nohup bash $K lazyrecv $PRE cr-dst $N1IP 6300 >/tmp/cr/recv.out 2>&1 </dev/null &); sleep 0.5'"
elif [ "$PRE" -gt 0 ]; then
  on $N2 "bash -c '(setsid nohup bash $K pagesrv $PRE cr-dst 6300 >/tmp/cr/recv.out 2>&1 </dev/null &); sleep 0.5'"
else
  on $N2 "bash -c '(setsid nohup bash $K recv 6200 cr-dst >/tmp/cr/recv.out 2>&1 </dev/null &); sleep 0.5'"
fi
for p in src:$SIP dst:$DIP; do
  on $N1 "bash -c '(setsid nohup bash $K probe ${p%%:*} ${p#*:} $KIND >/dev/null 2>&1 </dev/null &)'"
done
sleep 2
T0=$(on $N1 date +%T.%3N | tr -d '\r')
if [ "$LAZY" = 1 ]; then
  on $N1 bash $K lazydump "$CN" "$N2IP" "$PRE" "$N1IP" 6300
elif [ "$PRE" -gt 0 ]; then
  on $N1 bash $K predump "$CN" "$N2IP" "$PRE" 6300
else
  on $N1 bash $K dump "$CN" "$N2IP" 6200
fi
sleep 3
on $N2 cat /tmp/cr/recv.out
on $N1 bash $K probe-stop src
on $N1 bash $K probe-stop dst
echo "after, at dst $DIP: $(q $DIP)"
on $N1 bash $K outage - "$T0"
kubectl get pod cr-src cr-dst -o wide
