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

# Node-side helper for the CRIU migration spike. Run as root on a minikube (containerd + runc)
# node. The source is a container kubelet started; the restore is a standalone runc container
# (its own runc root, unknown to containerd) inside the destination pod's namespaces.
#   cr.sh dump <container-name> [port]       checkpoint, then stream the images to a recv
#   cr.sh recv [port] [dst-pod]              receive images into $W/img (run first, on node 2),
#                                            then restore into dst-pod if given
#   cr.sh prep <dst-pod-name>                set up the restore bundle from $W/img/config.json
#   cr.sh restore <dst-pod-name>             (prep, then) restore $W/img into the destination pod's netns
#   cr.sh pagesrv <n> <dst-pod> [port]       pre-copy: receive n pre-dumps + the final dump, restore
#   cr.sh predump <container-name> <dst-ip> <n> [port]   pre-copy send (run pagesrv first)
#   cr.sh lazyrecv <n> <dst-pod> <src-ip> [port]          post-copy receive + restore
#   cr.sh lazysend <container-name> <dst-ip> <dst-port> <src-ip> [lazy-port]   post-copy send to
#                                            a pod waiting in the runc-mig runtime
#   cr.sh lazydump <container-name> <dst-ip> <n> <src-ip> [port]   post-copy send (lazyrecv first)
#   cr.sh probe <name> <ip> [kind] / probe-stop <name> / outage - <start-time> / query - <ip> [kind]
set -euo pipefail
W=/tmp/cr
RUNC_K8S=/run/containerd/runc/k8s.io
RUNC_MIG=/run/crmig
TASKS=/run/containerd/io.containerd.runtime.v2.task/k8s.io
cmd=${1:-}; ARG=${2:-}
mkdir -p $W
ms() { date +%s%3N; }
# query <ip> <kind>: one UDP request. guest: the echo workload (port 7777); xonotic: a Darkplaces
# ping (port 26000, answered "ack"); xonotic-status: getstatus, with players and scores.
query() {
  case "${2:-guest}" in
  xonotic) printf '\377\377\377\377ping' | timeout 0.2 socat -T0.15 - UDP:$1:26000 2>/dev/null | tr -d '\377' || true ;;
  xonotic-status) printf '\377\377\377\377getstatus' | timeout 0.3 socat -T0.25 - UDP:$1:26000 2>/dev/null | tr '\377\n' ' |' || true ;;
  *) echo ping | timeout 0.2 socat -T0.15 - UDP:$1:7777 2>/dev/null || true ;;
  esac
}
pod_sandbox() { crictl pods --name "$1" --state ready -q --no-trunc | head -1; }

case "$cmd" in
pagesrv)
  # pagesrv <n> <dst-pod> [port]: pre-copy receive. A CRIU page server for each of n pre-dumps
  # and the final dump (pages land in $W/img/pre-<i> and $W/img/criu, each linked to its
  # parent), then the dumps' other images on port+1, then the restore.
  n=$ARG; port=${4:-6300}
  rm -rf $W/img $W/bundle.path && mkdir -p $W/img
  socat -u TCP-LISTEN:$((port + 2)),reuseaddr - >$W/img/config.json
  bash "$0" prep "$3" >$W/prep.out 2>&1 &
  prep=$!
  prev=
  for i in $(seq 0 "$n"); do
    d=pre-$i; [ "$i" = "$n" ] && d=criu
    mkdir -p $W/img/$d
    [ -n "$prev" ] && ln -s ../$prev $W/img/$d/parent
    criu page-server -D $W/img/$d --port "$port" -o $W/img/pagesrv-$i.log -v2
    prev=$d
  done
  wait $prep || { cat $W/prep.out; exit 1; }
  KEEP=1 bash "$0" recv $((port + 1)) "$3"
  ;;
