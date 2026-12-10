# Security policy

## Supported versions

Fixes go into `main` and the next release. Only the latest release is
supported.

## Reporting a vulnerability

Please don't open a public issue. Report it privately through GitHub: on the
repository's **Security** tab, choose **Report a vulnerability**
(<https://github.com/tariromukute/netkit-simple-cni/security/advisories/new>).
Include the output of `scripts/check-host.sh`, the network configuration and
the steps that reproduce the problem.

This is a research project maintained on a best-effort basis. Reports are
acknowledged and fixed as quickly as time allows, and the advisory credits the
reporter unless they prefer otherwise.

## Scope

The plugins run as root on every container's ADD, DEL and CHECK, load BPF
programs and change iptables rules. In scope, for example:

- a CNI config, `CNI_ARGS`, container ID or interface name that makes a plugin
  run commands, or write or delete files, that it shouldn't;
- a container reaching traffic, devices or host state that the documentation
  says it can't;
- state files, BPF pins or tools that an unprivileged user can write or
  replace.

## Documented behaviour

These are known limitations, listed in the README, not vulnerabilities:

- With `"datapath": "bpf"`, container-to-container traffic (and
  container-to-wire traffic with an uplink) bypasses netfilter: iptables
  `FORWARD` rules, conntrack and Kubernetes NetworkPolicy don't apply to it.
- Containers on different bpf networks on one host reach each other, and a
  connection opened from behind the uplink reaches the container.
- With `"datapath": "host"`, `FORWARD` accepts everything from the subnet;
  networks are not isolated from each other.

`logFile` is written by root to whatever path the configuration names. Point
it at a root-owned directory such as `/var/log`, not `/tmp`.
