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

# Build and install CRIU from source on a minikube (Debian) node. Run as root on the node.
# Usage: install-criu-node.sh [version]
set -euo pipefail
V=${1:-4.3.1}
if command -v criu >/dev/null && criu --version | grep -q "Version: $V"; then
  criu --version | head -1; exit 0
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq build-essential pkg-config curl python3 python3-protobuf iptables \
  libprotobuf-dev libprotobuf-c-dev protobuf-c-compiler protobuf-compiler \
  libnl-3-dev libnet1-dev libcap-dev libbsd-dev libgnutls28-dev uuid-dev libdrm-dev iproute2 >/dev/null
mkdir -p /opt/criu-src && cd /opt/criu-src
curl -fsSL "https://github.com/checkpoint-restore/criu/archive/refs/tags/v$V.tar.gz" | tar xz
cd "criu-$V"
make -j"$(nproc)" criu >/dev/null
install -m 0755 criu/criu /usr/local/sbin/criu
criu --version | head -1
criu check && echo "criu check: ok"
