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

# Build the Kata shim from a kata-containers checkout (and cloud-hypervisor from a CH checkout)
# and install them on every node of the `migration` minikube profile as a separate
# `kata-clh-mig` runtime class, leaving the stock `kata-clh` class untouched as a control. Run
# from the host. Re-run after changes (only new pods pick up new binaries).
# Usage: [P=<minikube profile>] [RS=<runtime-rs checkout>] install-mig-shim.sh [kata-containers dir] [cloud-hypervisor dir]
#   RS also installs the runtime-rs (Rust) migration shim as kata-clh-rs-mig, from
#   <RS>/target/x86_64-unknown-linux-musl/release/containerd-shim-kata-v2 (build it first).
#   GO=0 (with RS) skips the Go shim and its kata-clh-mig class: runtime-rs is where this is heading.
#   P defaults to migration (kvm2); mig-docker is the docker-driver profile (host kernel).
#   defaults ~/workspace/kata-containers and ~/workspace/cloud-hypervisor (skipped if missing).
#   CH >= v55 needs host kernel 6.8; on minikube (6.6) check out the CH fork's v55-kernel-6.6 branch.
set -euo pipefail
KATA=${1:-$HOME/workspace/kata-containers}
CHDIR=${2:-$HOME/workspace/cloud-hypervisor}
P=${P:-migration}
K="kubectl --context $P"

GO=${GO:-1}
if [ "$GO" = 1 ]; then
  make -C "$KATA/src/runtime" containerd-shim-v2 >/dev/null
  "$KATA/src/runtime/containerd-shim-kata-v2" --version
fi
CHBIN=
if [ -d "$CHDIR" ]; then
  # Static glibc build: the nodes run Buildroot, and a musl build needs musl-gcc for zstd-sys.
  (cd "$CHDIR" && RUSTFLAGS="-C target-feature=+crt-static" cargo build -q --release \
    --target x86_64-unknown-linux-gnu -p cloud-hypervisor --bin cloud-hypervisor)
  CHBIN=$CHDIR/target/x86_64-unknown-linux-gnu/release/cloud-hypervisor
  "$CHBIN" --version
fi

for node in $($K get nodes -o jsonpath='{.items[*].metadata.name}'); do
  echo "== $node"
  [ "$GO" = 1 ] && minikube -p $P cp "$KATA/src/runtime/containerd-shim-kata-v2" "$node:/home/docker/containerd-shim-kata-mig-v2"
  [ -n "$CHBIN" ] && minikube -p $P cp "$CHBIN" "$node:/home/docker/cloud-hypervisor-mig"
  minikube -p $P cp "$(dirname "$0")/install-mig-shim-node.sh" "$node:/home/docker/install-mig-shim-node.sh"
  # Run a copied script: `minikube ssh` never closes stdin, so `bash -s` with a heredoc hangs.
  minikube -p $P ssh -n "$node" -- "sudo bash /home/docker/install-mig-shim-node.sh"
  if [ -n "${RS:-}" ]; then
    minikube -p $P cp "$RS/target/x86_64-unknown-linux-musl/release/containerd-shim-kata-v2" \
      "$node:/home/docker/containerd-shim-kata-rs-mig-v2"
    minikube -p $P cp "$(dirname "$0")/install-rs-mig-shim-node.sh" "$node:/home/docker/install-rs-mig-shim-node.sh"
    minikube -p $P ssh -n "$node" -- "sudo bash /home/docker/install-rs-mig-shim-node.sh"
  fi
done

if [ -n "${RS:-}" ]; then
  $K get runtimeclass kata-clh-rs-mig >/dev/null 2>&1 || $K get runtimeclass kata-clh-runtime-rs -o json |
    jq '.metadata = {name: "kata-clh-rs-mig"} | .handler = "kata-clh-rs-mig"' | $K apply -f -
fi

[ "$GO" = 1 ] || { $K get runtimeclass kata-clh-rs-mig; exit; }
$K get runtimeclass kata-clh-mig >/dev/null 2>&1 || $K get runtimeclass kata-clh -o json |
  jq '.metadata = {name: "kata-clh-mig"} | .handler = "kata-clh-mig"' | $K apply -f -
$K get runtimeclass kata-clh-mig
