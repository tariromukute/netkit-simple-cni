# Writing extensions

An extension is a BPF object that runs on a container's pair **in front of**
the base datapath (`nk_fwd`), sees every packet the container sends, and
either decides its fate or hands it on. Examples ship in `extensions/`:

| Extension | What it does |
|---|---|
| `nk_null` | Nothing: every program returns `NEXT`. Measures the cost of the extension point and is the conformance test's extension. |
| `nk_isolate` | Group-based isolation: container-to-container traffic between ports in different groups is dropped. Reads the base maps, owns two maps of its own (groups and counters), and has a setup hook. The template for a real extension. |

Extensions are attached by a second, chained CNI plugin, `netkit-ext`, so a
network opts in from its conflist and the base plugin never changes:

```json
{
  "cniVersion": "1.0.0",
  "name": "netkit-bpf-isolate-network",
  "plugins": [
    { "type": "netkit-simple-cni", "datapath": "bpf", "ipam": { ... } },
    { "type": "netkit-ext", "extensions": ["nk_isolate"], "isolate": { "group": 1 } }
  ]
}
```

The rest of this page is the contract between the CNI and an extension: the
ABI (maps and return codes), the manifest, attachment and ordering, the setup
hook, and how the two plugins find each other. ABI version **1**, IPv4 only.

## What an extension gets: the ABI

