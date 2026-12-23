# Performance

netkit-simple-cni against veth, a Linux bridge, Open vSwitch and Cilium,
measured during development on one testbed. Numbers are means with 95 %
confidence intervals over 10 repetitions (12 on Kubernetes); "significant"
means Welch's t-test, p < 0.05. Every experiment has a runnable guide and an
analysis notebook in
[netkit_cni_performance_analysis](https://github.com/5G-PEX/netkit_cni_performance_analysis); each section
below links its experiment.

## Summary

- **Use `"datapath": "bpf"`.** Without BPF, netkit performs like veth, and
  routing through the host is 11–31 % slower than a Linux bridge. With it,
  container-to-container traffic is faster than a bridge (+7.8 % 64 B packets)
  and OVS.
- **netkit's gain is toward the wire:** it sends 10 % more small packets to a
  NIC than veth, about 4 % short of a host process. On one host, veth with the
  same datapath is as fast.
- **An extension costs about 87 cycles (21 ns) per packet per program**, 1.4 %
  of a 64 B packet's cost.
- **On Kubernetes, a pod-to-pod packet costs 21 % fewer cycles than with
  Cilium 1.20** as configured below. Through a ClusterIP Service, Cilium is
  faster, because this plugin leaves Services to kube-proxy.

## Testbed and method

- 2 × Intel Xeon Silver 4509Y, Linux 6.11 (Ubuntu), iproute2 6.10, bpftool
  7.5, and an mlx5 25 GbE NIC whose two ports are joined by a direct-attach
  cable, the second port in a namespace that acts as the remote host. Compared
  with the Linux bridge, Open vSwitch 3.4 (kernel datapath) and Cilium 1.20.2.
- 10 s tests with iperf3 (one TCP stream; UDP with a 64 B payload at an
  unlimited rate) and netperf (TCP_RR, TCP_CRR). Client and server are pinned
  to their own cores, and the NIC's interrupts to others. Only the network
  configuration differs between arms, which run interleaved, 5 repetitions per
  arm in each of two runs.

- UDP rates are what the client sends: the single-threaded iperf3 server drops
  about half of the 64 B packets in every arm.
- Cycles per packet: `perf stat` on the named core over the middle 6 s of a
  test, divided by the packets counted in that window.
- [Without BPF](#without-bpf) and
  [Container to container](#container-to-container-with-the-bpf-datapath) ran
  with the default `schedutil` governor; the rest with the `performance`
  governor and C6 off, which cut run-to-run variation across the wire from
  22–30 % to 3–4 %.
- Each test checked its path: on the bpf arms the host forwarded nothing and
  the BPF redirect counters matched the traffic.

## Without BPF

Container to container on one host; the first three arms route through the
host. [Experiment 01](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/01_phase1-cni-baseline.md).

| | netkit L3 | netkit L2 | veth | Linux bridge | OVS (kernel) |
|---|---|---|---|---|---|
| TCP, one stream (Gbit/s) | 51.8 ± 0.4 | 51.7 ± 0.3 | 51.7 ± 0.3 | 58.1 ± 0.3 | 57.4 ± 0.2 |
| UDP 64 B sent (kpps) | 420 ± 2 | 419 ± 2 | 419 ± 1 | 607 ± 2 | 584 ± 2 |
| TCP_RR (transactions/s) | 41,701 ± 1,101 | 41,067 ± 1,278 | 41,468 ± 1,062 | 46,658 ± 957 | 44,696 ± 2,872 |
| TCP_CRR (connections/s) | 20,780 ± 881 | 20,483 ± 614 | 20,471 ± 613 | 25,678 ± 777 | 24,414 ± 1,208 |

The device alone gives no speedup: netkit and veth are within ±1 % on every
metric, and L3 and L2 within 1.6 %, none of it significant. Host routing is
slower than a bridge: −10.9 % TCP, −30.8 % 64 B packets, −10.6 % TCP_RR and
−19.1 % TCP_CRR. Skipping conntrack for the subnet recovers only a tenth of
that.

## Container to container with the bpf datapath

[Experiment 02](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/02_phase2-bpf-forwarding.md).

| | netkit L3 + bpf | netkit L2 + bpf | veth + bpf | netkit L3, host routing | Linux bridge | OVS (kernel) |
|---|---|---|---|---|---|---|
| TCP, one stream (Gbit/s) | 59.2 ± 0.4 | 58.9 ± 0.3 | 59.8 ± 0.3 | 51.8 ± 0.4 | 58.3 ± 0.2 | 57.4 ± 0.1 |
| UDP 64 B sent (kpps) | 654 ± 2 | 650 ± 2 | 686 ± 2 | 421 ± 2 | 607 ± 1 | 583 ± 1 |
| TCP_RR (transactions/s) | 47,327 ± 1,091 | 47,008 ± 1,609 | 46,968 ± 1,083 | 40,863 ± 2,722 | 46,462 ± 1,021 | 45,746 ± 1,321 |
| TCP_CRR (connections/s) | 26,758 ± 1,075 | 26,772 ± 1,269 | 26,604 ± 749 | 20,720 ± 927 | 25,716 ± 946 | 25,462 ± 644 |

- **Against host routing** (netkit L3): +14.3 % TCP, +55.6 % 64 B packets,
  +15.8 % TCP_RR, +29.1 % TCP_CRR, all significant.
- **Against the bridge:** +1.6 % TCP and +7.8 % 64 B packets; TCP_RR and
  TCP_CRR level. Against OVS: +3.1 % TCP, +12.3 % 64 B packets.
- **L2 mode costs under 1 %** of the packet rate: the MAC rewrite, about 11 ns
  per packet.
- **veth is level, or slightly ahead:** netkit L2 sends 5.4 % fewer 64 B
  packets than veth and 1.5 % less TCP. On one host the device makes no case
  for netkit.

## Container to wire

The container exchanges traffic with the remote namespace across the 25 GbE
link. "Host process" is the same client in the host namespace. Cycles are
counted on the core that does the work: the container's core when sending, the
NIC's interrupt core when receiving. Experiments
[03](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/03_phase2-wire.md) (rates) and
[04](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/04_phase2-wire-rxcost.md) (cycles).

| | netkit L3 + bpf | veth + bpf | veth + bpf, `peerRedirect: false` | netkit L3, host routing | Linux bridge | host process |
|---|---|---|---|---|---|---|
| UDP 64 B sent (kpps) | 770 ± 8 | 697 ± 2 | 699 ± 2 | 521 ± 1 | 488 ± 2 | 803 ± 8 |
| TCP (Gbit/s) | 23.0 ± 0.7 | 23.5 ± 0.0 | 23.5 ± 0.2 | 17.7 ± 0.4 | 16.3 ± 0.4 | 22.6 ± 0.7 |
| TCP_RR (transactions/s) | 29,080 ± 187 | 29,052 ± 135 | 27,734 ± 1,147 | 26,322 ± 885 | 26,023 ± 967 | 28,820 ± 409 |
| TCP_CRR (connections/s) | 8,052 ± 454 | 8,003 ± 426 | 7,413 ± 155 | 7,300 ± 256 | 7,225 ± 121 | 7,673 ± 143 |
| cycles per 64 B packet, send | 5,184 ± 51 | 5,701 ± 15 | 5,698 ± 16 | 7,641 ± 18 | 8,162 ± 31 | 4,988 ± 35 |
| cycles per 64 B packet, receive | 2,663 ± 34 | 2,682 ± 26 | 2,898 ± 26 | 4,517 ± 35 | 4,875 ± 30 | 3,128 ± 21 |

- **netkit sends 10.4 % more 64 B packets than veth, at 9.1 % fewer cycles.**
  Its program runs in the container's transmit path and goes straight to the
  NIC; veth's runs only after a backlog pass on the host side.
- **A bpf container is nearly as fast as a host process:** 4.1 % fewer 64 B
  packets and 3.9 % more cycles to send; TCP_RR and TCP_CRR level.
- **Against host routing:** +48 % 64 B packets, 23.0 against 17.7 Gbit/s TCP,
  +10.5 % TCP_RR, +10.3 % TCP_CRR, and host routing costs 70 % more cycles to
  receive.
- **Receiving costs the same on netkit and veth:** both are delivered by
  `bpf_redirect_peer()` from the NIC's tc ingress. Without the peer redirect a
  packet costs 216 cycles (8 %) more; with it, veth gains 4.8 % TCP_RR and
  8.0 % TCP_CRR.
  Receiving into a bpf container is 15 % cheaper than into a host process,
  whose namespace carried Docker's netfilter rules.
- Traffic from the wire into the container is limited by the remote sender or
  the link for every arm except the bridge, so it is compared by receive
  cycles only.

## Extension cost

Container to container, netkit L3 with the bpf datapath, with 0–8 empty
extensions (`nk_null`) or the `nk_isolate` policy extension in front of the
base program. Cycles are counted on the sending core, which runs the
extensions, the base program, the redirect and the receive.
[Experiment 05](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/05_extension-cost.md).

| | base only | + 1 `nk_null` | + 2 | + 4 | + 8 | + `nk_isolate` |
|---|---|---|---|---|---|---|
| cycles per 64 B packet | 6,074 ± 29 | 6,192 ± 16 | 6,307 ± 17 | 6,464 ± 37 | 6,785 ± 21 | 6,525 ± 22 |
| UDP 64 B sent (kpps) | 671 ± 3 | 658 ± 2 | 646 ± 2 | 631 ± 3 | 600 ± 2 | 625 ± 2 |
| TCP, one stream (Gbit/s) | 59.3 ± 0.2 | 59.0 ± 0.2 | 58.7 ± 0.1 | 58.5 ± 0.1 | 57.8 ± 0.1 | 58.4 ± 0.2 |
| TCP_RR (transactions/s) | 49,827 ± 1,064 | 49,430 ± 437 | 49,696 ± 776 | 49,051 ± 541 | 49,663 ± 1,429 | 49,597 ± 1,171 |

- **Each program costs 87 cycles (21 ns at 4.1 GHz) per packet**, fitted over
  0–8 programs (r² = 0.975). One `nk_null` adds 118 ± 33 cycles (+1.9 %); on a
  veth pair's tcx hook, 105 ± 25 (+1.8 %).
- **Each program adds one indirect call and one branch misprediction per
  packet**, because bpf_mprog calls every program on a hook from the same call
  site. The counters don't show how much of the 87 cycles the misprediction
  accounts for. [extensions.md](extensions.md#cost-and-how-to-keep-it-down)
  explains how to keep the cost down.
- **`nk_isolate`**, four map lookups per packet, costs 451 ± 37 cycles
  (+7.4 %) and 1.5 % of TCP throughput. TCP_RR doesn't change in any arm
  (within 1.6 %, not significant).

## Kubernetes: against Cilium

Single-node k3s v1.36.4, each CNI on netkit and on veth, each arm deployed four
times on a wiped node with three repetitions per deployment
([experiment 06](https://github.com/5G-PEX/netkit_cni_performance_analysis/blob/main/experiments/06_k8s-cilium.md)):

- **netkit-simple-cni:** bpf datapath, Services through kube-proxy (iptables).
- **Cilium 1.20.2**, as its documentation recommends for performance:
  kube-proxy replacement with socket-level load balancing, native routing, BPF
  host routing and BPF masquerade, default policy enforcement, Hubble off.

| | this plugin, netkit | this plugin, veth | Cilium, netkit | Cilium, veth |
|---|---|---|---|---|
| **Pod to pod** | | | | |
| cycles per 64 B packet | 6,159 ± 33 | 5,909 ± 26 | 7,779 ± 149 | 7,395 ± 17 |
| UDP 64 B sent (kpps) | 657 ± 4 | 686 ± 2 | 499 ± 11 | 529 ± 5 |
| TCP, one stream (Gbit/s) | 59.0 ± 0.3 | 59.7 ± 0.3 | 52.5 ± 0.3 | 53.7 ± 0.3 |
| TCP_RR (transactions/s) | 50,600 ± 3,282 | 49,682 ± 823 | 46,579 ± 140 | 46,756 ± 108 |
| TCP_CRR (connections/s) | 29,956 ± 238 | 30,264 ± 185 | 24,649 ± 243 | 25,021 ± 277 |
| **Pod to ClusterIP Service** | | | | |
| cycles per 64 B packet | 11,572 ± 42 | 11,684 ± 49 | 7,765 ± 140 | 7,405 ± 19 |
| UDP 64 B sent (kpps) | 350 ± 1 | 346 ± 2 | 499 ± 12 | 529 ± 4 |
| TCP, one stream (Gbit/s) | 45.6 ± 0.1 | 45.6 ± 0.2 | 52.6 ± 0.3 | 53.9 ± 0.3 |
| TCP_RR (transactions/s) | 41,039 ± 106 | 40,776 ± 75 | 46,525 ± 152 | 46,619 ± 135 |
| TCP_CRR (connections/s) | 19,321 ± 491 | 19,714 ± 74 | 24,366 ± 237 | 24,674 ± 277 |

- **Pod to pod, this plugin uses 21 % fewer cycles per packet** (−20.8 % on
  netkit, −20.1 % on veth) and 27 % fewer instructions, and leads by 11–12 %
  TCP, 21–22 % TCP_CRR and 6–9 % TCP_RR.
- **Through a Service, Cilium leads:** this plugin has −12 % TCP_RR, −21 %
  TCP_CRR, −13 % TCP and −30 % 64 B packets. Cilium translates the Service
  address once, at `connect()`; here every packet crosses kube-proxy's DNAT, the
  plugin's SNAT and conntrack in both directions
  ([why](kubernetes.md#services-and-the-fast-path)), +88 % cycles over pod to
  pod.
- **netkit costs 4.2 % more cycles than veth** with this plugin, and 5.2 % more
  with Cilium, as [on one host](#container-to-container-with-the-bpf-datapath).
- The 47 Kubernetes [sig-network conformance tests](kubernetes.md#conformance)
  pass.

Caveats:

- This compares the two systems as configured, not individual features.
  Cilium's per-packet program does more (identity, policy, connection
  tracking, metrics); this plugin's does one lookup and a redirect.
- Cilium's benchmark cores ran at 3.91–3.93 GHz against 4.06–4.07 GHz for this
  plugin, a lower all-core turbo while Cilium's agent and Envoy were busy.
  Cycles per packet don't depend on the clock; packet and transaction rates do,
  by about 4 %.
- One repetition of this plugin on netkit reached 66,941 TCP_RR. Without its
  deployment, the pod-to-pod TCP_RR lead over Cilium on netkit is +5.6 % rather
  than +8.6 %.

## Which code was measured

Development builds before v0.1.0. [Extension cost](#extension-cost) and
[Kubernetes](#kubernetes-against-cilium) ran the BPF programs that v0.1.0
ships; the other sections ran earlier builds of the same datapath. The
[guides](https://github.com/5G-PEX/netkit_cni_performance_analysis#experiments) give each experiment's exact
procedure, and run with [Runme](https://runme.dev).
