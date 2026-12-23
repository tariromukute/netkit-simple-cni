# Operations

Installing, inspecting, upgrading and tearing down. Run
`scripts/check-host.sh` first: it reports anything the host is missing.

## Install and uninstall

```bash
sudo make install            # plugins, BPF datapath, extensions, default network
sudo make install-examples   # also the example networks
sudo make uninstall          # remove what both targets installed
```

The plugins go to `/opt/cni/bin`, the BPF objects and tools to
`/usr/local/lib/netkit-simple-cni/`, and the default network
(`netkit-network`, 10.60.0.0/16) to `/etc/cni/net.d/20-netkit-simple.conflist`.
A runtime that takes the lexically first file there, as containerd does for
Kubernetes, may pick it up: on a node that runs another CNI, check that
directory. [kubernetes.md](kubernetes.md) gives k3s a directory of its own.

## Inspect the bpf datapath

```bash
P=/sys/fs/bpf/netkit-simple-cni/nk_fwd
bpftool map dump pinned $P/maps/nk_endpoints                              # who is local
bpftool map dump pinned $P/maps/nk_stats                                  # per-CPU counters
ls $P/links                                                               # what is attached where
/usr/local/lib/netkit-simple-cni/nk-attach query nk1a2b3c4d netkit_peer   # program ids on a hook, in order
nstat -az IpForwDatagrams                                                  # should not move for container <-> container
```

The maps and counter indices are described in
[architecture.md](architecture.md#maps), the port records in
[the port registry](architecture.md#the-port-registry).

## Logs

Set `"logFile"`, for example `/var/log/netkit-simple-cni.log`.
netkit-simple-cni then logs every command's inputs and what it did;
`netkit-ext`, with its own `logFile`, logs its errors and the extensions it
attached.

## Upgrade

The plugin refuses to load a BPF build different from the one already loaded.
After installing a new version, stop the containers on bpf networks and
[tear down](#tear-down) before starting new ones. After a reboot nothing is
pinned, and the next ADD loads the installed build.

## Tear down

```bash
sudo scripts/host-teardown.sh netkit-network   # one network
sudo make teardown                              # everything
```

Stop the containers first. Teardown removes the network's map entries, links,
records, leases and iptables rules, and, once nothing uses them, the shared
chains, the dummy, the uplink link and the BPF pins. DEL never removes this
host state; only teardown does, as with the standard `bridge` plugin.

## Troubleshooting

- `Garbage instead of arguments "mode …"` on `type netkit`: iproute2 is too old
  for netkit. Check `ip -V` (6.8 or later).
- `Error: Unknown device type.` or `RTNETLINK answers: Operation not
  supported`: the kernel has no netkit (older than 6.7, or built without
  `CONFIG_NETKIT`).
- Containers reach each other but not the internet: `iptables -S FORWARD` must
  show the `NKCNI-FORWARD` jump before Docker's chains; also check
  `iptables -t nat -S NKCNI-POSTROUTING`.
- ADD fails after an upgrade: a different BPF build is still loaded; see
  [Upgrade](#upgrade).
- On k3s, `k3s-killall.sh` deletes the plugin's records; see
  [kubernetes.md](kubernetes.md#k3s-operational-notes).

Otherwise, set `logFile` and read the log. If that doesn't help, open an issue
with the bug-report form.
