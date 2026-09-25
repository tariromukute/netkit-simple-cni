# netkit-simple-cni

A minimal CNI plugin that attaches containers with
[netkit](https://lwn.net/Articles/949960/) devices and connects them through
the host routing table. There is **no bridge**: each container gets a
point-to-point netkit pair, a `/32` host route, and a default route to a gateway
address held on a dummy device.

It is the Phase-1 building block of a netkit-based, OVS-programmable N6-LAN
datapath. Phase 1 deliberately runs **no BPF**: the netkit pair uses its default
`forward` policy, so packets cross it exactly as they would a `veth`. BPF
forwarding (`bpf_redirect_peer`) and the OVS-syntax control plane come later and
build on the port registry this plugin already writes.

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
- a CNI runtime: containerd + nerdctl, CRI-O, … (plain Docker does not use CNI)

Check the kernel: `grep CONFIG_NETKIT /boot/config-$(uname -r)`.

## Install

```bash
sudo make install            # plugin + default netkit-l3 config
sudo make install-examples   # also netkit-l2 and the veth comparison network
```

| File | Installed to |
|---|---|
| `pkg/netkit-simple-cni` | `/opt/cni/bin/netkit-simple-cni` |
| `pkg/netkit-simple-cni.conflist` | `/etc/cni/net.d/20-netkit-simple.conflist` (`netkit-network`, 10.60.0.0/16) |
| `examples/netkit-l2.conflist` | `/etc/cni/net.d/21-netkit-l2.conflist` (`netkit-l2-network`, 10.61.0.0/16) |
| `examples/veth-routed.conflist` | `/etc/cni/net.d/22-veth-routed.conflist` (`veth-routed-network`, 10.62.0.0/16) |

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
    "logFile": "/tmp/netkit-simple-cni.log",
    "ipam": { "type": "host-local", "subnet": "10.60.0.0/16", "gateway": "10.60.0.1" }
  }]
}
```

| Key | Default | Meaning |
|---|---|---|
| `mode` | `l3` | netkit device mode. `l3`: no ARP, no MAC (all-zero). `l2`: Ethernet with random MACs and ARP; the host answers ARP for the gateway and, via proxy ARP, for other containers. |
| `device` | `netkit` | `veth` builds the *identical* routed topology on a veth pair. It exists as the comparison arm for experiments and requires `mode: l2` (veth has no L3 mode). |
| `gatewayDevice` | `nkgw0` | dummy device that holds the gateway as a `/32`. Shared by all networks that name it. |
| `ipMasq` | `true` | masquerade traffic leaving the subnet |
| `mtu` | kernel default | MTU for both ends of the pair |
| `logFile` | none | append debug logs |

IPv4 only. Static IPs come from `IP=` in `CNI_ARGS` (nerdctl `--ip`) and are
reserved through the IPAM plugin, so they cannot collide with dynamic leases.

## What ADD builds

Once per network (idempotent, under a lock):

- `net.ipv4.ip_forward=1`
- the gateway dummy with `<gateway>/32` — a `/32`, so no connected route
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

DEL removes the pair (which takes the route with it), the lease and the port
record, and succeeds even when any of those are already gone. CHECK verifies
the link type, host route, gateway address, container address and default
route against `prevResult`.

## The port registry

Every attachment gets a stable logical port id, written to
`/var/lib/cni/netkit-simple-cni/<network>/ports/<container-id>-<ifname>.json`:

```json
{ "port_id": 3, "network": "netkit-network", "container_id": "…", "cni_ifname": "eth0",
  "netns": "/proc/1234/ns/net", "device": "netkit", "mode": "l3",
  "host_ifname": "nk1a2b3c4d", "host_ifindex": 812, "host_mac": "00:00:00:00:00:00",
  "container_ifname": "eth0", "container_ifindex": 2, "container_mac": "00:00:00:00:00:00",
  "ip": "10.60.0.5/16", "gateway": "10.60.0.1", "static_ip": "", "created": "…" }
```

This is the netkit analogue of an OVS ofport. The Phase-2 BPF datapath keys
`in_port` / `output:` on `port_id`, and the control plane resolves service
function names to ports from these records instead of from OVSDB.

## Tests

```bash
sudo make test          # netns suite, all three configs, 100 ADD/DEL cycles each
sudo make test-nerdctl  # through nerdctl: run, --ip, DNS, restart, 8 parallel starts
```

`tests/netns-acceptance.sh` drives the plugin directly with network
namespaces; `tests/nerdctl-acceptance.sh` goes through containerd. Both fail on
any leaked link, lease or port record.

## Tear down

```bash
sudo scripts/host-teardown.sh netkit-network   # one network
sudo make teardown                              # everything
```

Removes recorded links, port records, leases, the tagged iptables rules, the
gateway address, and the shared chains and dummy once nothing uses them. Stop
the containers first.

## Known limitations

- IPv4 only.
- No BPF yet: with `policy forward` a netkit pair behaves like a veth pair, and
  container-to-container traffic takes the host's IP forwarding path. Measured
  against veth, Linux bridge and OVS in
  `netkit-datapath-publication/experiments/01_phase1-cni-baseline.md`.
- `FORWARD` accepts everything from the subnet; there is no isolation between
  networks or policy toward the host.
- Host state (dummy, chains) is never removed by DEL, only by
  `scripts/host-teardown.sh` — the same model as the standard `bridge` plugin.
