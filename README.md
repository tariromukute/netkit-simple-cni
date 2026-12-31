# netkit-simple-cni

[![CI](https://github.com/tariromukute/netkit-simple-cni/actions/workflows/ci.yml/badge.svg)](https://github.com/tariromukute/netkit-simple-cni/actions/workflows/ci.yml)
[![License: GPL-2.0-only](https://img.shields.io/badge/license-GPL--2.0--only-blue.svg)](LICENSE)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.25829460.svg)](https://doi.org/10.5281/zenodo.25829460)

A small Linux CNI plugin for containerd and Kubernetes that connects containers
with [netkit](https://lwn.net/Articles/949960/) devices instead of a bridge,
with an optional, extensible eBPF datapath.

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

> **Status:** research prototype, maintained on a best-effort basis. IPv4 only,
> single-node Kubernetes, tested on Linux 6.11. See
> [Known limitations](#known-limitations).

## Features

- **Bridgeless:** each container gets a netkit pair, a `/32` host route and a
  gateway held on a dummy device.
- **Two datapaths:** `host` (default) routes through the host stack; `bpf`
  redirects container-to-container traffic straight between devices, and with
  an `uplink`, container ↔ wire traffic too.
- **Extensible:** chain your own BPF programs in front of the datapath, through
  a versioned ABI and the `netkit-ext` plugin.
- **Kubernetes:** passes the 47 sig-network conformance tests on single-node
  k3s.
- **Small:** bash plugins and a BPF program of about 250 lines; no libbpf.

## Performance

Container to container on one host, Linux 6.11
([method and all results](docs/performance.md)):

| | Host routing | Linux bridge | OVS (kernel) | netkit + bpf | veth + bpf |
|---|---|---|---|---|---|
| UDP 64 B sent (kpps) | 421 | 607 | 583 | 654 | 686 |
| TCP, one stream (Gbit/s) | 51.8 | 58.3 | 57.4 | 59.2 | 59.8 |
| TCP_CRR (connections/s) | 20.7k | 25.7k | 25.5k | 26.8k | 26.6k |

- Toward a NIC, netkit sends 10 % more small packets than veth.
- Each extension program costs about 87 cycles per packet.
- On k3s, a pod-to-pod packet costs 21 % fewer cycles than with Cilium as
  configured; through a Service, Cilium is faster.

## Requirements

- Linux 6.7+ with `CONFIG_NETKIT=y`, and iproute2 6.8+
- `jq`, `iptables`, `nsenter`, `flock`, `sysctl`, `sha256sum` and the standard
  CNI plugins (`host-local`; `portmap` for Kubernetes)
- `bpftool` for the bpf datapath; `make`, `clang`, a C compiler and the kernel
  uapi headers to install
- a runtime that uses CNI: containerd, CRI-O or Kubernetes (plain Docker
  doesn't)

`scripts/check-host.sh` checks all of these.

## Quick start

```bash
git clone https://github.com/tariromukute/netkit-simple-cni.git
cd netkit-simple-cni
scripts/check-host.sh     # reports anything this host is missing
sudo make install         # plugins, BPF datapath, default network netkit-network (10.60.0.0/16)
```

Try it with two network namespaces, as root from the repo (`sudo -s` keeps
you there):

```bash
# One plugin's config, with the list's cniVersion and name added
CONF=$(jq -c '.plugins[0] + {cniVersion, name}' /etc/cni/net.d/20-netkit-simple.conflist)

# Call the plugin as a runtime does: CNI_* variables, config on stdin
cni() { CNI_COMMAND=$1 CNI_CONTAINERID=$2 CNI_NETNS=/var/run/netns/$2 CNI_IFNAME=eth0 \
        CNI_PATH=/opt/cni/bin /opt/cni/bin/netkit-simple-cni <<<"$CONF"; }

# Connect two namespaces and ping demo-b from demo-a
ip netns add demo-a && ip netns add demo-b
cni ADD demo-a | jq -c '.ips'
B=$(cni ADD demo-b | jq -r '.ips[0].address | split("/")[0]')
ip netns exec demo-a ping -c 3 "$B"

# Free both, then remove the gateway and iptables rules DEL leaves
cni DEL demo-a; cni DEL demo-b; ip netns del demo-a; ip netns del demo-b
scripts/host-teardown.sh netkit-network
```

For the bpf datapath, set `"datapath": "bpf"` in the network's config
([all keys](docs/configuration.md)). Next steps:
[getting started](docs/getting-started.md) or [Kubernetes](docs/kubernetes.md).

## Documentation

| | |
|---|---|
| [Getting started](docs/getting-started.md) | both datapaths and an extension, by hand |
| [Configuration](docs/configuration.md) | every key and the example networks |
| [Architecture](docs/architecture.md) | what the plugin builds and how the bpf datapath works |
| [Design notes](docs/design.md) | why it is built this way |
| [Extensions](docs/extensions.md) | writing an extension: ABI, manifests, setup hooks, cost |
| [Kubernetes](docs/kubernetes.md) | k3s setup, Services, conformance |
| [Operations](docs/operations.md) | install, inspect, upgrade, tear down, troubleshoot |
| [Performance](docs/performance.md) | against veth, a bridge, OVS and Cilium |

## Known limitations

- IPv4 only; Kubernetes on a single node only.
- **No policy on the bpf fast path.** Container-to-container traffic, and
  container ↔ wire traffic with an uplink, bypasses netfilter: no `FORWARD`
  rules, conntrack or NetworkPolicy. Containers on different bpf networks reach
  each other, and connections from the wire reach containers directly. Policy
  there is the job of extensions; `nk_isolate` is a minimal example.
- With the host datapath, `FORWARD` accepts everything from the subnet: no
  isolation between networks.
- Extensions attach to container pairs, not to the uplink.
- DEL never removes host state (the dummy, the chains, the BPF pins); only
  `scripts/host-teardown.sh` does.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Questions go to GitHub Discussions;
security problems are reported privately, as [SECURITY.md](SECURITY.md)
describes.

## Citing and license

Cite as:

> Mukute, T. (2026). netkit-simple-cni: a minimal, extensible netkit CNI
> plugin. Zenodo. https://doi.org/10.5281/zenodo.25829460

That DOI covers every version and resolves to the latest; v0.1.0 alone is
[10.5281/zenodo.25829461](https://doi.org/10.5281/zenodo.25829461). GitHub's
"Cite this repository" button ([CITATION.cff](CITATION.cff)) gives BibTeX and
APA.

GPL-2.0-only ([LICENSE](LICENSE)). The BPF ABI headers,
[`bpf/nk_abi.h`](bpf/nk_abi.h) and [`bpf/nk_bpf.h`](bpf/nk_bpf.h), are
`GPL-2.0-only OR BSD-2-Clause`
([LICENSES/BSD-2-Clause.txt](LICENSES/BSD-2-Clause.txt)), so extensions outside
this project can use them under either licence.
