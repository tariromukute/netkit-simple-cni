# Getting started: manual testing with network namespaces

No container runtime needed. Run as root from the repo root.

```bash
# One plugin's config, with the list's cniVersion and name added
CONF=$(jq -c '.plugins[0] + {cniVersion, name}' pkg/netkit-simple-cni.conflist)

# Call the plugin as a runtime does: CNI_* variables, config on stdin
cni() { CNI_COMMAND=$1 CNI_CONTAINERID=$2 CNI_NETNS=/var/run/netns/$2 CNI_IFNAME=eth0 \
        CNI_PATH=$PWD/pkg:/opt/cni/bin pkg/netkit-simple-cni <<<"$CONF"; }

# Connect two namespaces and ping demo-b from demo-a
ip netns add demo-a && ip netns add demo-b
cni ADD demo-a | jq -c '.ips'
B=$(cni ADD demo-b | jq -r '.ips[0].address | split("/")[0]')
ip netns exec demo-a ping -c 3 "$B"
ip netns exec demo-a ping -c 3 1.1.1.1       # container -> internet (masqueraded)

ip -d link show type netkit                  # the host ends
ip route | grep 'dev nk'                     # the /32 routes
cat /var/lib/cni/netkit-simple-cni/netkit-network/ports/*.json | jq -c '{port_id, host_ifname, ip}'

# Free both, then remove the gateway and iptables rules DEL leaves
cni DEL demo-a; cni DEL demo-b; ip netns del demo-a; ip netns del demo-b
scripts/host-teardown.sh netkit-network
```

## The same with cnitool

[cnitool](https://github.com/containernetworking/cni/tree/main/cnitool) runs a
network from `/etc/cni/net.d` by name, so it tests what `sudo make install`
installed rather than `pkg/`. It keeps each ADD result and passes it to CHECK
and DEL as `prevResult`, as containerd does. Install it as your user (needs Go):

```bash
go install github.com/containernetworking/cni/cnitool@latest
sudo install "$(go env GOPATH)/bin/cnitool" /usr/local/bin/
```

Then, as root:

```bash
export CNI_PATH=/opt/cni/bin
ip netns add demo-a && ip netns add demo-b
cnitool add netkit-network /var/run/netns/demo-a | jq -c '.ips'
B=$(cnitool add netkit-network /var/run/netns/demo-b | jq -r '.ips[0].address | split("/")[0]')
ip netns exec demo-a ping -c 3 "$B"
cnitool check netkit-network /var/run/netns/demo-a && echo "CHECK ok"

cnitool del netkit-network /var/run/netns/demo-a; cnitool del netkit-network /var/run/netns/demo-b
ip netns del demo-a; ip netns del demo-b
scripts/host-teardown.sh netkit-network
```

## The same with the bpf datapath

Run `make build` first, then repeat the first section's steps with a bpf config
and point the plugin at `build/`:

```bash
CONF=$(jq -c '.plugins[0] + {cniVersion, name, bpfDir: "'$PWD'/build"}' examples/netkit-bpf.conflist)
# ... create demo-a and demo-b and ADD them with cni as above, then:
nstat -n; ip netns exec demo-a ping -c 100 -i 0.01 "$B" >/dev/null; nstat -z IpForwDatagrams    # stays 0
bpftool map dump pinned /sys/fs/bpf/netkit-simple-cni/nk_fwd/maps/nk_endpoints
```

Tear down with `scripts/host-teardown.sh netkit-bpf-network`, which also unpins
the programs once no bpf network is left.

## Adding an extension

A runtime runs the conflist's plugins in order and feeds each the previous
result. By hand, that is netkit-simple-cni, then `netkit-ext` with its
output as `prevResult`. Run this in place of the bpf section's ADD step, on
freshly created demo-a and demo-b:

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

If a step fails, see [Troubleshooting](operations.md#troubleshooting).
