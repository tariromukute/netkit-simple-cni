# Architecture

What the plugin builds on the host and how the bpf datapath forwards. Why it
works this way is in [design.md](design.md); how to inspect a running host is
in [operations.md](operations.md).

```
     Container A                           Container B
   ┌────────────────┐                    ┌────────────────┐
   │ eth0 10.60.0.2 │                    │ eth0 10.60.0.3 │
   │  netkit peer   │                    │  netkit peer   │
   └───────╥────────┘                    └───────╥────────┘
           ║                                     ║
 ┌─ Host ──╫─────────────────────────────────────╫───────────┐
 │ ┌───────╨────────┐                    ┌───────╨────────┐  │
 │ │   nk1a2b3c4d   ├┄┄ bpf datapath ┄┄┄▶│   nk5e6f7a8b   │  │
 │ │ netkit primary │                    │ netkit primary │  │
 │ └───────┬────────┘                    └───────▲────────┘  │
 │         └──────────▶ host routing ────────────┘           │
 │                    /32 per container                      │
 │                            │ masquerade                   │
 │                            ▼                              │
 │                       uplink NIC                          │
 │                            │                              │
 └────────────────────────────┼──────────────────────────────┘
                              ▼
                           network
```

## What ADD builds

Once per network, under a lock:

- `net.ipv4.ip_forward=1`, and the gateway as a `/32` on a dummy device, so no
  connected route swallows traffic for containers without a host route
- `NKCNI-FORWARD`, jumped to first from `FORWARD` (Docker sets its policy to
  `DROP`), and `NKCNI-POSTROUTING`: masquerade with `ipMasq`, and on bpf
  networks SNAT to the gateway for connections the host DNATed to a container,
  so the reply returns through the host

Per container:

- a netkit pair `nk<8 hex>` (veth: `vt<8 hex>`) whose container end is `eth0`,
  with the address and `default via <gateway> dev eth0 onlink`
- a host route `<ip>/32 dev nk… src <gateway>`; in `l2` mode, proxy ARP on the
  host end
- a [port record](#the-port-registry); with `datapath: bpf`, also the program's
  link on the pair and the container's entries in the maps

DEL removes the map entries first, so nothing is redirected to a dead device,
then the pair, the lease and the port record, and succeeds when they are
already gone. CHECK compares the devices, routes and addresses (for bpf, also
the map entries and the link) with `prevResult`.

## The bpf datapath

```
     Container A                           Container B
   ┌────────────────┐                    ┌────────────────┐
   │ eth0 10.60.0.2 │                    │ eth0 10.60.0.3 │
   │  netkit peer   │                    │  netkit peer   │
   └───────╥────────┘                    └───────╥────────┘
           ║ nk_peer: dst in nk_endpoints?       ▲
           ╟┄┄┄┄┄┄┄ hit: bpf_redirect ┄┄┄┄┄┐     ║
 ┌─ Host ──╫───────────────────────────────┊─────╫───────────┐
 │ ┌───────╨────────┐                    ┌─▼─────╨────────┐  │
 │ │   nk1a2b3c4d   │                    │   nk5e6f7a8b   │  │
 │ │ netkit primary │                    │ netkit primary │  │
 │ └───────┬────────┘                    └────────────────┘  │
 │         │ miss: NEXT                                      │
 │         ▼                                                 │
 │    host stack (gateway, host, internet)                   │
 └───────────────────────────────────────────────────────────┘
```

One object, [`bpf/nk_fwd.bpf.c`](../bpf/nk_fwd.bpf.c) (manifest
[`bpf/nk_fwd.json`](../bpf/nk_fwd.json)), with two programs:

| Program | Hook | Device | Delivery |
|---|---|---|---|
| `nk_peer` | `netkit/peer` | netkit | `bpf_redirect()` to the destination's primary, whose transmit hands the packet into the container (`bpf_redirect_peer()` only works from tc ingress) |
| `nk_ingress` | `tcx/ingress` on the host end and the uplink | veth, uplink | `bpf_redirect_peer()` into the destination namespace; `bpf_redirect()` with `peerRedirect: false` |

A hit is handled like the routed hop it replaces: TTL is decremented, and in L2
mode the MACs are rewritten, because netkit (since 6.11) and veth drop frames
not addressed to them. Anything else (ARP, non-IPv4, traffic for the host)
returns `NEXT`: the next program on the hook, or the host stack.

### Maps

Layouts are in [`bpf/nk_abi.h`](../bpf/nk_abi.h). Everything is pinned under
`/sys/fs/bpf/netkit-simple-cni/nk_fwd/`: `progs/`, `maps/` and
`links/<dev>@<hook>@<prog>`.

| Map | Key → value |
|---|---|
| `nk_endpoints` | container IPv4 → device, MACs, port id, flags |
| `nk_ports` | port id → device, address, MACs, network id, flags |
| `nk_ifindex` | host-side ifindex → port id |
| `nk_config` | 0 → uplink ifindex |
| `nk_stats` | per-CPU counters. 0–4: `nk_peer` redirected, missed, not IPv4, TTL expired, rewrite error; 5–9: the same for `nk_ingress`; 10, 11: packets `nk_peer` and `nk_ingress` sent to the uplink |

The plugin keeps the hash of the loaded object in
`/var/lib/cni/netkit-simple-cni/bpf/` and refuses to load a different build
([upgrading](operations.md#upgrade)).

### The uplink: container ↔ wire

With `"uplink": "<nic>"`, the bpf datapath also carries traffic between
containers and the network behind that NIC:

- **container → wire:** on an endpoint miss, the program asks the host FIB. If
  the route leaves through the uplink, it writes the next hop's MAC (or has
  `bpf_redirect_neigh()` resolve it) and redirects straight to the NIC.
- **wire → container:** `nk_ingress` on the uplink's tcx ingress delivers
  endpoint hits with `bpf_redirect_peer()`.

Everything else stays on the host stack. The path never NATs, so the far side
needs a route back to the container subnets.

### Loading and attaching

`nk-load` loads, pins and attaches objects from their manifests. `nk-attach`, a
small C tool over the `bpf()` syscall, creates the `bpf_link`s, because
`bpftool` (≤ 7.5) only attaches XDP programs. Every attachment is a pinned
link: unpinning it or deleting the device detaches it.

## Extensions

Extensions are BPF programs chained in front of `nk_fwd` by a second plugin,
`netkit-ext`. Two ship in [`extensions/`](../extensions/): `nk_null` (does
nothing; measures the cost) and `nk_isolate` (drops traffic between ports in
different groups). The groups are host-wide, so two isolate networks with
different groups can't reach each other at all. [extensions.md](extensions.md)
is the reference.

## The port registry

Every attachment gets a port id, unique on the host, recorded in
`/var/lib/cni/netkit-simple-cni/<network>/ports/<container-id>-<ifname>.json`:

```json
{ "port_id": 3, "network": "netkit-network", "container_id": "…", "cni_ifname": "eth0",
  "device": "netkit", "mode": "l3", "datapath": "bpf", "bpf_object": "nk_fwd",
  "host_ifname": "nk1a2b3c4d", "host_ifindex": 812, "ip": "10.60.0.5/16", "…": "…" }
```

The same id keys `nk_ports`, so BPF programs, extension setup hooks and other
tools name an attachment the same way. `netkit-ext` finds a container's port
through this record.