recv)
  [ -n "${KEEP:-}" ] || rm -rf $W/img $W/bundle.path
  mkdir -p $W/img
  socat -u TCP-LISTEN:${2:-6200},reuseaddr - | tar -x -C $W/img
  echo "received $(du -sh $W/img | cut -f1)"
  # recv <port> <dst-pod-name>: restore as soon as the images are in.
  if [ -n "${3:-}" ]; then bash "$0" restore "$3"; fi
  ;;
dump)
  # dump <container-name> <dst-ip> [port]: stop-and-copy. The source container exits.
  C=$(crictl ps --name "$ARG" -q --no-trunc | head -1)
  [ -n "$C" ] || { echo "no running container $ARG"; exit 1; }
  rm -rf $W/out && mkdir -p $W/out/img
  B=$TASKS/$C
  cp $B/config.json $W/out/img/config.json
  # The container's writable layer (files it created), applied over the image on restore.
  upper=$(grep -o 'upperdir=[^,]*' <(grep " $B/rootfs " /proc/self/mountinfo) | cut -d= -f2)
  tar -cf $W/out/img/rootfs-diff.tar --numeric-owner -C "$upper" .
  t0=$(ms)
  runc --root $RUNC_K8S checkpoint --image-path $W/out/img/criu --work-path $W/out/work \
    --file-locks "$C"
  t1=$(ms)
  tar -cf - -C $W/out/img . | socat -u - TCP:$3:${4:-6200}
  t2=$(ms)
  echo "checkpoint $((t1 - t0))ms, transfer $((t2 - t1))ms, $(du -sh $W/out/img/criu | cut -f1) of images"
  ;;
prep)
  # prep <dst-pod-name>: everything the restore needs except the dump: rewrite the source's
  # config.json ($W/img/config.json) for the destination pod and mount the image as its rootfs.
  D=$(pod_sandbox "$ARG"); [ -n "$D" ] || { echo "no ready pod $ARG"; exit 1; }
  insp=$(crictl inspectp "$D")
  dpid=$(jq -r '.info.pid' <<<"$insp")
  duid=$(jq -r '.status.metadata.uid' <<<"$insp")
  cfg=$W/img/config.json
  suid=$(jq -r '.mounts[] | select(.destination=="/etc/hosts") | .source' $cfg | cut -d/ -f6)
  ssid=$(jq -r '.mounts[] | select(.destination=="/etc/hostname") | .source' $cfg | cut -d/ -f7)
  sa=$(ls -d /var/lib/kubelet/pods/$duid/volumes/kubernetes.io~projected/kube-api-access-* | head -1)
  runc --root $RUNC_MIG delete -f migrated >/dev/null 2>&1 || true
  for old in $W/bundle-*; do   # earlier runs' image mounts (ctr keys the snapshot by path)
    [ -d "$old" ] || continue
    umount -R "$old/rootfs" >/dev/null 2>&1 && ctr -n k8s.io snapshots rm "$old/rootfs" >/dev/null 2>&1 &&
      rm -rf "$old" || true
  done
  bundle=$W/bundle-$(date +%s%N)
  rm -rf $W/work && mkdir -p $bundle/rootfs
  # Image rootfs (the same image is on this node) plus the source's writable layer.
  img=$(jq -r '.annotations["io.kubernetes.cri.image-name"]' $cfg)
  case "$img" in */*/*) ;; */*) img=docker.io/$img ;; *) img=docker.io/library/$img ;; esac
  ctr -n k8s.io images mount --rw "$img" $bundle/rootfs >/dev/null
  term=/var/lib/kubelet/pods/$duid/containers/crmig-termination-log && mkdir -p "${term%/*}" && : >"$term"
  jq -M --arg root $bundle/rootfs --arg pid "$dpid" --arg suid "$suid" --arg duid "$duid" \
    --arg ssid "$ssid" --arg dsid "$D" --arg sa "$sa" --arg term "$term" '
    .root.path = $root
    | .linux.namespaces |= map(if .path then .path = "/proc/\($pid)/ns/" + (.path | split("/") | last) else . end)
    | .linux.cgroupsPath = "kubepods-besteffort-pod\($duid | gsub("-"; "_")).slice:crmig:migrated"
    | .mounts |= map(
        if .destination == "/dev/termination-log" then .source = $term
        elif .destination == "/var/run/secrets/kubernetes.io/serviceaccount" then .source = $sa
        elif .source then .source |= (gsub($suid; $duid) | gsub($ssid; $dsid))
        else . end)' $cfg >$bundle/config.json
  echo "$bundle" >$W/bundle.path
  ;;
