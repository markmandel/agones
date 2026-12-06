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

# Install the runc-mig wrapper (/home/docker/runc-mig) as containerd runtime handler runc-mig: the
# runc shim with runc-mig as its runtime binary, passing migrate.agones.dev/* pod annotations
# through. Run as root on a minikube (containerd config version 2) node, after CRIU is installed.
# TCP=close restores TCP connections closed instead of established.
set -euo pipefail
# CRIU options runc uses for every checkpoint and restore. No network lock: the nodes have no
# iptables-restore.
mkdir -p /etc/criu
{ echo tcp-established; [ "${TCP:-established}" = close ] && echo tcp-close; echo network-lock skip; } >/etc/criu/runc.conf
install -m 0755 /home/docker/runc-mig /usr/local/bin/.runc-mig.new
mv /usr/local/bin/.runc-mig.new /usr/local/bin/runc-mig
mkdir -p /etc/containerd/conf.d
cat >/tmp/runc-mig.toml <<'TOML'
version = 2
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc-mig]
  runtime_type = "io.containerd.runc.v2"
  pod_annotations = ["migrate.agones.dev/*"]
  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc-mig.options]
    BinaryName = "/usr/local/bin/runc-mig"
    SystemdCgroup = true
TOML
RESTART=
if ! cmp -s /tmp/runc-mig.toml /etc/containerd/conf.d/runc-mig.toml; then
  mv /tmp/runc-mig.toml /etc/containerd/conf.d/runc-mig.toml
  RESTART=1
fi
if ! grep -q '^imports' /etc/containerd/config.toml; then
  sed -i 's|^version = 2$|version = 2\nimports = ["/etc/containerd/conf.d/runc-mig.toml"]|' /etc/containerd/config.toml
  RESTART=1
fi
if [ -n "$RESTART" ]; then systemctl restart containerd && echo "containerd restarted"; fi
containerd config dump 2>/dev/null | grep -q 'runtimes.runc-mig\]' ||
  { echo "runc-mig not loaded by containerd"; exit 1; }
echo "runc-mig installed"
