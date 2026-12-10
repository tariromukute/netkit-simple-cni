#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Acceptance suite through a real container runtime (nerdctl/containerd):
# addressing, DNS, restart, and concurrent ADD/DEL. For a `"datapath": "bpf"`
# network it also checks that container <-> container traffic bypasses host IP
# forwarding and that no endpoint outlives its container. For a network that
# chains netkit-ext (e.g. netkit-bpf-isolate-network) it checks that the
# runtime hands the prevResult on, that the extensions are linked in front of
# the base program, and that their links and records go with the container.
#
#   tests/nerdctl-acceptance.sh [network] [image] [parallel]
#
# Installs the plugin and configs from this checkout. Must run as root.

set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
NET=${1:-netkit-network}
IMAGE=${2:-tariromukute/iperf3}
PARALLEL=${3:-8}
STATE_ROOT=/var/lib/cni/netkit-simple-cni
IPAM_ROOT=/var/lib/cni/networks

PASS=0; FAIL=0
pass() { echo "  PASS  $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $*"; FAIL=$((FAIL + 1)); }
check() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }

run() { nerdctl run -d --net "$NET" "$@" "$IMAGE" sh -c "sleep infinity"; }
cip() { nerdctl exec "$1" ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1; }

NAMES=(nkt-a nkt-b)
for i in $(seq 1 "$PARALLEL"); do NAMES+=("nkt-p$i"); done
cleanup() { nerdctl rm -f "${NAMES[@]}" >/dev/null 2>&1; }
trap cleanup EXIT

leaks() {
    local records leases links
    records=$(find "$STATE_ROOT/$NET/ports" -name '*.json' 2>/dev/null | wc -l)
    leases=$(find "$IPAM_ROOT/$NET" -type f ! -name lock ! -name 'last_reserved_ip*' 2>/dev/null | wc -l)
    links=$(ip -o link show | grep -cE '^[0-9]+: (nk|vt)[0-9a-f]{8}[@:]')
    echo "$records $leases $links"
}

