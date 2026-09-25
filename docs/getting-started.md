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
