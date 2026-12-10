# Contributing

Thanks for your interest in netkit-simple-cni. It is a research prototype,
maintained on a best-effort basis: issues and pull requests are welcome and
are answered as time allows.

## Questions, bugs and ideas

- **Questions** (how to use it, whether it supports something): GitHub
  Discussions.
- **Bugs:** open an issue with the bug-report form. It asks for the output of
  `scripts/check-host.sh`, the network's conflist and the plugin log (set
  `"logFile"` in the plugin config).
- **Ideas and larger changes:** open an issue first, so the approach is agreed
  before you write the code. Many features fit better as an
  [extension](docs/extensions.md) than as a change to the base plugin.
- **Security problems:** report them privately; see [SECURITY.md](SECURITY.md).

## Development setup

You need a host that passes `scripts/check-host.sh`, plus `shellcheck`. The
test suites also use `python3`, `bc`, `curl` and `iperf3`, `make test-nerdctl`
needs nerdctl, and the tests ping the internet.

**Use a VM or a machine you can spare.** The plugins and their tests run as
root and change host networking: they enable `net.ipv4.ip_forward`, add
iptables chains, create devices and pin BPF programs. `make test` and
`make test-extensions` use `build/` and their own BPF pin directory;
`make test-nerdctl` installs the plugins and examples first. All suites share
the plugin's state directory, port-id counter and iptables chains with any
installed network.

```bash
make build      # BPF objects, manifests, setup hooks, nk-attach and nk-load into build/
shellcheck -S warning pkg/netkit-simple-cni pkg/netkit-ext tools/nk-load \
    scripts/*.sh tests/*.sh extensions/*/*-setup
```

## Tests

```bash
sudo make test             # netns suite, all seven configs, 100 ADD/DEL cycles each
sudo make test-extensions  # the netns suite with nk_null in front, plus the nk_isolate suite
sudo make test-nerdctl     # through nerdctl: run, --ip, DNS, restart, 8 parallel starts
```

`tests/netns-acceptance.sh` drives the plugins directly with network
namespaces, and gives every config a stand-in uplink (a veth pair to a
"remote" namespace), so the wire path is tested without a NIC. With
`EXTENSIONS="…"` it chains `netkit-ext` into every ADD/DEL/CHECK: an extension
conforms if the suite still passes. `tests/isolate-acceptance.sh` checks
`nk_isolate`'s policy, and `tests/nerdctl-acceptance.sh [network]` goes
through containerd (`netkit-network` by default; pass
`netkit-bpf-isolate-network` for the chained plugin).

The netns suite fails on any leaked link, lease, port record, map entry or
link pin. When `iperf3` is installed, it also checks which engine carried a
container-to-container transfer: `host` must show the host IP-forwarding it;
`bpf` must show host forwarding flat and the BPF redirect counter rising. The
isolate and nerdctl suites check less; see their scripts.

## Pull requests

- Keep a pull request to one change. Behaviour changes come with a test in the
  acceptance suites.
- Commit subjects follow [Conventional Commits](https://www.conventionalcommits.org/)
  (`feat:`, `fix:`, `docs:`, `test:`, `refactor:`, `chore:`), and the body
  says why.
- Update the docs in the same pull request when behaviour or configuration
  changes.
- CI runs shellcheck, the build, JSON validation and a link check on the docs.
  It can't run the acceptance suites, which need root and a kernel with
  netkit, so say in the pull request which suites you ran and on which kernel.
- The map layouts, names and pin paths of extension ABI 1 don't change
  ([stability](docs/extensions.md#stability)). A change that needs them to is
  ABI 2: open an issue first.

## Licensing

By contributing, you agree that your contribution is licensed under the
project's licence: GPL-2.0-only, and `GPL-2.0-only OR BSD-2-Clause` for
`bpf/nk_abi.h` and `bpf/nk_bpf.h`. New source files start with an SPDX line,
for example `# SPDX-License-Identifier: GPL-2.0-only`.