restore)
  # restore <dst-pod-name>: prep (unless already done for this config), then restore.
  [ -f $W/bundle.path ] || bash "$0" prep "$ARG"
  bundle=$(cat $W/bundle.path); rm -f $W/bundle.path
  tar -xf $W/img/rootfs-diff.tar -C $bundle/rootfs
  t0=$(ms)
  runc --root $RUNC_MIG --systemd-cgroup restore -d --image-path $W/img/criu --work-path $W/work \
    --bundle $bundle --file-locks migrated </dev/null >$W/restore.out 2>&1 || {
    cat $W/restore.out; tail -n 30 $W/work/restore.log 2>/dev/null; exit 1; }
  t1=$(ms)
  echo "restore $((t1 - t0))ms"
  runc --root $RUNC_MIG state migrated | jq -Mc '{status, pid}'
  ;;
predump)
  # predump <container-name> <dst-ip> <n> [port]: pre-copy. n pre-dumps (the container keeps
  # running) streamed to the page server, then the final dump of what changed since; the source
  # container exits. Run pagesrv on the destination first.
  C=$(crictl ps --name "$ARG" -q --no-trunc | head -1)
  [ -n "$C" ] || { echo "no running container $ARG"; exit 1; }
  dst=$3; n=$4; port=${5:-6300}
  rm -rf $W/out && mkdir -p $W/out/img
  B=$TASKS/$C
  cp $B/config.json $W/out/img/config.json
  upper=$(grep -o 'upperdir=[^,]*' <(grep " $B/rootfs " /proc/self/mountinfo) | cut -d= -f2)
  socat -u FILE:$B/config.json TCP:$dst:$((port + 2))
  sleep 0.5   # the destination starts its first page server
  parent=()
  for i in $(seq 0 $((n - 1))); do
    t0=$(ms)
    runc --root $RUNC_K8S checkpoint --pre-dump --image-path $W/out/img/pre-$i \
      --work-path $W/out/work-$i --page-server "$dst:$port" "${parent[@]}" "$C"
    echo "pre-dump $i: $(($(ms) - t0))ms"
    parent=(--parent-path ../pre-$i)
    sleep 0.3   # the destination starts its next page server
  done
  tar -cf $W/out/img/rootfs-diff.tar --numeric-owner -C "$upper" .
  t0=$(ms)
  runc --root $RUNC_K8S checkpoint --image-path $W/out/img/criu --work-path $W/out/work \
    --page-server "$dst:$port" "${parent[@]}" --file-locks "$C"
  t1=$(ms)
  tar -cf - -C $W/out/img . | socat -u - TCP:$dst:$((port + 1))
  t2=$(ms)
  echo "final dump $((t1 - t0))ms (frozen), rest of the images $((t2 - t1))ms, $(du -sh $W/out/img | cut -f1) sent after the freeze"
  ;;
