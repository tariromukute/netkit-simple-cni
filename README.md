# netkit-simple-cni

A small CNI plugin that attaches containers with
[netkit](https://lwn.net/Articles/949960/) devices and connects them without a
bridge. Each container gets a point-to-point netkit pair, a `/32` host route,
and a default route to a gateway address held on a dummy device. It is written
in bash, with a small eBPF datapath and no libbpf dependency.

Two datapaths for container-to-container traffic:

- **`"datapath": "host"`** (default): no BPF. The host routing table forwards
  between containers.
- **`"datapath": "bpf"`**: a BPF program on each pair looks the destination
  up in a map of local containers and redirects the packet straight to its
  device, bypassing host IP forwarding. With an `uplink` NIC, container ↔
  wire traffic takes the same shortcut in both directions.

Everything else (the gateway, the host, NAT'd internet traffic) takes the
host stack in both.

The bpf datapath is **extensible**: other BPF programs can be chained in front
of it per network, through a documented ABI and a second CNI plugin,
`netkit-ext`. See [Extensions](#extensions).

```
  container netns                  host
  ┌──────────────┐                 ┌──────────────────────────────────────┐
  │ eth0 (peer)  │═══ netkit ═════ │ nkXXXXXXXX (primary)                 │
  │ 10.60.0.5/16 │                 │   route 10.60.0.5/32 dev nkXXXXXXXX  │
  │ default via  │                 │ nkgw0 (dummy)  10.60.0.1/32          │
  │   10.60.0.1  │                 │ FORWARD accept + MASQUERADE          │
  └──────────────┘                 └──────────────────────────────────────┘
```

## Requirements

- Linux ≥ 6.7 with `CONFIG_NETKIT=y` (tested on 6.11)
- iproute2 ≥ 6.8 (`ip link add … type netkit`; tested on 6.10)
- `jq`, `iptables`, `nsenter`, `flock`
- the standard CNI plugins (for `host-local` IPAM)
- for `"datapath": "bpf"`: `bpftool` at run time, and `clang` plus a C compiler
  to build (`make install` does it). No libbpf-dev needed.
- a CNI runtime: containerd + nerdctl, CRI-O, Kubernetes (tested with k3s), …
  (plain Docker does not use CNI)

Check the kernel: `grep CONFIG_NETKIT /boot/config-$(uname -r)`.

## Install

```bash
sudo make install            # plugins, BPF datapath and extensions, default config
sudo make install-examples   # also the example networks below
```

| File | Installed to |
|---|---|
| `pkg/netkit-simple-cni` | `/opt/cni/bin/netkit-simple-cni` |
| `pkg/netkit-ext` | `/opt/cni/bin/netkit-ext`, the chained extension plugin |
| `pkg/netkit-simple-cni.conflist` | `/etc/cni/net.d/20-netkit-simple.conflist` (`netkit-network`, 10.60.0.0/16) |
| `build/*` (`make build`) | `/usr/local/lib/netkit-simple-cni/`: `nk_fwd.bpf.o` and its manifest, the extensions, `nk-load`, `nk-attach` |

Example networks (`make install-examples`):

| File | Network | Subnet |
|---|---|---|
| `examples/netkit-l2.conflist` | `netkit-l2-network`: netkit L2, host datapath | 10.61.0.0/16 |
| `examples/veth-routed.conflist` | `veth-routed-network`: veth, host datapath | 10.62.0.0/16 |
| `examples/netkit-bpf.conflist` | `netkit-bpf-network`: netkit L3, bpf | 10.63.0.0/16 |
| `examples/netkit-l2-bpf.conflist` | `netkit-l2-bpf-network`: netkit L2, bpf | 10.64.0.0/16 |
| `examples/veth-bpf.conflist` | `veth-bpf-network`: veth, bpf | 10.65.0.0/16 |
| `examples/veth-bpf-nopeer.conflist` | `veth-bpf-nopeer-network`: veth, bpf, `peerRedirect: false` | 10.66.0.0/16 |
| `examples/netkit-bpf-isolate.conflist` | `netkit-bpf-isolate-network`: netkit L3, bpf, with the `nk_isolate` extension | 10.67.0.0/16 |

The veth networks are comparison arms: the same topology and datapath on a
veth pair, to measure what netkit itself contributes.

## Use

```bash
sudo nerdctl run -d --name web --net netkit-network nginx:alpine
sudo nerdctl run -d --name db  --net netkit-network --ip 10.60.0.100 redis:alpine
sudo nerdctl compose -f examples/docker-compose.yml up -d
```

## Configuration

```json
{
  "cniVersion": "1.0.0",
  "name": "netkit-network",
  "plugins": [{
    "type": "netkit-simple-cni",
    "mode": "l3",
    "device": "netkit",
    "gatewayDevice": "nkgw0",
    "ipMasq": true,
    "mtu": 1500,
    "datapath": "host",
    "logFile": "/tmp/netkit-simple-cni.log",
    "ipam": { "type": "host-local", "subnet": "10.60.0.0/16", "gateway": "10.60.0.1" }
  }]
}
```

| Key | Default | Meaning |
|---|---|---|
| `mode` | `l3` | netkit device mode. `l3`: no ARP, no MAC (all-zero). `l2`: Ethernet with random MACs and ARP; the host answers ARP for the gateway and, via proxy ARP, for other containers. |
| `device` | `netkit` | `veth` builds the *identical* routed topology on a veth pair, as a comparison arm. Requires `mode: l2` (veth has no L3 mode). |
| `gatewayDevice` | `nkgw0` | dummy device that holds the gateway as a `/32`. Shared by all networks that name it. |
| `ipMasq` | `true` | masquerade traffic leaving the subnet |
| `mtu` | kernel default | MTU for both ends of the pair |
| `datapath` | `host` | `host`: the host routes between containers. `bpf`: BPF redirects between them (below). Works with both devices and both modes. |
| `bpfDir` | `/usr/local/lib/netkit-simple-cni` | where the BPF objects, manifests and tools live |
| `bpfObject` | `nk_fwd` | bpf only: the base datapath, by manifest name. Replace it only with an object that implements the [extension ABI](docs/extensions.md#replacing-the-base-datapath). |
| `uplink` | none | bpf only: a NIC for container ↔ wire traffic. Traffic whose route leaves through it skips the host stack in both directions ([below](#the-uplink-container--wire)). One uplink per host. |
| `peerRedirect` | `true` | bpf only, a comparison knob: `false` makes tc-ingress deliveries (veth, and wire → container) use `bpf_redirect()` instead of `bpf_redirect_peer()`, reproducing a veth datapath without the peer redirect. |
| `logFile` | none | append debug logs |

IPv4 only. Static IPs come from `IP=` in `CNI_ARGS` (nerdctl `--ip`) and are
reserved through the IPAM plugin, so they cannot collide with dynamic leases.

## What ADD builds

Once per network (idempotent, under a lock):

- `net.ipv4.ip_forward=1`
- the gateway dummy with `<gateway>/32`: a `/32`, so no connected route
  swallows traffic for containers without a host route
- `NKCNI-FORWARD` (jumped to first from `FORWARD`): accept from the subnet,
  accept established/related back into it. Needed because Docker sets the
  `FORWARD` policy to `DROP`.
- `NKCNI-POSTROUTING` (nat): masquerade subnet → outside
- `/var/lib/cni/netkit-simple-cni/<network>/network.json`

Per container:

- netkit pair `nk<8 hex>` (host) ↔ `eth0` (container); veth pairs are `vt<8 hex>`
- container: address, `default via <gateway> dev eth0 onlink`
- host: `<ip>/32 dev nk… scope link src <gateway>`; in `l2` mode also
  `proxy_arp=1` and `proxy_delay=0` on the host end (the default delay adds up
  to 0.8 s to the first packet toward each peer)
- a **port record** (below)

With `"datapath": "bpf"`, ADD also loads and pins the BPF object once per host,
links its program to the new pair, and writes the container into the endpoint,
port and ifindex maps (next section).

DEL removes the bpf entries (first, so no packet is redirected to a dead
device), the pair (which takes the route and the program's link with it), the
lease and the port record, and succeeds even when any of those are already
gone. CHECK verifies the link type, host route, gateway address, container
address and default route against `prevResult`, and for bpf, the map entries
and that the program is linked on the pair.

## The bpf datapath

```
  client container                           server container
  eth0 (netkit peer) ── nk_peer ──bpf_redirect──▶ primary ──▶ eth0
                        lookup dst in nk_endpoints; TTL-1; in L2, rewrite MACs
                        miss (gateway, host, internet): NEXT → host stack
```

One BPF object, `bpf/nk_fwd.bpf.c`, described by its manifest
`bpf/nk_fwd.json`, with two programs:

| Program | Hook | Used for | Delivery |
|---|---|---|---|
| `nk_peer` | `netkit/peer` on each netkit pair | `device: netkit` | `bpf_redirect()` to the destination's primary. `bpf_redirect_peer()` is rejected outside tc ingress (`skb_do_redirect`), so the destination's `netkit_xmit()` hands the packet over: one backlog pass, at the destination. |
| `nk_ingress` | `tcx/ingress` on the host end, and on the uplink | `device: veth`, `uplink` | `bpf_redirect_peer()` straight into the destination namespace. |

A hit is treated as the routed hop it replaces: TTL is decremented, so
`traceroute` and TTL-based tools see the same thing as with `datapath: host`.
In L2 mode the Ethernet addresses are rewritten to the destination container
and its host end, because netkit (since 6.11) and veth drop frames not
addressed to the receiving device. Anything the program doesn't handle (ARP,
non-IPv4, traffic for the host) returns `NEXT`: the next program on the hook,
or the host stack when there is none.

Maps (layouts in `bpf/nk_abi.h`):

| Map | Key → value |
|---|---|
| `nk_endpoints` | container IPv4 → device, MACs, port id, flags |
| `nk_ports` | port id → device, address, MACs, network id, flags |
| `nk_ifindex` | host-side ifindex → port id |
| `nk_config` | 0 → uplink ifindex |
| `nk_stats` | per-CPU counters |

State, on bpffs and in the plugin's state directory:

| What | Where |
|---|---|
| programs | `/sys/fs/bpf/netkit-simple-cni/nk_fwd/progs/{nk_peer,nk_ingress}` |
| maps | `/sys/fs/bpf/netkit-simple-cni/nk_fwd/maps/` |
| links (one per attached device and hook) | `/sys/fs/bpf/netkit-simple-cni/nk_fwd/links/<dev>@<hook>@<prog>` |
| hash of the loaded object | `/var/lib/cni/netkit-simple-cni/bpf/netkit-simple-cni-nk_fwd.sha256`. ADD refuses a different build rather than mixing them; tear down first after upgrading. |

Inspect it:

```bash
P=/sys/fs/bpf/netkit-simple-cni/nk_fwd
bpftool map dump pinned $P/maps/nk_endpoints                              # who is local
bpftool map dump pinned $P/maps/nk_stats                                  # per-CPU counters
ls $P/links                                                               # what is attached where
/usr/local/lib/netkit-simple-cni/nk-attach query nk1a2b3c4d netkit_peer   # program ids on a hook, in order
nstat -az IpForwDatagrams                                                  # should not move for container <-> container
```

`nk_stats` indices: 0–4 are `nk_peer` redirected / missed / not-IPv4 / TTL
expired / rewrite error, 5–9 the same for `nk_ingress`, 10 and 11 the packets
`nk_peer` and `nk_ingress` sent to the uplink.

### The uplink: container ↔ wire

With `"uplink": "<nic>"`, the bpf datapath also takes over traffic between
containers and the network behind that NIC:

| Direction | What happens |
|---|---|
| container → wire | On an endpoint miss, the program asks the host FIB. If the route leaves through the uplink, it writes the next hop's MAC and redirects straight to the NIC; if the neighbour isn't resolved yet, `bpf_redirect_neigh()` resolves it. |
| wire → container | `nk_ingress` is linked on the uplink's tcx ingress. An endpoint hit goes into the container with `bpf_redirect_peer()`. |
| anything else | The internet via another NIC, the host itself, NAT'd traffic: unchanged, host stack. |

This path never NATs, so the far side needs a route back to the container
subnets. The uplink is recorded in `nk_config` and in the network's
`network.json`; teardown unpins its link once no bpf network is left.

### Loading and attaching

`nk-load` (bash) loads, pins and attaches objects from their manifests, and
`nk-attach` (about 250 lines of C over the raw `bpf()` syscall) creates and
pins the `bpf_link`s and queries hooks, because `bpftool` (≤ 7.5) can load
programs but only attach XDP ones. Every attachment is a pinned link:
unpinning detaches it, deleting the device detaches it, and nothing outlives
teardown on a NIC that stays.

## Extensions

An extension is a BPF object that runs in front of `nk_fwd` on a container's
pair and returns `NEXT` for whatever it doesn't handle. It reads the base maps
through a stable ABI (`bpf/nk_abi.h`), may own maps of its own, and is
described by a manifest (programs, hooks, order, maps, optional setup hook).
A network enables extensions by chaining `netkit-ext` after
`netkit-simple-cni`:

```json
"plugins": [
  { "type": "netkit-simple-cni", "datapath": "bpf", "ipam": { ... } },
  { "type": "netkit-ext", "extensions": ["nk_isolate"], "isolate": { "group": 1 } }
]
```

Two ship here, under `extensions/`:

- **`nk_null`** does nothing. It measures the cost of the extension point and
  drives the conformance test.
- **`nk_isolate`** drops container-to-container traffic between ports in
  different groups. The group comes from `NK_ISOLATE_GROUP=<n>` in `CNI_ARGS`
  or from `isolate.group` in the `netkit-ext` config. Since the groups map is
  host-wide, two isolate networks with different groups can't reach each
  other over the fast path.

[docs/extensions.md](docs/extensions.md) is the reference for writing one.

## Kubernetes

The plugin works as a Kubernetes pod network with `"datapath": "bpf"`. On a
single-node k3s cluster it passes the upstream sig-network conformance tests
(47/47, v1.36.4). Services stay with kube-proxy. For bpf networks the plugin
adds one NAT rule so that the fast path doesn't carry replies that conntrack
must un-NAT (a Service whose backend is on the same node). Setup files are in
[`k8s/`](k8s/); [docs/kubernetes.md](docs/kubernetes.md) covers setup, the
service interaction and k3s specifics.

## The port registry

Every attachment gets a stable logical port id, unique on the host (the bpf
maps are shared by every network, so ids are allocated host-wide), written to
`/var/lib/cni/netkit-simple-cni/<network>/ports/<container-id>-<ifname>.json`:

```json
{ "port_id": 3, "network": "netkit-network", "container_id": "…", "cni_ifname": "eth0",
  "netns": "/proc/1234/ns/net", "device": "netkit", "mode": "l3", "datapath": "bpf",
  "bpf_object": "nk_fwd", "host_ifname": "nk1a2b3c4d", "host_ifindex": 812,
  "host_mac": "00:00:00:00:00:00", "container_ifname": "eth0", "container_ifindex": 2,
  "container_mac": "00:00:00:00:00:00", "ip": "10.60.0.5/16", "gateway": "10.60.0.1",
  "static_ip": "", "created": "…" }
```

With the bpf datapath the same id keys `nk_ports`, so BPF programs, extension
setup hooks and external tools all name a container's attachment the same way.
`netkit-ext` finds a container's port through this record.

## Tests

```bash
sudo make test             # netns suite, all seven configs, 100 ADD/DEL cycles each
sudo make test-extensions  # the netns suite with nk_null in front, plus the nk_isolate suite
sudo make test-nerdctl     # through nerdctl: run, --ip, DNS, restart, 8 parallel starts
```

`tests/netns-acceptance.sh` drives the plugins directly with network
namespaces, and gives every config a stand-in uplink (a veth pair to a
"remote" namespace), so the wire path is tested without a NIC. With
`EXTENSIONS="…"` it chains `netkit-ext` into every ADD/DEL/CHECK: an extension
conforms if the suite still passes. `tests/isolate-acceptance.sh` checks
`nk_isolate`'s policy, and `tests/nerdctl-acceptance.sh [network]` goes
through containerd, including the chained `netkit-bpf-isolate-network`. All
fail on any leaked link, lease, port record, map entry or link pin, and check
which engine carried a container-to-container transfer: `host` must show the
host IP-forwarding it; `bpf` must show host forwarding flat and the BPF
redirect counter rising. The netns suites use `build/` and a separate pin
directory, so they never touch an installed datapath.

## Tear down

```bash
sudo scripts/host-teardown.sh netkit-network   # one network
sudo make teardown                              # everything
```

Removes recorded bpf map entries and links, port and extension records,
leases, the tagged iptables rules, the gateway address, and, once nothing uses
them, the shared chains, the dummy, the uplink link and every pinned BPF
object. Stop the containers first.

## Known limitations

- IPv4 only (extension ABI 1).
- With `datapath: host`, a netkit pair behaves like a veth pair and
  container-to-container traffic takes the host's IP forwarding path.
- With `datapath: bpf`, container-to-container (and, with an uplink,
  container-to-wire) traffic bypasses netfilter entirely: no `FORWARD` rules,
  no conntrack. The endpoint map is shared by every bpf network, so containers
  on different bpf networks reach each other directly, and a connection opened
  from behind the uplink reaches the container. Policy on this path is the job
  of extensions (`nk_isolate` is a minimal example).
- With `datapath: host`, `FORWARD` accepts everything from the subnet; there is
  no isolation between networks or policy toward the host.
- Extensions attach to container pairs only, not to the uplink.
- Kubernetes: single node only (no per-node pod CIDRs or inter-node routes
  yet). Same-node Service traffic is SNATed to the gateway and takes the host
  stack; network policy needs an extension.
- Host state (dummy, chains) is never removed by DEL, only by
  `scripts/host-teardown.sh`: the same model as the standard `bridge` plugin.

## Performance

Measured on a 6.11 testbed (the experiments live in the companion repository
`netkit-datapath-publication/experiments/`): with `datapath: host` netkit and
veth are equal; the bpf datapath forwards container to container well ahead of
both host routing and a Linux bridge; and toward a 25 GbE NIC, netkit with the
bpf datapath matches the host's own networking stack.
