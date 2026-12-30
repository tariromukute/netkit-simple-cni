#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Remove the host state netkit-simple-cni creates.
#
#   host-teardown.sh <network-name>...   tear down the named networks
#   host-teardown.sh --all               tear down every network it knows about
#
# Per network: every recorded port's bpf endpoint/port entries, its links
# (base and extensions), and its device (which takes its /32 route with it);
# the port registry and extension records, the host-local leases, the
# iptables rules tagged with the network name, and the gateway address. The
# shared NKCNI-* chains, the gateway dummy and the pinned BPF objects (base and
# extensions) go only when nothing uses them any more.
#
# Containers still attached lose connectivity. Stop them first.

set -uo pipefail

STATE_ROOT=${NETKIT_CNI_STATE_ROOT:-/var/lib/cni/netkit-simple-cni}
IPAM_ROOT=${NETKIT_CNI_IPAM_ROOT:-/var/lib/cni/networks}
IPT="iptables -w 10"
DEFAULT_BPF_PIN=/sys/fs/bpf/netkit-simple-cni
BPF_PIN=${NETKIT_CNI_BPF_PIN:-$DEFAULT_BPF_PIN}

le32_hex() {
    printf '%02x %02x %02x %02x' $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255))
}

ip_hex() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    printf '%02x %02x %02x %02x' "$a" "$b" "$c" "$d"
}

[ $# -ge 1 ] || { echo "usage: $0 <network>... | --all" >&2; exit 2; }

if [ "$1" = "--all" ]; then
    # Networks only, which ADD marks with network.json before any port record:
    # the port-id counter, the BPF object hashes and extension state (which may
    # have a ports/ of its own) live in the same directory.
    NETWORKS=()
    for dir in "$STATE_ROOT"/*/; do
        [ -f "$dir/network.json" ] || continue
        dir=${dir%/}; NETWORKS+=("${dir##*/}")
    done
else
    NETWORKS=("$@")
fi

delete_tagged_rules() {
    local table=$1 chain=$2 tag=$3 rule
    # Delete by re-issuing each matching rule spec with -D.
    while rule=$($IPT -t "$table" -S "$chain" 2>/dev/null | grep -F -- "--comment \"$tag\"" | head -1) &&
          [ -n "$rule" ]; do
        eval "$IPT -t $table ${rule/-A /-D }"
    done
}

uplinks=()   # "object device bpf_dir" of torn-down networks with an uplink
bpf_dir_seen=""
for net in "${NETWORKS[@]}"; do
    [ -n "$net" ] || continue
    echo "tearing down network '$net'"
    for rec in "$STATE_ROOT/$net"/ports/*.json; do
        [ -f "$rec" ] || continue
        ifname=$(jq -r .host_ifname "$rec")
        if [ "$(jq -r '.datapath // "host"' "$rec")" = bpf ]; then
            obj=$(jq -r '.bpf_object // "nk_fwd"' "$rec"); maps="$BPF_PIN/$obj/maps"
            if [ -d "$maps" ]; then
                addr=$(jq -r .ip "$rec" | cut -d/ -f1)
                bpftool map delete pinned "$maps/nk_endpoints" key hex $(ip_hex "$addr") 2>/dev/null &&
                    echo "  removed bpf endpoint $addr"
                bpftool map delete pinned "$maps/nk_ports" key hex $(le32_hex "$(jq -r .port_id "$rec")") 2>/dev/null
                bpftool map delete pinned "$maps/nk_ifindex" key hex $(le32_hex "$(jq -r .host_ifindex "$rec")") 2>/dev/null
            fi
            rm -f "$BPF_PIN"/*/links/"$ifname"@*      # base and extension links
        fi
        ip link del "$ifname" 2>/dev/null && echo "  removed link $ifname"
    done
    meta="$STATE_ROOT/$net/network.json"
    if [ -f "$meta" ] && [ -n "$(jq -r '.uplink // empty' "$meta")" ]; then
        uplinks+=("$(jq -r '.bpf_object // "nk_fwd"' "$meta") $(jq -r '.uplink' "$meta") $(jq -r '.bpf_dir // "/usr/local/lib/netkit-simple-cni"' "$meta")")
    fi
    [ -f "$meta" ] && bpf_dir_seen=$(jq -r '.bpf_dir // empty' "$meta")
    if [ -f "$meta" ]; then
        gw=$(jq -r .gateway "$meta"); gw_dev=$(jq -r .gateway_device "$meta")
        ip addr del "$gw/32" dev "$gw_dev" 2>/dev/null && echo "  removed $gw from $gw_dev"
        # Not "| grep -q": under pipefail a SIGPIPE would read as "no address"
        # and delete a gateway device still in use.
        if [ -z "$(ip -4 addr show dev "$gw_dev" 2>/dev/null | grep inet)" ] &&
           ip -d -j link show "$gw_dev" 2>/dev/null | jq -e '.[0].linkinfo.info_kind == "dummy"' >/dev/null; then
            ip link del "$gw_dev" && echo "  removed empty gateway device $gw_dev"
        fi
    fi
    rm -rf "${STATE_ROOT:?}/$net"
    rm -rf "${IPAM_ROOT:?}/$net"
    tag="netkit-simple-cni:$net"
    delete_tagged_rules filter NKCNI-FORWARD "$tag"
    delete_tagged_rules nat NKCNI-POSTROUTING "$tag"
done

# Shared chains go only when empty.
for spec in "filter FORWARD NKCNI-FORWARD" "nat POSTROUTING NKCNI-POSTROUTING"; do
    read -r table parent chain <<<"$spec"
    if [ "$($IPT -t "$table" -S "$chain" 2>/dev/null | grep -c '^-A')" = 0 ]; then
        $IPT -t "$table" -D "$parent" -j "$chain" 2>/dev/null
        $IPT -t "$table" -X "$chain" 2>/dev/null && echo "  removed empty chain $table/$chain"
    fi
done

# Pinned BPF programs and maps go when no bpf-datapath network on this pin root
# is left; a record without bpf_pin counts as on the default root.
if [ -d "$BPF_PIN" ]; then
    still_bpf=0
    for meta in "$STATE_ROOT"/*/network.json; do
        [ -f "$meta" ] &&
            jq -e --arg pin "$BPF_PIN" --arg def "$DEFAULT_BPF_PIN" \
                '.datapath == "bpf" and ((.bpf_pin // "") | if . == "" then $def else . end) == $pin' \
                "$meta" >/dev/null && still_bpf=1
    done
    if [ "$still_bpf" = 0 ]; then
        # An uplink's links: unpin and wait for the NIC's hooks to clear
        # (nk-load detach waits), so nothing is left on a device that stays.
        for entry in "${uplinks[@]}"; do
            read -r obj dev bpf_dir <<<"$entry"
            NK_BPF_DIR="$bpf_dir" NK_BPF_PIN="$BPF_PIN" NK_STATE="$STATE_ROOT" \
                "$bpf_dir/nk-load" detach "$obj" "$dev" && echo "  detached $obj from uplink $dev"
        done
        loader_dir=${bpf_dir_seen:-/usr/local/lib/netkit-simple-cni}
        if [ -x "$loader_dir/nk-load" ]; then
            NK_BPF_PIN="$BPF_PIN" NK_STATE="$STATE_ROOT" "$loader_dir/nk-load" unload-all
        else
            rm -rf "$BPF_PIN"; rm -f "$STATE_ROOT/bpf/$(basename "$BPF_PIN")"-*.sha256
        fi
        echo "  removed pinned BPF objects ($BPF_PIN)"
    fi
fi
