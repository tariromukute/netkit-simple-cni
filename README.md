# netkit-simple-cni

[![CI](https://github.com/tariromukute/netkit-simple-cni/actions/workflows/ci.yml/badge.svg)](https://github.com/tariromukute/netkit-simple-cni/actions/workflows/ci.yml)
[![License: GPL-2.0](https://img.shields.io/badge/license-GPL--2.0-blue.svg)](LICENSE)

A small, bridgeless CNI plugin built on [netkit](https://lwn.net/Articles/949960/)
devices. Each container gets a point-to-point netkit pair, a `/32` host route
and a default route to a gateway address held on a dummy device. Traffic
between containers is forwarded by the host routing table or by a small eBPF
datapath that redirects packets straight from one pair to the other, and
further BPF programs can be chained in front of that datapath as extensions.

```
  container netns                  host
  ┌──────────────┐                 ┌──────────────────────────────────────┐
  │ eth0 (peer)  │═══ netkit ═════ │ nkXXXXXXXX (primary)                 │
  │ 10.60.0.5/16 │                 │   route 10.60.0.5/32 dev nkXXXXXXXX  │
  │ default via  │                 │ nkgw0 (dummy)  10.60.0.1/32          │
  │   10.60.0.1  │                 │ FORWARD accept + MASQUERADE          │
  └──────────────┘                 └──────────────────────────────────────┘
```

> **Status:** a research prototype, maintained on a best-effort basis. IPv4
> only, Kubernetes on a single node only, tested on Linux 6.11. See
> [Known limitations](#known-limitations).

## Features

- **Two datapaths.** `"datapath": "host"` (the default) needs no BPF: the host
  routing table forwards between containers. `"datapath": "bpf"` attaches a
  program to each pair that looks the destination up in a map of local
  containers and redirects the packet straight to its device, bypassing host
  IP forwarding. With an `uplink` NIC, container ↔ wire traffic takes the same
  shortcut. Everything else (the gateway, the host, NAT'd internet traffic)
  takes the host stack in both.
- **Extensible.** Other BPF programs can be chained in front of the bpf
  datapath per network, through a versioned map ABI and a second CNI plugin,
  `netkit-ext`. Two ship here: `nk_null` (does nothing; measures the cost) and
  `nk_isolate` (group-based isolation).
- **Kubernetes.** Passes the 47 upstream `[sig-network] … [Conformance]` tests
  on single-node k3s with the bpf datapath; Services stay with kube-proxy.
- **Small.** The plugins are bash; the BPF datapath is one C file of about
  250 lines and builds with clang and the kernel headers, without libbpf.

## Performance

Container to container on one host (2 × Xeon Silver 4509Y, Linux 6.11, mean of
10 repetitions):

| | Host routing | Linux bridge | OVS (kernel) | netkit + bpf | veth + bpf |
|---|---|---|---|---|---|
| UDP 64 B sent (kpps) | 421 | 607 | 583 | 654 | 686 |
| TCP, one stream (Gbit/s) | 51.8 | 58.3 | 57.4 | 59.2 | 59.8 |
| TCP_CRR (connections/s) | 20.7k | 25.7k | 25.5k | 26.8k | 26.6k |

- The bpf datapath is faster than a Linux bridge and OVS; host routing is
  slower than both. Use `"datapath": "bpf"` for performance.
- On one host, veth with the same bpf datapath is as fast as netkit. netkit's
  gain is toward the NIC: it sends 10 % more 64 B packets to a 25 GbE link
  than veth (770 against 697 kpps), about 4 % short of a process on the host.
- Each extension program costs about 87 cycles (≈ 21 ns) per packet.
- On single-node k3s, a pod-to-pod packet costs 21 % fewer cycles on the
  client's core than with Cilium 1.20 as configured in the comparison. Through
  a ClusterIP Service Cilium is faster, because this plugin leaves Services to
  kube-proxy.

Method, all results and caveats: [docs/performance.md](docs/performance.md).

## Requirements

- Linux 6.7 or later with `CONFIG_NETKIT=y` (tested on 6.11)
- iproute2 6.8 or later (`ip link add … type netkit`)
- `jq`, `iptables`, `nsenter`, `flock`, `sysctl`, `sha256sum`, and the
  standard CNI plugins (`host-local` IPAM; `portmap` too for Kubernetes)
- for `"datapath": "bpf"`: `bpftool` at run time
- to install from source: `make`, `clang`, a C compiler and the kernel's uapi
  headers. `make install` builds the BPF objects whichever datapath you use.
  No libbpf-dev needed.
- a runtime that uses CNI: containerd, CRI-O or Kubernetes (tested with k3s).
  Plain Docker does not use CNI.

`scripts/check-host.sh` checks all of these and prints what is missing.

## Quick start

```bash
git clone https://github.com/tariromukute/netkit-simple-cni.git
cd netkit-simple-cni
scripts/check-host.sh     # reports anything this host is missing
sudo make install         # plugins, BPF datapath, and the default network netkit-network (10.60.0.0/16)
```

Then, as root from the repository root, attach two network namespaces and ping
from one to the other, without a container runtime:

```bash
CONF=$(jq -c '.plugins[0] + {cniVersion: .cniVersion, name: .name}' /etc/cni/net.d/20-netkit-simple.conflist)
export CNI_PATH=/opt/cni/bin CNI_IFNAME=eth0

for ns in nk-demo-a nk-demo-b; do
  ip netns add $ns
  CNI_COMMAND=ADD CNI_CONTAINERID=$ns CNI_NETNS=/var/run/netns/$ns \
    /opt/cni/bin/netkit-simple-cni <<<"$CONF" | jq -c '.ips'
done
B=$(ip netns exec nk-demo-b ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
ip netns exec nk-demo-a ping -c 3 "$B"

for ns in nk-demo-a nk-demo-b; do
  CNI_COMMAND=DEL CNI_CONTAINERID=$ns CNI_NETNS=/var/run/netns/$ns \
    /opt/cni/bin/netkit-simple-cni <<<"$CONF"
  ip netns del $ns
done
scripts/host-teardown.sh netkit-network
```

[docs/getting-started.md](docs/getting-started.md) does the same with the bpf
datapath and an extension. Container runtimes find the installed network,
`netkit-network`, in `/etc/cni/net.d`; for Kubernetes, see
[docs/kubernetes.md](docs/kubernetes.md).

## Configuration

The default network uses the host datapath. For the bpf datapath, set
`"datapath": "bpf"`:

```json
{
  "cniVersion": "1.0.0",
  "name": "netkit-bpf-network",
  "plugins": [
    {
      "type": "netkit-simple-cni",
      "mode": "l3",
      "device": "netkit",
      "datapath": "bpf",
      "gatewayDevice": "nkgw0",
      "ipMasq": true,
      "ipam": {
        "type": "host-local",
        "subnet": "10.63.0.0/16",
        "gateway": "10.63.0.1",
        "routes": [{ "dst": "0.0.0.0/0" }]
      }
    }
  ]
}
```

`sudo make install-examples` installs this network and six others. Every key,
and how to choose between the options, is in
[docs/configuration.md](docs/configuration.md).

## Documentation

| | |
|---|---|
| [Getting started](docs/getting-started.md) | network namespaces by hand: both datapaths, adding an extension |
| [Configuration](docs/configuration.md) | every key, choosing a datapath, the example networks |
| [Architecture](docs/architecture.md) | what the plugin builds, the bpf datapath, its maps and state, the port registry |
| [Design notes](docs/design.md) | why it is built this way |
| [Extensions](docs/extensions.md) | writing an extension: the ABI, manifests, ordering, setup hooks, cost |
| [Kubernetes](docs/kubernetes.md) | k3s setup, Services and the fast path, conformance |
| [Operations](docs/operations.md) | install, inspect, upgrade, tear down, troubleshoot |
| [Performance](docs/performance.md) | measurements against veth, a bridge, OVS and Cilium |

## Known limitations

- IPv4 only (extension ABI 1).
- Kubernetes on a single node only: no per-node pod CIDRs or routes between
  nodes yet. Same-node Service traffic is SNATed to the gateway and takes the
  host stack.
- **No policy on the bpf fast path.** With `"datapath": "bpf"`,
  container-to-container traffic (and container-to-wire traffic with an
  uplink) bypasses netfilter entirely: no `FORWARD` rules, no conntrack, no
  Kubernetes NetworkPolicy. The endpoint map is shared by every bpf network,
  so containers on different bpf networks reach each other directly, and a
  connection opened from behind the uplink reaches the container. Policy on
  this path is the job of extensions (`nk_isolate` is a minimal example).
- With `"datapath": "host"`, `FORWARD` accepts everything from the subnet;
  there is no isolation between networks or policy toward the host.
- Extensions attach to container pairs only, not to the uplink.
- Host state (the dummy, the chains, the BPF pins) is never removed by DEL,
  only by `scripts/host-teardown.sh`: the same model as the standard `bridge`
  plugin.

## Contributing

Bug reports, questions and pull requests are welcome; see
[CONTRIBUTING.md](CONTRIBUTING.md). Ask questions in GitHub Discussions, and
report security problems privately as described in [SECURITY.md](SECURITY.md).

## Citing

If you use netkit-simple-cni in research, please cite it. GitHub's "Cite this
repository" button gives the reference from [CITATION.cff](CITATION.cff).

## License

GPL-2.0-only ([LICENSE](LICENSE)). The BPF ABI headers,
[`bpf/nk_abi.h`](bpf/nk_abi.h) and [`bpf/nk_bpf.h`](bpf/nk_bpf.h), are
dual-licensed `GPL-2.0-only OR BSD-2-Clause`
([LICENSES/BSD-2-Clause.txt](LICENSES/BSD-2-Clause.txt)), so extensions and
tools outside this project can use them under either licence.
