# Design notes

## Why routing and not a bridge

A netkit pair is point-to-point, like veth, and netkit's value comes from BPF
programs that redirect between pairs without a bridge. The host datapath needs
connectivity without any BPF, so it uses the one bridgeless forwarding engine
the kernel already has: the IP routing table. Each container is a `/32`
route out of its own netkit device; the gateway is a `/32` on a dummy, so the
host owns it without any device representing the subnet.

That topology is also where the bpf datapath slots in: the same devices and
routes stay, and a `netkit/peer` program short-circuits the host stack for
traffic between local containers. Anything the program doesn't handle still
finds working routes.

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

`l3` is the simpler and default mode. `l2` exists for workloads and
extensions that need Ethernet semantics (MAC-based processing, VLAN tags); on
the bpf datapath it costs one 12-byte MAC rewrite per forwarded packet.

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
  the lease when a command fails unexpectedly. Errors the plugin reports
  itself (setting up the bpf datapath or the uplink, attaching a program)
  leave them for the runtime's DEL to remove.
- `cni_error` never prints from inside `$(…)`; only the parent reports, so the
  runtime never sees two JSON objects.

## nerdctl and foreign static IPs

nerdctl passes the static IPs of every network a container joins to every
plugin. The plugin keeps an `IP=` only if it is inside this network's subnet
and strips the rest, so the IPAM plugin allocates dynamically instead of
failing on an address that belongs to another network.

## The bpf datapath

### Why `bpf_redirect` and not `bpf_redirect_peer` on netkit

`nk_peer` runs inside the source pair's `netkit_xmit()`. `skb_do_redirect()`
drops a `BPF_F_PEER` redirect unless the skb is at tc ingress, so from this hook
`bpf_redirect_peer()` loses every packet (confirmed on the testbed: 100 %
loss). `bpf_redirect()` to the destination's *primary* works: the destination's
`netkit_xmit()` then `__netif_rx()`s the packet into its namespace. That leaves
one backlog pass per container-to-container hop — at the destination — against
two on the host datapath. veth reaches `bpf_redirect_peer()` because
`nk_ingress` runs at tc ingress of the host end, but only after the veth's own
backlog pass on the way in, so the pass count is the same.

### L2 needs a rewrite, L3 doesn't