lazydump)
  # lazydump <container-name> <dst-ip> <n> <src-ip> [port]: post-copy. n pre-dumps to the
  # destination's page servers (as predump), then a final dump without memory: the container
  # stays frozen and serves its pages from <src-ip>:port+3 until the destination has them all,
  # then exits. Run lazyrecv on the destination first.
  C=$(crictl ps --name "$ARG" -q --no-trunc | head -1)
  [ -n "$C" ] || { echo "no running container $ARG"; exit 1; }
  dst=$3; n=$4; src=$5; port=${6:-6300}
  rm -rf $W/out && mkdir -p $W/out/img
  B=$TASKS/$C
  upper=$(grep -o 'upperdir=[^,]*' <(grep " $B/rootfs " /proc/self/mountinfo) | cut -d= -f2)
  socat -u FILE:$B/config.json TCP:$dst:$((port + 2))
  sleep 0.5
  parent=()
  for i in $(seq 0 $((n - 1))); do
    t0=$(ms)
    runc --root $RUNC_K8S checkpoint --pre-dump --image-path $W/out/img/pre-$i \
      --work-path $W/out/work-$i --page-server "$dst:$port" "${parent[@]}" "$C"
    echo "pre-dump $i: $(($(ms) - t0))ms"
    parent=(--parent-path ../pre-$i)
    sleep 0.3
  done
  tar -cf $W/out/img/rootfs-diff.tar --numeric-owner -C "$upper" .
  rm -f $W/out/status && mkfifo $W/out/status
  t0=$(ms)
  runc --root $RUNC_K8S checkpoint --lazy-pages --page-server "$src:$((port + 3))" --status-fd 3 \
    --image-path $W/out/img/criu --work-path $W/out/work "${parent[@]}" --file-locks "$C" \
    3>$W/out/status &
  dump=$!
  head -c1 $W/out/status >/dev/null   # CRIU: state dumped, page server up
  t1=$(ms)
  tar -cf - -C $W/out/img . | socat -u - TCP:$dst:$((port + 1))
  t2=$(ms)
  echo "lazy dump $((t1 - t0))ms (frozen), images $((t2 - t1))ms ($(du -sh $W/out/img | cut -f1))"
  wait $dump
  echo "source exited $(($(ms) - t2))ms later, once all pages were fetched"
  ;;
lazysend)
  # lazysend <container-name> <dst-ip> <dst-port> <src-ip> [lazy-port]: post-copy to a pod
  # waiting in runc-mig (migrate.agones.dev/receive). The container's state and writable layer
  # go to <dst-ip>:<dst-port>; it stays frozen, serving its memory on <src-ip>:<lazy-port>
  # until the destination has all of it, then exits.
  C=$(crictl ps --name "$ARG" -q --no-trunc | head -1)
  [ -n "$C" ] || { echo "no running container $ARG"; exit 1; }
  dst=$3; dport=$4; src=$5; lport=${6:-6303}
  rm -rf $W/out-$ARG && mkdir -p $W/out-$ARG/img
  B=$TASKS/$C
  upper=$(grep -o 'upperdir=[^,]*' <(grep " $B/rootfs " /proc/self/mountinfo) | cut -d= -f2)
  tar -cf $W/out-$ARG/img/rootfs-diff.tar --numeric-owner -C "$upper" .
  echo "$src:$lport" >$W/out-$ARG/img/source
  # The pod IP its established TCP connections are bound to, for the restore.
  crictl inspectp "$(crictl inspect "$C" | jq -r .info.sandboxID)" | jq -r .status.network.ip >$W/out-$ARG/img/source-ip
  rm -f $W/out-$ARG/status && mkfifo $W/out-$ARG/status
  t0=$(ms)
  runc --root $RUNC_K8S checkpoint --lazy-pages --page-server "$src:$lport" --status-fd 3 \
    --image-path $W/out-$ARG/img/criu --work-path $W/out-$ARG/work --file-locks "$C" 3>$W/out-$ARG/status &
  dump=$!
  # One byte once the state is dumped and the page server is up; EOF if the dump failed.
  if [ -z "$(head -c1 $W/out-$ARG/status | od -An -tx1)" ]; then
    wait $dump || true; echo "$ARG: dump failed, not sending"; exit 1
  fi
  t1=$(ms)
  # Retried: in a multi-container pod the destination creates (and starts waiting in) this
  # container only once the ones before it have started.
  tar -cf - -C $W/out-$ARG/img . | socat -u - TCP:$dst:$dport,retry=600,interval=0.05
  t2=$(ms)
  echo "$ARG: lazy dump $((t1 - t0))ms (frozen), state $((t2 - t1))ms ($(du -sh $W/out-$ARG/img | cut -f1))"
  wait $dump
  echo "$ARG: source exited $(($(ms) - t2))ms later, once all pages were fetched"
  ;;
