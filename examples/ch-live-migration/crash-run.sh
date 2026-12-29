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

# The source VMM dies in the middle of a send: that's a crash, not a migration, so the container's
# exit has to be reported (kubelet restarts it) rather than held as if the VM had moved away.
# P and RC as in receive-run.sh.
set -euo pipefail
cd "$(dirname "$0")"
P=${P:-mig-docker} N1=${P:-mig-docker} N2=${P:-mig-docker}-m02
kubectl() { command kubectl --context "$P" "$@"; }
K=/home/docker/kmig.sh
on() { local n=$1; shift; minikube -p $P ssh -n "$n" -- "sudo $*"; }
N2IP=$(kubectl get node "$N2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
kubectl delete pod mig-crash --ignore-not-found --wait=true --timeout=60s >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: mig-crash}
spec:
  runtimeClassName: ${RC:-kata-clh-rs-mig}
  nodeName: $N1
  containers: [{name: guest, image: "ch-mig-guest:0.1", imagePullPolicy: Never}]
YAML
kubectl wait pod/mig-crash --for=condition=Ready --timeout=60s >/dev/null
for n in $N1 $N2; do on $n mkdir -p /tmp/mig; minikube -p $P cp kmig.sh "$n:$K" >/dev/null; done
S=$(on $N1 crictl pods --name mig-crash --state ready -q --no-trunc | tr -d '\r')
on $N2 "bash -c '(setsid nohup timeout 40 socat TCP-LISTEN:6008,reuseaddr,fork SYSTEM:\"sleep 40\" >/dev/null 2>&1 </dev/null &)'"
(echo "send: $(on $N1 bash $K migrate-out "$S" $N2IP 6008 | tr -d '\r')") &
sleep 3
on $N1 "pkill -9 -f 'cloud-hypervisor-mig .*$S'" && echo "killed the source VMM mid-send"
wait
for _ in $(seq 30); do
  R=$(kubectl get pod mig-crash -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ "$R" -gt 0 ] && kubectl wait pod/mig-crash --for=condition=Ready --timeout=40s >/dev/null && break
  sleep 1
done
kubectl get pod mig-crash
[ "$R" -gt 0 ] && echo "OK: the crash was reported and the pod restarted" || { echo "FAIL: the crash was hidden"; exit 1; }
kubectl delete pod mig-crash --wait=true --timeout=60s >/dev/null
