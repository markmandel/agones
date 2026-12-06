#!/usr/bin/env python3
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

"""probe.py <ip> <kind>: a UDP request every 20ms; prints "<HH:MM:SS.mmm> <reply>" per reply.

kind guest: the echo workload on 7777; xonotic: a Darkplaces ping on 26000 (reply "ack")."""
import select
import socket
import sys
import time

ip, kind = sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "guest"
port, payload = (26000, b"\xff\xff\xff\xffping") if kind == "xonotic" else (7777, b"ping")
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setblocking(False)
next_send = 0.0
while True:
    now = time.time()
    if now >= next_send:
        try:
            sock.sendto(payload, (ip, port))
        except OSError:
            pass  # e.g. ICMP unreachable reported on the socket
        next_send = now + 0.02
    if select.select([sock], [], [], max(0.0, next_send - time.time()))[0]:
        try:
            data = sock.recv(2048)
        except OSError:
            continue
        t = time.time()
        stamp = time.strftime("%H:%M:%S", time.localtime(t)) + ".%03d" % (int(t * 1000) % 1000)
        print(stamp, data.replace(b"\xff", b"").decode(errors="replace").splitlines()[0], flush=True)