Since 6.11, `netkit_xmit()` classifies received frames with
`eth_skb_pkt_type()`. In L2 mode the source addressed its frame to its own host
end (learned by proxy ARP), so the receiver would see `PACKET_OTHERHOST` and IP
would drop it. The program writes the destination container's MAC and the
destination host end's MAC in one 12-byte store. In L3 mode every address is
zero and nothing needs rewriting — the one concrete L2/L3 difference. It costs
under 1 % of the 64 B packet rate
([performance](performance.md#container-to-container-with-the-bpf-datapath)).

### Same IP semantics as the host datapath

A redirected packet is a routed hop, so TTL is decremented and the IP checksum
fixed. Expiring packets are passed to the host, which sends time-exceeded as
before. The tests assert `ttl=63` replies for both datapaths.

### Ordering

- ADD attaches the program before writing the endpoint. Until the endpoint
  exists, traffic to the new container takes the host path, which already works.
- DEL removes the endpoint before the link, so no packet is ever redirected to
  a deleted ifindex — or, once host-local reuses the address, to the wrong
  container.
- Rollback after a failed ADD removes the endpoint too.

### Building and attaching without libbpf-dev

The testbed has no libbpf-dev and its Ubuntu release is end-of-life, so nothing
here needs it:

- `bpf/nk_bpf.h` defines the helpers and the map macros the programs use;
  helper numbers are fixed kernel ABI. `clang -target bpf` plus the kernel's
  uapi headers is enough.
- `bpftool prog loadall` loads and pins an object; `map name … pinned …` binds
  an extension's declared base maps to the live pinned ones.
- `tools/nk-attach.c` attaches: `bpftool net attach` (≤ 7.5) is XDP-only. It
  creates a `bpf_link` with `BPF_LINK_CREATE` (netkit or tcx, through
  bpf_mprog) at a given position (`--first`, `--last`, `--before <prog id>`,
  optionally guarded by `--expect-rev`) and pins it.
- `tools/nk-load` (bash) is the manifest-driven loader the plugins call.

### Links, not program attachments

Every attachment is a pinned `bpf_link` at
`<pin root>/<object>/links/<dev>@<hook>@<prog>` (bpffs rejects names with a
`.`). Compared with `BPF_PROG_ATTACH`:

- ownership is explicit: whoever holds the pin owns the attachment, and
  unpinning is the detach. No program ids need remembering, and another tool
  replacing "the program on this hook" can't silently remove ours.
- they compose: bpf_mprog keeps an ordered list per hook, and a link can be
  placed relative to another program. Extensions go in front of the base
  datapath this way.
- a physical NIC loses its attachment when the link pin goes. A
  `BPF_PROG_ATTACH`ed program stays on a device that isn't deleted.

The kernel frees a link after its last reference goes, a few milliseconds
after the unpin. `nk-load detach` therefore waits for the hook to clear, except
when the device is about to be deleted anyway (DEL).

### Manifests

Each object has a JSON manifest (programs with their hook, device kind and
order; maps owned and used; ABI version; optional setup hook). The loader reads
only the manifest: object and program names carry no meaning, the base
datapath is described the same way as an extension, and `bpfObject` can name a
replacement. [extensions.md](extensions.md) has the schema.

### Base programs return `NEXT`

The base programs return `NETKIT_NEXT` / `TCX_NEXT`, not `PASS`, for traffic
they don't handle. With nothing after them the result is the same (the last
`NEXT` falls back to the device default), but anything linked after them
still gets to run.

### Where the loaded object's hash lives

bpffs holds only BPF objects, so the hash of each loaded object (object file
plus manifest, plus the base it is bound to) is kept in the plugin's state
directory, one file per object and pin root. "Loaded" means the hash file
exists *and* the pinned programs still do: bpffs is empty after a reboot, the
state directory is not. A different build than the one loaded is refused,
rather than mixing programs from two builds.

## The uplink (wire paths)

### Container → wire: the FIB decides

`nk_peer` (and `nk_ingress` on a veth host end) handles an endpoint miss by
asking `bpf_fib_lookup()`. Only if the route's egress device is the configured
uplink does the packet leave through BPF; everything else keeps taking the host
stack. That keeps the internet (via another NIC, with NAT), the host itself and
any other route working unchanged, and means the uplink is purely an
optimisation: remove it from the config and traffic still flows, through the
host.

`tot_len` is left at 0 in the lookup, which makes the kernel check the MTU
against the skb itself, correctly for GSO packets, instead of against a 64 KB
IP length that would always fail. `BPF_FIB_LKUP_RET_NO_NEIGH` (the next hop
isn't in the neighbour table yet) falls back to `bpf_redirect_neigh()`, which
resolves it.

`nk_ingress` never sends traffic back out of the device it arrived on: a miss
on the uplink itself always passes to the host.

### Wire → container: the same endpoint map

`nk_ingress` on the uplink's tcx ingress uses the endpoint map exactly as on a
veth host end, and `bpf_redirect_peer()` is allowed there. Container
deliveries from the wire therefore take zero backlog passes on both devices.

### One uplink per host

`nk_config` has one entry, shared by every bpf network. A second network naming
a different uplink is refused while the first one exists. Two uplinks would
need a per-device table and policy for choosing between them, which nothing
here needs yet.

An uplink that goes away, or comes back with a new ifindex as a re-plugged USB
NIC does, leaves its link pinned but on no hook. CHECK then fails, and the next
ADD on a network with an uplink replaces the pin and points `nk_config` at the
current device.

### Detaching from a NIC that stays

Deleting the device, the usual cleanup for a netkit or veth pair, isn't an
option for a physical NIC. The uplink's attachment is a pinned link, so
teardown unpins it (and waits for the release) once no bpf network is left.
`nk-attach detach-all <dev> tcx_ingress` clears a hook by id, links included,
for a host whose pins were lost.

### `peerRedirect: false`

A comparison knob, not a feature: tc-ingress deliveries use `bpf_redirect()`
to the destination device instead of `bpf_redirect_peer()`, so the
destination's transmit path queues the packet once more. It reproduces a veth
datapath without the peer redirect — the netkit paper's Cilium veth baseline —
under the same program and plugin.

## Extensions

### Chaining a second plugin, not growing the first

Extensions are attached by `netkit-ext`, a separate plugin chained after
netkit-simple-cni in the conflist, rather than by options on the base plugin.
The base plugin stays a plain, general CNI; a network opts into extensions in
its own conflist; and CNI chaining already defines the order (ADD base then
extension, DEL in reverse, so extensions are gone before the pair).

### The handshake is the port record

An extension needs the container's port id and host device. The CNI result
can't carry them: libcni re-encodes `prevResult` with its own types and drops
unknown fields. `netkit-ext` reads netkit-simple-cni's port record instead,
under the same lock.

### Read-only base maps

Extensions read the base maps but never write them: the CNI stays the only
writer of forwarding state, so an extension can't break forwarding for
containers it doesn't handle, and removing it leaves the tables correct.
Extension state lives in the extension's own maps, filled by its setup hook.

### Cost

An extension adds one program run per packet on its hook: about 80–90 cycles
for an empty one (`nk_null`; see [performance](performance.md#extension-cost)).
Nearly all of it is one mispredicted indirect call per program, because
bpf_mprog calls every program on a hook from the same call site. That is why
[extensions.md](extensions.md#cost-and-how-to-keep-it-down) recommends one
program per extension.
