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

# Node side of install-mig-shim.sh with RS=<runtime-rs checkout>: install the runtime-rs (Rust)
# migration shim as the kata-clh-rs-mig runtime class, next to kata-deploy's stock
# kata-clh-runtime-rs. Uses the CH binary install-mig-shim-node.sh installs (cloud-hypervisor-mig)
# when present. Run as root on the node.
set -e
DEF=/opt/kata/share/defaults/kata-containers/runtime-rs/runtimes
install -m 0755 /home/docker/containerd-shim-kata-rs-mig-v2 /opt/kata/bin/.containerd-shim-kata-rs-mig-v2.new
mv /opt/kata/bin/.containerd-shim-kata-rs-mig-v2.new /opt/kata/bin/containerd-shim-kata-rs-mig-v2
if [ ! -d $DEF/clh-rs-mig ]; then
  cp -a $DEF/clh-runtime-rs $DEF/clh-rs-mig
  mv $DEF/clh-rs-mig/configuration-clh-runtime-rs.toml $DEF/clh-rs-mig/configuration-clh-rs-mig.toml
  mkdir -p $DEF/clh-rs-mig/config.d
fi
C=$DEF/clh-rs-mig/config.d
printf '[agent.kata]\ndebug_console_enabled = true\n' >$C/90-debug-console.toml
# A receiving virtiofsd re-opens every inode the guest holds by its source path, and kubelet's
# per-pod atomic-writer dirs (..<timestamp>) don't exist here: fail those for the guest instead
# of aborting the migration.
cat >$C/85-migration.toml <<'TOML'
[hypervisor.clh]
kernel_params = "cgroup_no_v1=all systemd.unified_cgroup_hierarchy=1 sysctl.net.ipv4.conf.all.arp_notify=1 sysctl.net.ipv4.conf.default.arp_notify=1"
virtio_fs_extra_args = ["-o", "announce_submounts", "--migration-on-error=guest-error"]
TOML
if [ -f /opt/kata/bin/cloud-hypervisor-mig ]; then
  cat >$C/80-cloud-hypervisor.toml <<'TOML'
[hypervisor.clh]
path = "/opt/kata/bin/cloud-hypervisor-mig"
valid_hypervisor_paths = ["/opt/kata/bin/cloud-hypervisor", "/opt/kata/bin/cloud-hypervisor-mig"]
TOML
fi

mkdir -p /etc/containerd/conf.d
cat >/tmp/kata-clh-rs-mig.toml <<TOML
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.kata-clh-rs-mig]
runtime_type = "io.containerd.kata-clh-rs-mig.v2"
runtime_path = "/opt/kata/bin/containerd-shim-kata-rs-mig-v2"
privileged_without_host_devices = true
pod_annotations = ["io.katacontainers.*", "migrate.agones.dev/*"]
container_annotations = ["io.kubernetes.container.terminationMessage*"]
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.kata-clh-rs-mig.options]
ConfigPath = "$DEF/clh-rs-mig/configuration-clh-rs-mig.toml"
TOML
RESTART=
if ! cmp -s /tmp/kata-clh-rs-mig.toml /etc/containerd/conf.d/kata-clh-rs-mig.toml; then
  mv /tmp/kata-clh-rs-mig.toml /etc/containerd/conf.d/kata-clh-rs-mig.toml
  RESTART=1
fi
if ! grep -q 'conf.d/kata-clh-rs-mig.toml' /etc/containerd/config.toml; then
  sed -i 's|^imports = \[\(.*\)\]$|imports = [\1, "/etc/containerd/conf.d/kata-clh-rs-mig.toml"]|' \
    /etc/containerd/config.toml
  RESTART=1
fi
if [ -n "$RESTART" ]; then
  systemctl restart containerd
  echo "containerd restarted"
fi
containerd config dump 2>/dev/null | grep -q 'runtimes.kata-clh-rs-mig\]' ||
  { echo "kata-clh-rs-mig not loaded by containerd"; exit 1; }
/opt/kata/bin/containerd-shim-kata-rs-mig-v2 --version | head -1