make -C "$REPO" install-examples >/dev/null
CONFLIST_FILE=$(grep -l "\"name\": \"$NET\"" /etc/cni/net.d/*.conflist | head -1)
CONF=$(jq -c '.plugins[0]' "$CONFLIST_FILE")
EXTS=$(jq -r '[.plugins[] | select(.type == "netkit-ext") | .extensions[]] | join(" ")' "$CONFLIST_FILE")
SUBNET=$(jq -r .ipam.subnet <<<"$CONF")
GATEWAY=$(jq -r .ipam.gateway <<<"$CONF")
STATIC=$(awk -F. '{printf "%s.%s.0.150", $1, $2}' <<<"${SUBNET%/*}")
DATAPATH=$(jq -r '.datapath // "host"' <<<"$CONF")
BPF_PIN=/sys/fs/bpf/netkit-simple-cni
cleanup

fwd_count() { nstat -az IpForwDatagrams | awk '/IpForwDatagrams/ {print $2}'; }
endpoints_in_subnet() {
    local a b
    IFS=. read -r a b _ _ <<<"${SUBNET%/*}"
    [ -e "$BPF_PIN/nk_fwd/maps/nk_endpoints" ] || { echo 0; return; }
    bpftool map dump pinned "$BPF_PIN/nk_fwd/maps/nk_endpoints" -j |
        jq --arg a "$(printf '0x%02x' "$a")" --arg b "$(printf '0x%02x' "$b")" \
           '[.[] | select(.key[0] == $a and .key[1] == $b)] | length'
}

ext_links() { find "$BPF_PIN" -path '*/links/*' ! -path '*/nk_fwd/*' 2>/dev/null | wc -l; }

echo "== nerdctl acceptance: $NET ($SUBNET, datapath=$DATAPATH${EXTS:+ extensions=$EXTS}) image=$IMAGE"
check "network visible to nerdctl" bash -c "nerdctl network ls | grep -qw '$NET'"
BASE=$(leaks)

echo "-- run"
check "container a starts"                    run --name nkt-a
check "container b starts with --ip $STATIC"  run --name nkt-b --ip "$STATIC"
A=$(cip nkt-a); B=$(cip nkt-b)
echo "     a=$A b=$B"
check "a got an address in $SUBNET" python3 -c "import ipaddress,sys; sys.exit(ipaddress.ip_address('$A') not in ipaddress.ip_network('$SUBNET'))"
check "b got the static address"    test "$B" = "$STATIC"
check "a has a default route via $GATEWAY" bash -c "nerdctl exec nkt-a ip route show default | grep -q 'via $GATEWAY'"

if [ -n "$EXTS" ]; then
    HOST_A=$(jq -r .host_ifname "$STATE_ROOT/$NET/ports/"*"$(nerdctl inspect -f '{{.ID}}' nkt-a)"*.json)
    HOOK=$(jq -r 'if (.device // "netkit") == "veth" then "tcx_ingress" else "netkit_peer" end' <<<"$CONF")
    for e in $EXTS; do
        check "extension $e linked on a's port" bash -c "ls $BPF_PIN/$e/links/$HOST_A@* >/dev/null"
    done
    BASE_PROG=$( [ "$HOOK" = tcx_ingress ] && echo nk_ingress || echo nk_peer )
    BASE_ID=$(bpftool prog show pinned "$BPF_PIN/nk_fwd/progs/$BASE_PROG" -j | jq .id)
    ORDER=$(/usr/local/lib/netkit-simple-cni/nk-attach query "$HOST_A" "$HOOK")
    check "extensions run before the base program ($(echo $ORDER))" \
        bash -c "[ $(wc -l <<<"$ORDER") -eq $(( $(wc -w <<<"$EXTS") + 1 )) ] && [ $(tail -1 <<<"$ORDER") = $BASE_ID ]"
    check "extension record written" test -n "$(ls "$STATE_ROOT/$NET/ext/" 2>/dev/null)"
fi

echo "-- connectivity"
check "a -> b ping"           nerdctl exec nkt-a ping -c 3 -i 0.2 -W 1 "$B"
check "a -> gateway ping"     nerdctl exec nkt-a ping -c 3 -i 0.2 -W 1 "$GATEWAY"
check "host -> a ping"        ping -c 3 -i 0.2 -W 1 "$A"
check "a -> internet ping"    nerdctl exec nkt-a ping -c 3 -i 0.2 -W 2 1.1.1.1
check "a -> internet by name" nerdctl exec nkt-a ping -c 2 -W 3 example.com
nerdctl exec -d nkt-b iperf3 -s -1 -p 5401 >/dev/null 2>&1; sleep 1
fwd0=$(fwd_count)
check "a -> b iperf3 TCP"     nerdctl exec nkt-a iperf3 -c "$B" -p 5401 -t 2
fwd_delta=$(( $(fwd_count) - fwd0 ))
echo "     host IP-forwarded $fwd_delta packets during the transfer"
if [ "$DATAPATH" = bpf ]; then
    check "fast path: host IP forwarding stayed flat" test "$fwd_delta" -lt 100
else
    check "host path: the host IP-forwarded the transfer" test "$fwd_delta" -gt 1000
fi

echo "-- restart (DEL then ADD through the runtime)"
check "b restarts"            nerdctl restart nkt-b
check "b keeps its static IP" test "$(cip nkt-b)" = "$STATIC"
check "a -> b ping after restart" nerdctl exec nkt-a ping -c 3 -i 0.2 -W 1 "$STATIC"

echo "-- $PARALLEL containers started concurrently"
for i in $(seq 1 "$PARALLEL"); do run --name "nkt-p$i" >/dev/null 2>&1 & done
wait
started=0; ips=()
for i in $(seq 1 "$PARALLEL"); do
    ip=$(cip "nkt-p$i" 2>/dev/null) && [ -n "$ip" ] && { started=$((started + 1)); ips+=("$ip"); }
done
check "all $PARALLEL started with an address" test "$started" -eq "$PARALLEL"
check "all addresses distinct" test "$(printf '%s\n' "${ips[@]}" | sort -u | wc -l)" -eq "$PARALLEL"
check "port ids distinct" bash -c "[ \$(jq -s 'map(.port_id) | unique | length' $STATE_ROOT/$NET/ports/*.json) -eq $((PARALLEL + 2)) ]"
check "p1 -> p$PARALLEL ping" nerdctl exec nkt-p1 ping -c 2 -i 0.2 -W 1 "${ips[-1]}"

echo "-- removal"
for n in "${NAMES[@]}"; do nerdctl rm -f "$n" >/dev/null 2>&1 & done
wait
check "no records, leases or links left behind" test "$(leaks)" = "$BASE"
[ "$DATAPATH" = bpf ] && check "no bpf endpoints left behind" test "$(endpoints_in_subnet)" -eq 0
if [ -n "$EXTS" ]; then
    check "no extension links left behind"   test "$(ext_links)" -eq 0
    check "no extension records left behind" test -z "$(ls "$STATE_ROOT/$NET/ext/" 2>/dev/null)"
fi

echo "== $NET: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
