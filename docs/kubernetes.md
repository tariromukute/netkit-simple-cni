# Kubernetes

netkit-simple-cni works as a Kubernetes pod network. It is tested with k3s
on a single node, and passes the upstream `[sig-network] … [Conformance]`
suite (47 of 47, Kubernetes v1.36.4) with `"datapath": "bpf"`.

Services are left to kube-proxy. The CNI's part is to make sure its BPF fast
path doesn't break them (below).

## Setting up k3s

The files are in [`k8s/`](../k8s/).

```bash
sudo make install                                  # plugins and BPF objects into /opt/cni/bin, /usr/local/lib
curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true sh -

sudo mkdir -p /etc/rancher/k3s /etc/cni/k3s.d /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d
sudo cp k8s/k3s/config.yaml /etc/rancher/k3s/config.yaml
sudo cp k8s/k3s/containerd-cni.toml /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/10-netkit-cni.toml
sudo cp k8s/10-netkit-k8s.conflist /etc/cni/k3s.d/
sudo systemctl start k3s
```

| File | Purpose |
|---|---|
| `k8s/k3s/config.yaml` | k3s without flannel and without its network-policy controller. `cluster-cidr` must match the conflist's subnet. |
| `k8s/k3s/containerd-cni.toml` | Points k3s's containerd at its own CNI config directory, `/etc/cni/k3s.d`. Without it, k3s uses `/etc/cni/net.d` and picks the lexically first config there, whatever that is. |
| `k8s/10-netkit-k8s.conflist` | The pod network: netkit L3, `datapath: bpf`, `host-local` IPAM on 10.42.0.0/16, plus `portmap` for `hostPort`. libcni runs `portmap` for every pod, so `/opt/cni/bin/portmap` must exist. |

A multi-node cluster would need a per-node subnet (the node's `podCIDR`)
and routes between nodes. This plugin doesn't provide either yet.

## Services and the fast path

kube-proxy implements a ClusterIP by DNAT in the host's `PREROUTING`. The
client pod's packet to the ClusterIP misses the endpoint map, so the base
program hands it to the host, where kube-proxy rewrites it to a backend pod.
**The reply is the problem.** When the backend is on the same node, the reply
is addressed to the client pod, which *is* in the endpoint map. The fast path
redirects it straight to the client and skips conntrack's reverse NAT. The
client receives a reply from the backend's address instead of the ClusterIP
and drops it. Without a fix, every same-node service, including cluster DNS,
fails.

The fix is in the CNI. With `"datapath": "bpf"`, each network adds

```
-t nat -A NKCNI-POSTROUTING -s <subnet> -m conntrack --ctstate DNAT -j SNAT --to-source <gateway>
```

A connection from one of its pods that the host DNATed is SNATed to the
network's gateway address. The reply is then addressed to the host, misses the
fast path, and conntrack reverses both translations. Direct pod-to-pod traffic
isn't DNATed, so it keeps the fast path. The rule also covers `hostPort`
(portmap) and any other DNAT.

The cost:

- **Service traffic takes the host stack in both directions**, with iptables
  and conntrack. [performance.md](performance.md#kubernetes-against-cilium)
  measures it against Cilium, which translates at `connect()` and keeps
  service traffic on its fast path.
- **Backends see the gateway as the client** for same-node service traffic.
  kube-proxy's default (`externalTrafficPolicy: Cluster`) already does this
  for NodePort traffic.

## Things that bypass the fast path's assumptions

- **Network policy.** kube-router, k3s's default policy controller, enforces
  policy with iptables in `FORWARD`, which pod-to-pod traffic on the fast path
  never reaches. The k3s config disables it. Policy is a job for an
  extension (see [extensions.md](extensions.md); `nk_isolate` is a minimal
  example), not for iptables.
- **`uplink` with kube-proxy.** The wire path sends a pod's packet straight to
  the NIC when the FIB says the route leaves through the uplink. A ClusterIP
  looked up that way would leave the host before kube-proxy's DNAT. Don't
  configure an `uplink` under kube-proxy, or add a route for the service CIDR
  through another device (e.g. `ip route add 10.43.0.0/16 dev nkgw0`) so the
  FIB lookup doesn't pick the uplink.

## k3s operational notes

- **`k3s-killall.sh` deletes `/var/lib/cni`**, which holds the plugin's port
  records and network metadata, and every iptables rule containing `CNI-`.
  That includes this plugin's `NKCNI-*` chains, for every network on the host.
  Run `scripts/host-teardown.sh netkit-k8s` *before* `k3s-killall.sh`, or the
  gateway dummy and BPF pins are left without the records that describe them.
- **k3s puts its bundled BusyBox tools first in the `PATH`** that plugins
  inherit. The plugins set their own `PATH` for this reason: BusyBox `grep`,
  `ip` and friends lack options they use.

## Conformance

```bash
hydrophone --focus '\[sig-network\].*\[Conformance\]' \
           --conformance-image registry.k8s.io/conformance:v1.36.4 -p 4
```

Result on k3s v1.36.4, one node, `datapath: bpf`: **47 passed, 0 failed**
(7,532 skipped outside the focus).
