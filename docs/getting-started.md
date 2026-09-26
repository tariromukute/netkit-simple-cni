# Getting started: manual testing with network namespaces

No container runtime needed. Run as root from the repo root.

```bash
ip netns add demo-a
ip netns add demo-b

CONF=$(jq -c '.plugins[0] + {cniVersion: .cniVersion, name: .name}' pkg/netkit-simple-cni.conflist)
export CNI_PATH=$PWD/pkg:/opt/cni/bin

for ns in demo-a demo-b; do
  CNI_COMMAND=ADD CNI_CONTAINERID=$ns CNI_NETNS=/var/run/netns/$ns CNI_IFNAME=eth0 \
    pkg/netkit-simple-cni <<<"$CONF" | jq -c '.ips'
done

B=$(ip netns exec demo-b ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
ip netns exec demo-a ping -c 3 "$B"          # container -> container
ip netns exec demo-a ping -c 3 1.1.1.1       # container -> internet (masqueraded)

ip -d link show type netkit                  # the host ends
ip route | grep nk                           # the /32 routes
cat /var/lib/cni/netkit-simple-cni/netkit-network/ports/*.json | jq -c '{port_id, host_ifname, ip}'

for ns in demo-a demo-b; do
  CNI_COMMAND=DEL CNI_CONTAINERID=$ns CNI_NETNS=/var/run/netns/$ns CNI_IFNAME=eth0 \
    pkg/netkit-simple-cni <<<"$CONF"
  ip netns del $ns
done
scripts/host-teardown.sh netkit-network
```

## The same with the bpf datapath

Run `make build` first, then repeat the steps above with a bpf config and point
the plugin at `build/`:

```bash
CONF=$(jq -c '.plugins[0] + {cniVersion: .cniVersion, name: .name, bpfDir: "'$PWD'/build"}' examples/netkit-bpf.conflist)
# ... ADD demo-a and demo-b as above, then:
nstat -n; ip netns exec demo-a ping -c 100 -i 0.01 "$B" >/dev/null; nstat -az IpForwDatagrams   # stays 0
bpftool map dump pinned /sys/fs/bpf/netkit-simple-cni/nk_fwd/maps/nk_endpoints
```

Tear down with `scripts/host-teardown.sh netkit-bpf-network`, which also unpins
the programs once no bpf network is left.

## Adding an extension

A runtime runs the conflist's plugins in order and feeds each the previous
result. By hand, that is netkit-simple-cni, then `netkit-ext` with its
output as `prevResult`:

```bash
EXT='{"cniVersion":"1.0.0","name":"netkit-bpf-network","type":"netkit-ext","bpfDir":"'$PWD'/build","extensions":["nk_isolate"]}'
for ns in demo-a demo-b; do
  group=$([ $ns = demo-a ] && echo 1 || echo 2)
  export CNI_COMMAND=ADD CNI_CONTAINERID=$ns CNI_NETNS=/var/run/netns/$ns CNI_IFNAME=eth0 \
         CNI_ARGS="IgnoreUnknown=1;NK_ISOLATE_GROUP=$group"
  R=$(pkg/netkit-simple-cni <<<"$CONF")
  pkg/netkit-ext <<<"$(jq -c --argjson p "$R" '. + {prevResult: $p}' <<<"$EXT")" >/dev/null
done
unset CNI_COMMAND CNI_CONTAINERID CNI_NETNS CNI_IFNAME CNI_ARGS
ip netns exec demo-a ping -c 2 -W 1 "$B"      # blocked: groups 1 and 2
ls /sys/fs/bpf/netkit-simple-cni/*/links/      # nk_fwd and nk_isolate links per pair
```

For DEL, run `netkit-ext` first, then netkit-simple-cni.

DNS inside a bare netns uses the host's `/etc/resolv.conf`; if that points at
`127.0.0.53` (systemd-resolved), create `/etc/netns/<name>/resolv.conf` with a
reachable resolver. Containers started by nerdctl are not affected.

## Troubleshooting

- `Error: Unknown device type.` — iproute2 < 6.8. Check `ip -V`.
- `RTNETLINK answers: Operation not supported` on `type netkit` — kernel
  without `CONFIG_NETKIT`.
- Set `"logFile"` in the config and read it; every command logs its inputs.
- Containers reach each other but not the internet: check `iptables -S FORWARD`
  shows the `NKCNI-FORWARD` jump *before* Docker's chains, and
  `iptables -t nat -S NKCNI-POSTROUTING`.
