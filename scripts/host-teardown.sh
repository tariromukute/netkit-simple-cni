#!/bin/bash
# Remove the host state netkit-simple-cni creates.
#
#   host-teardown.sh <network-name>...   tear down the named networks
#   host-teardown.sh --all               tear down every network it knows about
#
# Per network: every recorded port's link (which takes its /32 route with it),
# the port registry, the host-local leases, the iptables rules tagged with the
# network name, and the gateway address. The shared NKCNI-* chains and the
# gateway dummy go only when nothing uses them any more.
#
# Containers still attached lose connectivity. Stop them first.

set -uo pipefail

STATE_ROOT=${NETKIT_CNI_STATE_ROOT:-/var/lib/cni/netkit-simple-cni}
IPAM_ROOT=${NETKIT_CNI_IPAM_ROOT:-/var/lib/cni/networks}
IPT="iptables -w 10"

[ $# -ge 1 ] || { echo "usage: $0 <network>... | --all" >&2; exit 2; }

if [ "$1" = "--all" ]; then
    mapfile -t NETWORKS < <(ls "$STATE_ROOT" 2>/dev/null)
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

for net in "${NETWORKS[@]}"; do
    [ -n "$net" ] || continue
    echo "tearing down network '$net'"
    for rec in "$STATE_ROOT/$net"/ports/*.json; do
        [ -f "$rec" ] || continue
        ifname=$(jq -r .host_ifname "$rec")
        ip link del "$ifname" 2>/dev/null && echo "  removed link $ifname"
    done
    meta="$STATE_ROOT/$net/network.json"
    if [ -f "$meta" ]; then
        gw=$(jq -r .gateway "$meta"); gw_dev=$(jq -r .gateway_device "$meta")
        ip addr del "$gw/32" dev "$gw_dev" 2>/dev/null && echo "  removed $gw from $gw_dev"
        if ! ip -4 addr show dev "$gw_dev" 2>/dev/null | grep -q inet &&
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