`bpf/nk_abi.h` is the whole promise. Include it (and `bpf/nk_bpf.h`, the
minimal helper header, or libbpf's if you have it) and build with
`clang -O2 -g -target bpf -Ibpf -I/usr/include/$(uname -m)-linux-gnu`, as the
Makefile does. `-g` matters: without BTF, an object with maps of its own won't
load.

### Maps it can read

The base datapath owns five maps, pinned at
`/sys/fs/bpf/netkit-simple-cni/nk_fwd/maps/`. The CNI writes them; extensions
**only read** them.

| Map | Key → value | Use |
|---|---|---|
| `nk_endpoints` | container IPv4 (network order) → `struct nk_endpoint` | Is a destination a local container, and which port? |
| `nk_ports` | port id → `struct nk_port` | Everything about a port: device, address, MACs, network id, flags. |
| `nk_ifindex` | host-side ifindex → port id | Which port sent this packet (`skb->ifindex`, see below). |
| `nk_config` | 0 → `struct nk_config` | Host-wide settings: the uplink's ifindex. |
| `nk_stats` | index (`enum nk_stat`) → per-CPU u64 | The base datapath's counters. |

To read one, declare it with its `NK_MAP_*` macro, unmodified, and list it
under `maps.uses` in the manifest. The loader then binds your declaration to
the live pinned map instead of creating an empty private one (bpftool requires
an identical definition, which the macro guarantees):

```c
#include "nk_bpf.h"
#include "nk_abi.h"

NK_MAP_ENDPOINTS;     /* bound to nk_fwd's nk_endpoints */
NK_MAP_IFINDEX;       /* bound to nk_fwd's nk_ifindex   */
```

Any other map you declare is your own, pinned under
`/sys/fs/bpf/netkit-simple-cni/<extension>/maps/`, for your setup hook or your
tools to fill.

**Which port sent it.** On both hooks, `skb->ifindex` is the *host-side*
device of the sending container's pair: at `netkit/peer`, `netkit_xmit()` has
already switched `skb->dev` to the primary; at `tcx/ingress`, the packet is
arriving on the veth host end. So `nk_ifindex[skb->ifindex]` is the sender's
port id, and it cannot be spoofed from inside the container, unlike the source
address.

### Return codes

| Hook | Hand on to the next program | Drop | Redirect |
|---|---|---|---|
| `netkit/peer` | `NETKIT_NEXT` | `NETKIT_DROP` | `NETKIT_REDIRECT` (after `bpf_redirect*()`) |
| `tcx/ingress` | `TCX_NEXT` | `TCX_DROP` | `TCX_REDIRECT` |

Return `NEXT` for anything you don't handle, never `PASS`: `PASS` ends the
chain and the base datapath never sees the packet, so it takes the host stack
instead of the fast path. The base program itself returns `NEXT` for what it
does not handle, and the last `NEXT` on a hook falls back to the device's
default (pass to the host stack), so an extension placed after the base would
also work.

A drop at `netkit/peer` is reported to the sender: `netkit_xmit()` returns
`NET_XMIT_DROP`, the sending socket gets `ENOBUFS`, and some senders retry (a
blocked `ping` shows `sendmsg: No buffer space available` and sends each
request twice). A drop at a veth host end's `tcx/ingress` happens after the
sender's transmit completed and is silent. Count drops accordingly.

### Stability

- The map layouts, names and pin paths of ABI 1 do not change. New fields or
  maps mean ABI 2.
- `nk_stats` has a fixed set of counters in ABI 1 (indices 0–11). Their number
  is the map's `max_entries`, so a new counter changes the map and means ABI 2.
- The loader refuses a manifest whose `abi` differs from the CNI's.

## The manifest

Each object has a JSON manifest next to it in the BPF directory
(`/usr/local/lib/netkit-simple-cni/<name>.json`). The loader is driven
entirely by it; object and program names carry no meaning.

```json
{
  "name": "nk_isolate",
  "abi": 1,
  "role": "extension",
  "object": "nk_isolate.bpf.o",
  "description": "drops container-to-container traffic between ports of different groups",
  "programs": [
    { "name": "nk_isolate_peer",    "hook": "netkit_peer", "device": "netkit", "order": "before-base" },
    { "name": "nk_isolate_ingress", "hook": "tcx_ingress", "device": "veth",   "order": "before-base" }
  ],
  "maps": { "owns": ["nk_iso_groups", "nk_iso_stats"], "uses": ["nk_endpoints", "nk_ifindex"] },
  "setup": "nk_isolate-setup"
}
```

| Key | Meaning |
|---|---|
| `name` | Manifest name. The loader finds a manifest, and names its pin directory, by the file name (`<name>.json`), so keep the two equal. |
| `abi` | ABI version the object was written against. Must be `1`. |
| `role` | `extension`, or `base` for a datapath that replaces `nk_fwd` (see below). |
| `object` | The compiled object, relative to the BPF directory. |
| `programs[]` | One entry per (program, device kind) attachment. `name` is the program's function name. `hook`: `netkit_peer` or `tcx_ingress`. `device`: `netkit` (a netkit pair), `veth` (a veth pair's host end) or `uplink` (bases only). `order`: see below. |
| `maps.owns` | Maps the object creates. Informational. |
| `maps.uses` | Base maps to bind (must be the base's pinned maps, declared with the `NK_MAP_*` macros). |
| `setup` | Optional executable in the BPF directory, run on ADD/DEL/CHECK of every container. |

A device kind the manifest has no program for is skipped, so an extension can
support netkit only, veth only, or both.

### Ordering

Programs are attached with `bpf_link`s through bpf_mprog, which keeps an
ordered list of up to 64 programs per hook:

| `order` | Position |
|---|---|
| `before-base` | Immediately before the base program on the same hook. Extensions listed later in `extensions` therefore sit closer to the base, i.e. run later: `["a", "b"]` gives `a, b, nk_fwd`. |
| `first` | At the front of the hook. |
| `last` | At the back. The base datapath uses this. |

Every attachment is a pinned link at
`/sys/fs/bpf/netkit-simple-cni/<object>/links/<device>@<hook>@<program>`
(bpffs reserves names with a `.`). Removing the pin detaches the program;
deleting the device detaches it too. The kernel releases a link a few
milliseconds after its last reference goes, so `nk-load detach` waits for the
hook to clear unless the device is about to be deleted.

## The setup hook

For per-container state (a group, a policy, a counter slot), name an
executable under `setup`. `netkit-ext` runs it after attaching on ADD, before
detaching on DEL, and after its own checks on CHECK, with:

| Variable | Value |
|---|---|
| `NK_COMMAND` | `ADD`, `DEL` or `CHECK` |
| `NK_PIN` | this extension's pin directory (`…/<extension>`), so maps are at `$NK_PIN/maps/<map>` |
| `NK_BPF_PIN` | the pin root, for reading base maps (`$NK_BPF_PIN/nk_fwd/maps/…`) |
| `NK_PORT_ID` | the container's port id (the key of `nk_ports`) |
| `NK_HOST_IFNAME`, `NK_DEVICE` | the host-side device and its kind (`netkit`/`veth`) |
| `NK_NETWORK`, `NK_BASE` | the CNI network name and the base object |
| `CNI_*` | the runtime's variables, including `CNI_ARGS` and `CNI_CONTAINERID` |

The `netkit-ext` plugin config (including `prevResult`) arrives on stdin, so an
extension can take network-wide settings from its own config key (`nk_isolate`
reads `isolate.group`) and per-container ones from `CNI_ARGS`
(`NK_ISOLATE_GROUP=2`).

On ADD and CHECK, a non-zero exit fails the command with the hook's stderr in
the CNI error. On DEL the exit status is ignored, so DEL must clean up on its
own, also when the state is already gone. Write map values as raw
bytes with `bpftool map update pinned … key hex … value hex …`; integers are
little-endian (see `nk_isolate-setup`).

## How the two plugins find each other

`netkit-ext` gets the container's port from netkit-simple-cni's **port
record**, `/var/lib/cni/netkit-simple-cni/<network>/ports/<container id>-<ifname>.json`
(`port_id`, `host_ifname`, `device`, `bpf_object`). The CNI result can't carry
it: runtimes (libcni) re-encode `prevResult` and drop fields they don't know.
Both plugins take the same lock, so a record is complete when `netkit-ext`
reads it. `netkit-ext` records what it attached in
`/var/lib/cni/netkit-simple-cni/<network>/ext/`, and DEL, run by the runtime
in reverse order, removes the extensions before the pair goes.

## Replacing the base datapath

`"bpfObject": "<name>"` in the netkit-simple-cni config selects a different
base object, with `role: base` in its manifest. It must provide the five ABI
maps under their names (the CNI writes them) and a program for every device
kind the network uses (`netkit` or `veth`, plus `uplink` with an `uplink`).
Use one base object per host at a time, and tear down before switching. The
loader doesn't enforce it: a network with a different `bpfObject` loads beside
the first, and both could attach to the same uplink.

## Building and testing

`make build` compiles every directory under `extensions/` (object, manifest,
setup hook) into `build/`, and `make install` installs them to
`/usr/local/lib/netkit-simple-cni/` next to the base datapath.

The conformance test for any extension: the full acceptance suite must pass
unchanged with the extension in front of the base.

```bash
sudo EXTENSIONS=my_ext tests/netns-acceptance.sh examples/netkit-bpf.conflist
sudo make test-extensions   # nk_null on three configs, plus the nk_isolate suite
```

`nk_null` also measures what the extension point costs; the numbers are in
[performance.md](performance.md#extension-cost).

## Cost, and how to keep it down

Each attached program costs about 80–90 cycles per packet (≈ 20 ns; +1.9 %
of a 64 B container-to-container packet on the test machine), independent of
what it does. The profile behind that number shows why. bpf_mprog calls every
program on a hook through the same indirect call site, and each added program
adds one indirect call per packet that the CPU mispredicts. So:

- Put related functions in **one program** (BPF-to-BPF calls are direct)
  rather than attaching several.
- If you dispatch with tail calls, use **constant indices**: the x86 JIT turns
  those into direct jumps. Variable indices stay indirect.
- Keep chains of extensions short. On bulk TCP the cost is paid per GSO
  segment and mostly disappears; at small packets it doesn't.