lazyrecv)
  # lazyrecv <n> <dst-pod> <src-ip> [port]: receive n pre-dumps (page servers) and the lazy
  # dump's images, then restore with a lazy-pages daemon fetching the rest from the source.
  n=$ARG; pod=$3; src=$4; port=${5:-6300}
  rm -rf $W/img $W/bundle.path $W/lwork && mkdir -p $W/img $W/lwork
  socat -u TCP-LISTEN:$((port + 2)),reuseaddr - >$W/img/config.json
  bash "$0" prep "$pod" >$W/prep.out 2>&1 &
  prep=$!
  prev=
  for i in $(seq 0 $((n - 1))); do
    mkdir -p $W/img/pre-$i
    [ -n "$prev" ] && ln -s ../$prev $W/img/pre-$i/parent
    criu page-server -D $W/img/pre-$i --port "$port" -o $W/img/pagesrv-$i.log -v2
    prev=pre-$i
  done
  wait $prep || { cat $W/prep.out; exit 1; }
  socat -u TCP-LISTEN:$((port + 1)),reuseaddr - | tar -x -C $W/img
  t0=$(ms)
  criu lazy-pages --page-server --address "$src" --port $((port + 3)) -D $W/img/criu \
    -W $W/lwork -o lazy-pages.log -v4 &
  lazy=$!
  for _ in $(seq 200); do [ -S $W/lwork/lazy-pages.socket ] && break; sleep 0.01; done
  [ -S $W/lwork/lazy-pages.socket ] || { echo "lazy-pages daemon didn't start"; tail -n 20 $W/lwork/lazy-pages.log; exit 1; }
  bundle=$(cat $W/bundle.path); rm -f $W/bundle.path
  tar -xf $W/img/rootfs-diff.tar -C $bundle/rootfs
  runc --root $RUNC_MIG --systemd-cgroup restore -d --lazy-pages --image-path $W/img/criu \
    --work-path $W/lwork --bundle $bundle --file-locks migrated </dev/null >$W/restore.out 2>&1 || {
    cat $W/restore.out; tail -n 30 $W/lwork/restore.log; tail -n 20 $W/lwork/lazy-pages.log; exit 1; }
  t1=$(ms)
  echo "lazy restore $((t1 - t0))ms (running, memory still arriving)"
  wait $lazy
  echo "all pages in $(($(ms) - t1))ms later"
  ;;
probe)
  # probe <name> <ip> [kind]: probe.py (a request every 20ms) to $W/probe-<name>.log until
  # probe-stop <name>.
  python3 "$(dirname "$0")/probe.py" "$3" "${4:-guest}" >$W/probe-$ARG.log 2>&1 &
  echo $! >$W/probe-$ARG.pid
  ;;
query)
  # Through $(...): written straight to an ssh tty, timeout's backgrounded socat gets SIGTTOU.
  echo "$(query "$3" "${4:-guest}")" ;;
probe-stop)
  [ -f $W/probe-$ARG.pid ] && kill "$(cat $W/probe-$ARG.pid)" 2>/dev/null; rm -f $W/probe-$ARG.pid
  ;;
outage)
  awk -v t0="$3" '
    function sec(t,  a) { split(t, a, ":"); return a[1] * 3600 + a[2] * 60 + a[3] }
    FILENAME ~ /src/ && /boot=| ack$/ { last = $1 }
    FILENAME ~ /dst/ && /boot=| ack$/ && !first { first = $1; line = $0 }
    END {
      printf "start %s, last src reply %s, first dst reply %s\n", t0, last, first
      printf "outage: %.2fs (last src reply -> first dst reply), %.2fs from start\n", sec(first) - sec(last), sec(first) - sec(t0)
      print "first dst reply: " line
    }' $W/probe-src.log $W/probe-dst.log
  ;;
*)
  sed -n '17,24p' "$0"; exit 1 ;;
esac
