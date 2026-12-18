---
title: "Quickstart: Allocate a Game Server with a Wasm Plugin"
linkTitle: "Allocate with a Wasm Plugin"
date: 2026-12-17
weight: 60
description: >
  This guide covers how you can run a Wasm plugin as part of a GameServerAllocation, to allocate a single
  session on a multi-session game server.
---

{{< alpha title="Wasm Allocation" gate="WasmAllocation" >}}

A `GameServerAllocation` can change a `GameServer` as it is allocated, by applying labels and annotations, or
changing its Counters and Lists. Sometimes the change you need depends on the `GameServer` that was selected, and
is more complex than these allocation actions can express. This guide shows how you can extend Agones with a
WebAssembly (Wasm) plugin that runs custom logic against the selected `GameServer` as part of its allocation.

The example in this guide is a multi-session game server: each `GameServer` hosts up to three game sessions, and each
allocation should give the caller one free session, and tell it which one it got. A Wasm plugin picks the session,
and records it on the `GameServer` in the same update that allocates it, so two allocations can never be given the
same session.

Agones uses the [Extism](https://extism.org/) WebAssembly plugin framework to load and execute Wasm modules. The
module runs directly in the Agones allocation process, so there is no separate service to deploy, and it is
sandboxed, with no network or file system access.

## Prerequisites

- Agones installed with the `WasmAllocation` feature gate enabled. For example, when installing with Helm, add
  `--set agones.featureGates="WasmAllocation=true"`. See [Feature Gates]({{< relref "../Guides/feature-stages.md#feature-gates" >}})
  for more details.
- You have completed the instructions to [Create a Game Server Fleet]({{< relref "./create-fleet.md" >}}).
- Some familiarity with [Counters and Lists]({{< relref "../Guides/counters-and-lists.md" >}}) is useful, as the
  example uses a List to track the free sessions on each `GameServer`.

## Objectives

- Deploy a Fleet of multi-session game servers
- Allocate a single session with a `GameServerAllocation` that runs a Wasm plugin
- See sessions packed onto the same `GameServer`, and a session made available again when it ends
- Verify the Wasm module with a hash
- Learn how to write your own allocation plugin

## Step 1: Deploy a Multi-Session Fleet

Each `GameServer` in this Fleet has one port for each of its three sessions, named after the session, and a
`freeSessions` List that holds the sessions that are not in use:

```bash
kubectl apply -f - <<EOF
apiVersion: agones.dev/v1
kind: Fleet
metadata:
  name: simple-game-server
spec:
  replicas: 2
  template:
    spec:
      # One port per session. The port name matches the session name in the freeSessions List.
      ports:
        - name: session-1
          containerPort: 7654
        - name: session-2
          containerPort: 7655
        - name: session-3
          containerPort: 7656
      lists:
        # Sessions that are free to be allocated.
        freeSessions:
          capacity: 3
          values:
            - session-1
            - session-2
            - session-3
      template:
        spec:
          containers:
            - name: simple-game-server
              image: us-docker.pkg.dev/agones-images/examples/simple-game-server:0.47
              resources:
                requests:
                  memory: 64Mi
                  cpu: 20m
                limits:
                  memory: 64Mi
                  cpu: 20m
EOF
```

```
fleet.agones.dev/simple-game-server created
```

Wait for the `GameServers` to be `Ready`, which takes a few seconds:

```bash
kubectl get gs
```

```
NAME                             STATE   ADDRESS        PORT   NODE     AGE
simple-game-server-w96lf-9st4k   Ready   192.168.49.2   7902   agones   13s
simple-game-server-w96lf-lsvl9   Ready   192.168.49.2   7753   agones   13s
```

{{% alert title="Note" color="info" %}}
The `simple-game-server` only listens on its first port, so in this guide only `session-1` can actually be connected
to. A real multi-session game server would run each session on its own port.
{{% /alert %}}

## Step 2: Allocate a Session with a Wasm Plugin

Save the following `GameServerAllocation` as `gameserverallocation.yaml`:

```bash
cat > gameserverallocation.yaml <<EOF
apiVersion: allocation.agones.dev/v1
kind: GameServerAllocation
spec:
  scheduling: Packed
  priorities:
    - type: List
      key: freeSessions
      order: Descending
  selectors:
    # First look for an already Allocated GameServer that still has at least one free session.
    - gameServerState: Allocated
      matchLabels:
        agones.dev/fleet: simple-game-server
      lists:
        freeSessions:
          maxAvailable: 2
    # Otherwise, allocate a Ready GameServer, which has all of its sessions free.
    - gameServerState: Ready
      matchLabels:
        agones.dev/fleet: simple-game-server
  wasm:
    # The exported function to call in the Wasm module, defaults to 'allocate'
    function: allocate
    # Config values to pass to the Wasm module
    config:
      list: freeSessions
    from:
      url:
        url: "https://github.com/agones-dev/agones/raw/refs/heads/main/examples/allocation-wasm/plugin.wasm"
EOF
```

Then create it:

```bash
kubectl create -f gameserverallocation.yaml -o yaml
```

The first allocation that uses a Wasm module takes a few seconds, while Agones downloads and compiles it. After that,
the module is cached. The `status` of the result looks similar to this:

```yaml
status:
  address: 192.168.49.2
  addresses:
  - address: 192.168.49.2
    type: InternalIP
  - address: agones
    type: Hostname
  - address: 10.244.0.46
    type: PodIP
  gameServerName: simple-game-server-w96lf-9st4k
  lists:
    freeSessions:
      capacity: 3
      values:
      - session-2
      - session-3
  metadata:
    annotations:
      agones.dev/last-allocated: "2026-12-18T03:31:26.866967477Z"
      agones.dev/sdk-version: 1.63.0
      session: session-1
    labels:
      agones.dev/fleet: simple-game-server
      agones.dev/gameserverset: simple-game-server-w96lf
  nodeName: agones
  ports:
  - name: session-1
    port: 7902
  - name: session-2
    port: 7566
  - name: session-3
    port: 7338
  source: local
  state: Allocated
```

The plugin took `session-1` out of the `freeSessions` List, and stored it in the `session` annotation. Since the
`GameServer` annotations are returned in the allocation `status`, the caller knows it was given `session-1`, and can
connect to the port with the same name.

### Understanding the Wasm Configuration

- **function**: The name of the exported function in the Wasm module to call. Defaults to `allocate`.
- **config**: Key-value pairs that are passed to the Wasm module. This plugin reads `list`, the List to take a session
  from, and an optional `annotation` to store the session in, which defaults to `session`.
- **from.url.url**: A URL to download the Wasm module from.

Alternatively, you can reference a Wasm module served by a Kubernetes Service:

```yaml
from:
  url:
    service:
      namespace: default
      name: wasm-server
      path: /plugin.wasm
      port: 80
```

The plugin is run against the `GameServer` that the `selectors` and `priorities` chose, after any `metadata`,
`counters` and `lists` actions in the `GameServerAllocation` have been applied to it.

The `selectors` and `priorities` pack sessions onto as few `GameServers` as possible. The available capacity of a List
is its `capacity` minus the number of values in it. Since `freeSessions` holds the free sessions, its available
capacity is the number of sessions in use:

- `maxAvailable: 2` on the first selector matches `Allocated` `GameServers` with at most two sessions in use, which
  means at least one is still free.
- `order: Descending` prefers the `GameServers` with the most sessions in use.

## Step 3: Allocate More Sessions

Allocate three more sessions, and print the `GameServer`, the session, and the free sessions that are left:

```bash
for i in 1 2 3; do
  kubectl create -f gameserverallocation.yaml \
    -o jsonpath='{.status.gameServerName} {.status.metadata.annotations.session} {.status.lists.freeSessions.values}{"\n"}'
done
```

```
simple-game-server-w96lf-9st4k session-2 ["session-3"]
simple-game-server-w96lf-9st4k session-3 []
simple-game-server-w96lf-lsvl9 session-1 ["session-2","session-3"]
```

The first `GameServer` was given out until all three of its sessions were in use, and only then was the next
`GameServer` allocated.

## Step 4: Free a Session

When a session ends, the game server adds it back to the List through the Agones SDK, which makes it available to be
allocated again. The `simple-game-server` can do this for us, with its `APPEND_LIST_VALUE` command. End `session-2`
on the first `GameServer`, which has all three of its sessions in use:

```bash
# The GameServer whose last allocated session was session-3, so all of its sessions are in use
GAMESERVER_NAME=$(kubectl get gs -o jsonpath='{.items[?(@.metadata.annotations.session=="session-3")].metadata.name}')
IP=$(kubectl get gs ${GAMESERVER_NAME} -o jsonpath='{.status.address}')
PORT=$(kubectl get gs ${GAMESERVER_NAME} -o jsonpath='{.status.ports[?(@.name=="session-1")].port}')
echo "APPEND_LIST_VALUE freeSessions session-2" | nc -u -w 1 ${IP} ${PORT}
```

```
SUCCESS
```

Allocate again:

```bash
kubectl create -f gameserverallocation.yaml \
  -o jsonpath='{.status.gameServerName} {.status.metadata.annotations.session} {.status.lists.freeSessions.values}{"\n"}'
```

```
simple-game-server-w96lf-9st4k session-2 []
```

`session-2` on the first `GameServer` is allocated again, as that `GameServer` has the most sessions in use.

## Optional: Hash Verification

You can specify the SHA256 hash of the Wasm module, so that Agones only runs the module you expect. If the module
that is downloaded does not match, the allocation fails.

Get the hash of the module:

```bash
curl -sL https://github.com/agones-dev/agones/raw/refs/heads/main/examples/allocation-wasm/plugin.wasm | sha256sum
```

The output is the hash, followed by `-`. The hash changes whenever the example plugin is rebuilt:

```
0cbd0dfef0f524f5d0125fca155d60b7b0977286484c649101417cdb2db725d2  -
```

On macOS, use `shasum -a 256` instead of `sha256sum`.

Add the hash to the `wasm` section of `gameserverallocation.yaml`, quoted, so it is always read as a string:

```yaml
  wasm:
    function: allocate
    config:
      list: freeSessions
    from:
      url:
        url: "https://github.com/agones-dev/agones/raw/refs/heads/main/examples/allocation-wasm/plugin.wasm"
    hash: '<sha256 hash of the module>'
```

And allocate again:

```bash
kubectl create -f gameserverallocation.yaml \
  -o jsonpath='{.status.gameServerName} {.status.metadata.annotations.session} {.status.lists.freeSessions.values}{"\n"}'
```

```
simple-game-server-w96lf-lsvl9 session-2 ["session-3"]
```

If you change a character of the hash, the allocation fails with a `hash mismatch` error instead.

Setting a `hash` also lets you roll out a new version of a module at the same URL: Agones caches compiled modules by
where they come from and their hash, so changing the `hash` makes it load the module again.

## Step 5: Cleanup

You can delete the Fleet with the following command, which also deletes its `GameServers`:

```bash
kubectl delete fleet simple-game-server
```

```
fleet.agones.dev "simple-game-server" deleted from default namespace
```

## Creating Your Own Wasm Allocation Plugin

To create your own allocation plugin, you need to:

1. **Write a function** in a language that compiles to WebAssembly and has an
   [Extism PDK](https://extism.org/docs/concepts/pdk), such as Go or Rust.
2. **Export the function**. It is passed the selected `GameServer` as JSON, and must return the `GameServer` as JSON,
   with any changes that should be made to it as part of the allocation. Return `0` for success. Any other return
   code, or an error, fails the allocation.
3. **Compile it to Wasm**, and make the `.wasm` file available at a URL, or from a Kubernetes Service.
4. **Configure the `GameServerAllocation`** to reference your Wasm module.

A few things to be aware of when writing a plugin:

- The `GameServer` that is returned replaces the `GameServer`. Return everything that was passed in, not only the
  fields that were changed.
- The `GameServer` is always `Allocated`, and its name, namespace, uid and other identifying metadata cannot be changed.
  Changes to these are ignored.
- If the plugin fails, the allocation fails, and the `GameServer` is not changed. The allocation is not retried on
  another `GameServer`.
- Each call to the plugin has 5 seconds to complete.
- Store anything the caller needs to know in the `GameServer` labels or annotations, as these are returned from the
  allocation.

The plugin in this guide is written in Go, with the Extism Go PDK. See the
{{< ghlink href="examples/allocation-wasm/" >}}allocation-wasm example{{< /ghlink >}} for its source, and how to
build and test it locally, and the
[GameServerAllocation Reference]({{< ref "/docs/Reference/gameserverallocation.md#wasm-allocation" >}}) for all of
the Wasm configuration options.

Wasm plugins can also be used when allocating through the
[Allocator Service]({{< relref "../Advanced/allocator-service.md" >}}).

{{% alert title="Security" color="warning" %}}
When the `WasmAllocation` feature gate is enabled, anyone who can allocate a `GameServer` can choose which Wasm module
runs in the Agones allocation process, and where Agones downloads it from. Only give access to allocation to trusted
services. See [Security Considerations]({{< ref "/docs/Reference/gameserverallocation.md#security-considerations" >}})
for more details.
{{% /alert %}}

## Troubleshooting Guide

If a Wasm plugin fails, the allocation fails with an error, and the `GameServer` is not changed. The error is
returned to the caller, and is also logged by Agones. For a `GameServerAllocation`, check the logs of all of the
`agones-extensions` pods:

```bash
kubectl logs -n agones-system -l agones.dev/role=extensions --tail=-1 | grep "Wasm plugin"
```

For the [Allocator Service]({{< relref "../Advanced/allocator-service.md" >}}), check the `agones-allocator` pods
instead, with `-l multicluster.agones.dev/role=allocator`.

### Common Error Messages

**Feature gate not enabled:**
```
The GameServerAllocation "" is invalid: spec.wasm: Forbidden: feature WasmAllocation must be enabled
```
The `WasmAllocation` feature gate is not enabled. See the [Prerequisites](#prerequisites).

**Function not found:**
```
Error from server (InternalError): error when creating "gameserverallocation.yaml": an error on the server ("agones.dev/agones/pkg/gameserverallocations.Allocator: agones.dev/agones/pkg/gameserverallocations: could not apply the Wasm plugin to the selected GameServer: agones.dev/agones/pkg/util/wasm.Cache: wasm function \"allocateSession\" does not exist") has prevented the request from succeeding (post gameserverallocations.allocation.agones.dev)
```
The `function` specified in the configuration is not exported by the Wasm module. Check that it matches an exported
function in your Wasm module.

**Hash verification failed:**
```
Error from server (InternalError): error when creating "gameserverallocation.yaml": an error on the server ("agones.dev/agones/pkg/gameserverallocations.Allocator: agones.dev/agones/pkg/gameserverallocations: could not apply the Wasm plugin to the selected GameServer: agones.dev/agones/pkg/util/wasm.Cache: failed to compile wasm module from https://github.com/agones-dev/agones/raw/refs/heads/main/examples/allocation-wasm/plugin.wasm: hash mismatch for module 'main'") has prevented the request from succeeding (post gameserverallocations.allocation.agones.dev)
```
The SHA256 hash of the downloaded Wasm module does not match the `hash` in the configuration. Check that you are
using the correct hash for your Wasm module.

**Failed to download the Wasm module:**
```
Error from server (InternalError): error when creating "gameserverallocation.yaml": an error on the server ("agones.dev/agones/pkg/gameserverallocations.Allocator: agones.dev/agones/pkg/gameserverallocations: could not apply the Wasm plugin to the selected GameServer: agones.dev/agones/pkg/util/wasm.Cache: bad status code 404 fetching wasm module from https://github.com/agones-dev/agones/raw/refs/heads/main/examples/allocation-wasm/pluginZZZ.wasm") has prevented the request from succeeding (post gameserverallocations.allocation.agones.dev)
```
Agones cannot download the Wasm module from the URL in the configuration. Check that the URL is reachable from inside
the cluster, and that any Service it uses is running.

## Next Steps

For all of the Wasm allocation configuration options, see the
[GameServerAllocation Specification]({{< ref "/docs/Reference/gameserverallocation.md#wasm-allocation" >}}).

Read [Counters and Lists]({{< relref "../Guides/counters-and-lists.md" >}}) for more on tracking capacity on your
`GameServers`, and the [Allocator Service]({{< relref "../Advanced/allocator-service.md" >}}) to allocate from
outside the cluster.

If you want to use your own GameServer container make sure you have properly integrated the
[Agones SDK]({{< relref "../Guides/Client SDKs/_index.md" >}}).
