#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Checks whether this host can run netkit-simple-cni and prints the versions a
# bug report needs. Read-only, and needs no root.
#
# Usage: scripts/check-host.sh
# Exit status: 0 when everything the host datapath needs is present, 1 when
# something is missing. What only "datapath": "bpf" or the build needs is
# reported as a warning and does not change the exit status.

set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

CNI_BIN_DIR=${CNI_PATH:-/opt/cni/bin}
LIB_DIR=/usr/local/lib/netkit-simple-cni
SRC_DIR=$(cd "$(dirname "$0")/.." && pwd)

missing=0
ok()      { printf '  ok       %s\n' "$*"; }
warn()    { printf '  warning  %s\n' "$*"; }
miss()    { printf '  MISSING  %s\n' "$*"; missing=1; }
info()    { printf '  -        %s\n' "$*"; }
section() { printf '\n%s\n' "$*"; }
have()    { command -v "$1" >/dev/null 2>&1; }

# True when dotted version $1 >= $2.
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

section "Kernel"
kernel=$(uname -r)
kver=${kernel%%-*}
if version_ge "$kver" 6.7; then
    ok "Linux $kernel (netkit needs 6.7 or later; tested on 6.11)"
else
    miss "Linux $kernel: netkit needs 6.7 or later"
fi

if [ -r "/boot/config-$kernel" ]; then
    netkit_cfg=$(grep '^CONFIG_NETKIT=' "/boot/config-$kernel")
elif [ -r /proc/config.gz ]; then
    netkit_cfg=$(zgrep '^CONFIG_NETKIT=' /proc/config.gz)
else
    netkit_cfg=unknown
fi
case $netkit_cfg in
    CONFIG_NETKIT=y) ok "CONFIG_NETKIT=y" ;;
    unknown)         warn "kernel config not readable; check CONFIG_NETKIT=y by hand" ;;
    *)               miss "CONFIG_NETKIT=y (the kernel is built without netkit)" ;;
esac

section "Tools the plugin runs"
if have ip; then
    iproute=$(ip -V 2>/dev/null | sed -n 's/.*iproute2-\([0-9][0-9.]*\).*/\1/p')
    if [ -n "$iproute" ] && version_ge "$iproute" 6.8; then
        ok "iproute2 $iproute"
    else
        miss "iproute2 6.8 or later for 'ip link add type netkit' (found: $(ip -V 2>/dev/null))"
    fi
else
    miss "ip (iproute2 6.8 or later)"
fi
for tool in jq iptables nsenter flock sysctl sha256sum; do
    if have "$tool"; then
        case $tool in
            jq|iptables) ok "$tool ($("$tool" --version 2>/dev/null | head -n1))" ;;
            *)           ok "$tool" ;;
        esac
    else
        miss "$tool"
    fi
done
if [ -x "$CNI_BIN_DIR/host-local" ]; then
    ok "host-local IPAM plugin in $CNI_BIN_DIR"
else
    miss "host-local IPAM plugin in $CNI_BIN_DIR (the standard CNI plugins)"
fi
if [ -x "$CNI_BIN_DIR/portmap" ]; then
    ok "portmap plugin in $CNI_BIN_DIR"
else
    info "no portmap plugin in $CNI_BIN_DIR (Kubernetes needs it: the k8s conflist chains it)"
fi

section "datapath: bpf"
if have bpftool; then
    bpftool_version=$(bpftool version 2>/dev/null | head -n1)
    if [ -n "$bpftool_version" ]; then
        ok "$bpftool_version"
    else
        warn "bpftool is on the PATH but does not run (on Ubuntu, install linux-tools-$kernel)"
    fi
else
    warn "bpftool (the bpf datapath loads its programs with it)"
fi

section "Building (make install)"
for tool in make clang cc; do
    if have "$tool"; then ok "$tool"; else warn "$tool"; fi
done
# nk_fwd and nk-attach need the netkit attach types from the 6.7 uapi headers.
if grep -qs BPF_NETKIT_PEER /usr/include/linux/bpf.h; then
    ok "kernel uapi headers with netkit support"
else
    warn "kernel uapi headers from 6.7 or later (linux-libc-dev or kernel-headers)"
fi

section "netkit-simple-cni"
if git -C "$SRC_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    info "source: $(git -C "$SRC_DIR" describe --tags --always --dirty 2>/dev/null)"
fi
if [ -x "$CNI_BIN_DIR/netkit-simple-cni" ]; then
    installed=$(sha256sum "$CNI_BIN_DIR/netkit-simple-cni" | cut -d' ' -f1)
    if [ -r "$SRC_DIR/pkg/netkit-simple-cni" ]; then
        source_sum=$(sha256sum "$SRC_DIR/pkg/netkit-simple-cni" | cut -d' ' -f1)
        if [ "$installed" = "$source_sum" ]; then
            info "installed plugin matches this source tree"
        else
            info "installed plugin differs from this source tree (run 'sudo make install')"
        fi
    fi
    info "installed: $CNI_BIN_DIR/netkit-simple-cni (sha256 ${installed:0:12})"
else
    info "not installed in $CNI_BIN_DIR (run 'sudo make install')"
fi
if [ -r "$LIB_DIR/nk_fwd.bpf.o" ]; then
    info "BPF datapath installed in $LIB_DIR"
fi

section "Container runtimes found"
found=0
for tool in nerdctl containerd crio k3s kubelet; do
    if have "$tool"; then
        info "$tool: $("$tool" --version 2>/dev/null | head -n1)"
        found=1
    fi
done
[ "$found" = 1 ] || info "none on the PATH"

echo
if [ "$missing" = 0 ]; then
    echo "This host has everything the plugin needs."
else
    echo "Something the plugin needs is missing (see MISSING above)."
fi
exit "$missing"
