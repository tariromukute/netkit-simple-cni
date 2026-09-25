# Design notes

## Why routing and not a bridge

A netkit pair is point-to-point, like veth, and netkit's value comes from BPF
programs that redirect between pairs without a bridge. Phase 1 needs
connectivity before any BPF exists, so it uses the one bridgeless forwarding
engine the kernel already has: the IP routing table. Each container is a `/32`
route out of its own netkit device; the gateway is a `/32` on a dummy, so the
host owns it without any device representing the subnet.

That topology is also where the Phase-2 BPF datapath slots in: the same devices
and routes stay, and a `netkit/peer` program starts short-circuiting the host
stack with `bpf_redirect_peer`.

## L3 vs L2 mode

In `l3` mode netkit sets `IFF_NOARP` and assigns no MAC. The container's
neighbour entries resolve to the all-zero device address, which is also the
receiving end's address, so frames are accepted as `PACKET_HOST` without ARP.

In `l2` mode both ends have random MACs and ARP runs. The container still
believes the whole subnet is on-link (it gets the IPAM prefix), so it ARPs for
peers directly; `proxy_arp` on the host end answers for them, and the gateway is
answered as a local address. `proxy_delay=0` matters: proxy replies to broadcast
requests are otherwise randomly delayed by up to `proxy_delay` (0.8 s), which
shows up as first-packet latency in every measurement.

The N6-LAN chain pipeline needs `l2` (VLAN tags, MAC rewrite, Ethernet re-encap),
so `l3` is here as a baseline, not as the target.

## Why a `veth` device option

`device: veth` builds the identical routed topology on a veth pair. It is the
control arm that isolates the device from everything else: same routes, same
proxy ARP, same iptables rules, same code path, different `ip link add … type`.

## stdout discipline

CNI runtimes parse the plugin's stdout as the result. The plugin moves stdout to
stderr at startup (`exec 3>&1 1>&2`) and writes only the result or the error
JSON to fd 3, so no stray tool output can corrupt it.

## Failure handling

- One `flock` serialises each whole command: parallel `compose up` otherwise
  races on the dummy, the chains and port ids.
- After IPAM succeeds, an `ERR` trap rolls back the link, the port record and
  the lease before reporting the error.
- `cni_error` never prints from inside `$(…)`; only the parent reports, so the
  runtime never sees two JSON objects.

## nerdctl and foreign static IPs

nerdctl passes the static IPs of every network a container joins to every
plugin. The plugin keeps an `IP=` only if it is inside this network's subnet
and strips the rest, so the IPAM plugin allocates dynamically instead of
failing on an address that belongs to another network.
