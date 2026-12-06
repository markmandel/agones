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

# Migrate a Xonotic GameServer's game container (xonotic-gameserver.yaml, node 1) into a copy of
# its pod on node 2 (runc-mig runtime, SDK sidecar included), with CRIU lazy pages. The game's
# connection to the old sidecar is restored closed (/etc/criu/runc.conf tcp-close) and its
# wrapper reconnects to the new pod's sidecar. Needs Agones. Run from the host.
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-criu} N1=${P:-criu} N2=${P:-criu}-m02 GS=xonotic-rx DST=xonotic-rx-dst
kubectl() { command kubectl --context "$P" "$@"; }
on() { local n=$1; shift; minikube -p "$P" ssh -n "$n" -- "sudo $*"; }
ts() { date +%T.%3N; }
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

kubectl delete gs $GS --ignore-not-found --wait=true --timeout=120s >/dev/null
kubectl delete pod $DST --ignore-not-found --wait=true --timeout=120s >/dev/null
on $N2 truncate -s0 /run/runc-mig/runc-mig.log 2>/dev/null || true
kubectl apply -f xonotic-gameserver.yaml >/dev/null
for _ in $(seq 120); do
  [ "$(kubectl get gs $GS -o jsonpath='{.status.state}')" = Ready ] && break; sleep 1
done
echo "$(ts) gs: $(kubectl get gs $GS -o jsonpath='{.status.state} {.status.address}:{.status.ports[0].port} {.status.nodeName}')"
SIP=$(kubectl get pod $GS -o jsonpath='{.status.podIP}')
for _ in $(seq 120); do [ -n "$(q $SIP xonotic)" ] && break; sleep 1; done
sleep "${SETTLE:-10}"
echo "src $SIP: $(scores $SIP)"

# The destination: the GameServer's pod spec (sidecar and all) on node 2, in runc-mig, receiving
# the game container. Not labelled or owned, so Agones ignores it.
kubectl get pod $GS -o json | jq --arg dst $DST --arg node $N2 '
  {apiVersion, kind,
   metadata: {name: $dst, namespace: .metadata.namespace,
              annotations: {"migrate.agones.dev/receive": "xonotic=6400"}},
   spec: (.spec | del(.nodeSelector) | .nodeName = $node | .runtimeClassName = "runc-mig")}' |
  kubectl apply -f - >/dev/null
for _ in $(seq 120); do
  on $N2 grep -q waiting.for.a.migration /run/runc-mig/runc-mig.log 2>/dev/null && break; sleep 1
done
D=$(on $N2 crictl pods --name $DST -q --no-trunc | tr -d '\r')
DIP=$(on $N2 crictl inspectp "$D" | jq -r .status.network.ip | tr -d '\r')
echo "$(ts) $DST waiting to receive, pod IP $DIP"

for p in src:$SIP dst:$DIP; do
  on $N1 "bash -c '(setsid nohup bash $K probe ${p%%:*} ${p#*:} xonotic >/dev/null 2>&1 </dev/null &)'"
done
sleep 2
T0=$(on $N1 date +%T.%3N | tr -d '\r')
on $N1 bash $K lazysend xonotic "$N2IP" 6400 "$N1IP"
kubectl wait pod/$DST --for=condition=Ready --timeout=60s >/dev/null || echo "$DST not Ready"
sleep 3
on $N1 bash $K probe-stop src
on $N1 bash $K probe-stop dst
on $N1 bash $K outage - "$T0"
on $N2 tail -n 3 /run/runc-mig/runc-mig.log
echo "dst $DIP: $(scores $DIP)"

sleep "${WATCH:-20}"
echo "--- after ${WATCH:-20}s"
kubectl get pod $GS $DST -o wide
kubectl get pod $DST -o jsonpath='{range .status.initContainerStatuses[*]}{.name}{" ready="}{.ready}{" restarts="}{.restartCount}{"\n"}{end}{range .status.containerStatuses[*]}{.name}{" ready="}{.ready}{" restarts="}{.restartCount}{"\n"}{end}'
echo "game wrapper (dst):"; kubectl logs $DST -c xonotic | grep -i '\[wrapper\]' | tail -n 4
echo "dst sidecar health pings: $(kubectl logs $DST -c agones-gameserver-sidecar | grep -ci 'health ping')"
kubectl logs $DST -c agones-gameserver-sidecar | grep -i 'health ping' | tail -n 2 | cut -c1-200
kubectl get gs $GS
echo "dst $DIP: $(scores $DIP)"
