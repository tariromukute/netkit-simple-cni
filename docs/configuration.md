# Configuration

A network is a CNI conflist in the runtime's configuration directory, usually
`/etc/cni/net.d`. `netkit-simple-cni` comes first; `netkit-ext` may follow it
to attach [extensions](extensions.md).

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
    "logFile": "/var/log/netkit-simple-cni.log",
    "ipam": { "type": "host-local", "subnet": "10.60.0.0/16", "gateway": "10.60.0.1" }
  }]
}
```

## netkit-simple-cni

| Key | Default | Meaning |
|---|---|---|
| `datapath` | `host` | `host`: the host routes between containers. `bpf`: BPF redirects between them, faster than a bridge ([performance](performance.md)), but container-to-container traffic then skips netfilter (`FORWARD` rules, conntrack). Needs `bpftool`. |
| `mode` | `l3` | `l3`: no ARP, no MACs. `l2`: Ethernet and ARP; the host answers for the gateway and, by proxy ARP, for other containers. Use `l2` only if something needs Ethernet. |
| `device` | `netkit` | `veth` builds the same topology on a veth pair, for comparison. Needs `mode: l2`. |
| `gatewayDevice` | `nkgw0` | dummy device holding the gateway `/32`; shared by the networks that name it |
| `ipMasq` | `true` | masquerade traffic leaving the subnet |
| `mtu` | kernel default | MTU of both ends of the pair |
| `bpfDir` | `/usr/local/lib/netkit-simple-cni` | where the BPF objects, manifests and tools are |
| `bpfObject` | `nk_fwd` | bpf only: the base datapath. Replace it only with an object that implements the [ABI](extensions.md#replacing-the-base-datapath). |
| `uplink` | none | bpf only: a NIC whose container traffic skips the host stack ([the uplink](architecture.md#the-uplink-container--wire)). One per host. The far side must route the container subnets back; not under kube-proxy ([why](kubernetes.md#things-that-bypass-the-fast-paths-assumptions)). |
| `peerRedirect` | `true` | bpf only, for comparison: `false` delivers with `bpf_redirect()` instead of `bpf_redirect_peer()` |
| `logFile` | none | append debug logs here; written as root, so use a root-owned directory such as `/var/log` |

The `ipam` block goes to the IPAM plugin it names, which must be on `CNI_PATH`;
the examples use `host-local`. IPv4 only. Static IPs come from `IP=` in
`CNI_ARGS` (nerdctl `--ip`) and are reserved through IPAM; an `IP=` outside
the subnet is ignored ([why](design.md#nerdctl-and-foreign-static-ips)).

## netkit-ext

| Key | Meaning |
|---|---|
| `extensions` | extension manifest names, in order. Required. |
| `bpfDir` | as above; must match the base plugin's |
| `logFile` | append debug logs here |
| anything else | passed to the extensions' setup hooks on stdin, such as `isolate.group` for `nk_isolate` |

## Example networks

`sudo make install-examples` installs these next to the default network:

| File in [`examples/`](../examples/) | Device, mode, datapath | Subnet |
|---|---|---|
| `netkit-l2.conflist` | netkit L2, host | 10.61.0.0/16 |
| `veth-routed.conflist` | veth, host | 10.62.0.0/16 |
| `netkit-bpf.conflist` | netkit L3, bpf | 10.63.0.0/16 |
| `netkit-l2-bpf.conflist` | netkit L2, bpf | 10.64.0.0/16 |
| `veth-bpf.conflist` | veth, bpf | 10.65.0.0/16 |
| `veth-bpf-nopeer.conflist` | veth, bpf, `peerRedirect: false` | 10.66.0.0/16 |
| `netkit-bpf-isolate.conflist` | netkit L3, bpf, with `nk_isolate` | 10.67.0.0/16 |

Each network is named after its file, for example `netkit-bpf-network`.
