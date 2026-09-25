#!/bin/bash
# Acceptance suite for netkit-simple-cni, driven through plain network
# namespaces so no container runtime is involved. Covers Phase-1 criteria
# 2-7 (docs/planning/netkit-datapath-plan.md §7.1); criterion 1 needs a real
# runtime and lives in nerdctl-acceptance.sh.
#
#   tests/netns-acceptance.sh [conflist] [cycles]
#
# Must run as root. Leaves no state behind on success.

set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
CONFLIST=${1:-$REPO/pkg/netkit-simple-cni.conflist}
CYCLES=${2:-100}
PLUGIN=$REPO/pkg/netkit-simple-cni
export CNI_PATH="$REPO/pkg:/opt/cni/bin"
STATE_ROOT=/var/lib/cni/netkit-simple-cni
IPAM_ROOT=/var/lib/cni/networks

NET=$(jq -r .name "$CONFLIST")
CONF=$(jq -c '.plugins[0] + {cniVersion: .cniVersion, name: .name}' "$CONFLIST")
SUBNET=$(jq -r '.ipam.subnet' <<<"$CONF")
GATEWAY=$(jq -r '.ipam.gateway' <<<"$CONF")
MODE=$(jq -r '.mode // "l3"' <<<"$CONF")
DEVICE=$(jq -r '.device // "netkit"' <<<"$CONF")
PREFIX=$(jq -r 'if (.device // "netkit") == "veth" then "vt" else "nk" end' <<<"$CONF")
STATIC_IP=$(awk -F. '{printf "%s.%s.0.200", $1, $2}' <<<"${SUBNET%/*}")

PASS=0; FAIL=0
pass() { echo "  PASS  $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $*"; FAIL=$((FAIL + 1)); }
check() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }

# cni <cmd> <netns> <containerid> [cni_args] [conf]
cni() {
    local cmd=$1 ns=$2 cid=$3 args=${4:-} conf=${5:-$CONF}
    CNI_COMMAND=$cmd CNI_CONTAINERID=$cid CNI_NETNS=/var/run/netns/$ns \
        CNI_IFNAME=eth0 CNI_ARGS=$args "$PLUGIN" <<<"$conf"
}

in_ns() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
ip_of() { jq -r '.ips[0].address' <<<"$1" | cut -d/ -f1; }

NAMESPACES=(nsc-a nsc-b nsc-c nsc-d)
cleanup() {
    for i in "${!NAMESPACES[@]}"; do
        cni DEL "${NAMESPACES[$i]}" "test-$i" >/dev/null 2>&1
        ip netns del "${NAMESPACES[$i]}" 2>/dev/null
        rm -rf "/etc/netns/${NAMESPACES[$i]}"
    done
}
trap cleanup EXIT

leak_report() {
    local links records leases
    links=$(ip -o link show | grep -cE "^[0-9]+: ${PREFIX}[0-9a-f]{8}[@:]")
    records=$(find "$STATE_ROOT/$NET/ports" -name '*.json' 2>/dev/null | wc -l)
    leases=$(find "$IPAM_ROOT/$NET" -type f ! -name lock ! -name 'last_reserved_ip*' 2>/dev/null | wc -l)
    echo "$links $records $leases"
}

echo "== netkit-simple-cni acceptance: $NET (device=$DEVICE mode=$MODE subnet=$SUBNET)"
cleanup

# A resolver the namespaces can reach: the host's is usually 127.0.0.53.
UPSTREAM_DNS=$(awk '/^nameserver/ {print $2; exit}' /run/systemd/resolve/resolv.conf 2>/dev/null)
UPSTREAM_DNS=${UPSTREAM_DNS:-1.1.1.1}
for ns in "${NAMESPACES[@]}"; do
    ip netns add "$ns"
    mkdir -p "/etc/netns/$ns"
    echo "nameserver $UPSTREAM_DNS" >"/etc/netns/$ns/resolv.conf"
done

echo "-- VERSION"
check "VERSION reports 1.0.0" bash -c "echo '{}' | CNI_COMMAND=VERSION '$PLUGIN' | jq -e '.supportedVersions | index(\"1.0.0\")'"

echo "-- ADD"
RA=$(cni ADD nsc-a test-0); check "ADD a returns an address" jq -e '.ips[0].address' <<<"$RA"
RB=$(cni ADD nsc-b test-1); check "ADD b returns an address" jq -e '.ips[0].address' <<<"$RB"
IPA=$(ip_of "$RA"); IPB=$(ip_of "$RB")
echo "     a=$IPA b=$IPB gateway=$GATEWAY"

RC=$(cni ADD nsc-c test-2 "IgnoreUnknown=1;IP=$STATIC_IP")
check "static IP honoured (criterion 7)" test "$(ip_of "$RC")" = "$STATIC_IP"
RD=$(cni ADD nsc-d test-3 "IgnoreUnknown=1;IP=192.168.99.9")
IPD=$(ip_of "$RD")
in_subnet() { python3 -c "import ipaddress,sys; sys.exit(ipaddress.ip_address('$1') not in ipaddress.ip_network('$2'))" 2>/dev/null; }
check "foreign static IP ignored, dynamic address allocated" in_subnet "$IPD" "$SUBNET"

HOST_IF=$(jq -r '.interfaces[0].name' <<<"$RA")
check "host end is a $DEVICE device" \
    bash -c "ip -d -j link show $HOST_IF | jq -e '.[0].linkinfo.info_kind == \"$DEVICE\"'"
if [ "$DEVICE" = netkit ]; then
    check "netkit mode is $MODE" \
        bash -c "ip -d -j link show $HOST_IF | jq -e '.[0].linkinfo.info_data.mode == \"$MODE\"'"
fi
check "no bridge device was created" bash -c "! ip -d -j link show | jq -e '.[] | select(.ifname == \"$HOST_IF\") | .master'"
check "port record written" test -f "$STATE_ROOT/$NET/ports/test-0-eth0.json"
check "port ids are distinct" bash -c \
    "[ \$(jq -s 'map(.port_id) | unique | length' $STATE_ROOT/$NET/ports/*.json) -eq 4 ]"

echo "-- connectivity (criteria 2-4)"
check "a -> b ping"             in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$IPB"
check "b -> a ping"             in_ns nsc-b ping -c 3 -i 0.2 -W 1 "$IPA"
check "a -> static c ping"      in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$STATIC_IP"
check "a -> gateway ping"       in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$GATEWAY"
check "host -> a ping"          ping -c 3 -i 0.2 -W 1 "$IPA"
check "a -> internet ping"      in_ns nsc-a ping -c 3 -i 0.2 -W 2 1.1.1.1
check "a -> internet DNS+HTTPS" in_ns nsc-a curl -sf --max-time 10 -o /dev/null https://example.com
if command -v iperf3 >/dev/null; then
    in_ns nsc-b iperf3 -s -D -1 -p 5301 >/dev/null 2>&1; sleep 0.5
    check "a -> b iperf3 TCP"   in_ns nsc-a iperf3 -c "$IPB" -p 5301 -t 2
    in_ns nsc-b iperf3 -s -D -1 -p 5302 >/dev/null 2>&1; sleep 0.5
    check "a -> b iperf3 UDP"   in_ns nsc-a iperf3 -c "$IPB" -p 5302 -u -b 100M -t 2
fi

echo "-- CHECK (criterion 6)"
CONF_A=$(jq -c --argjson prev "$RA" '. + {prevResult: $prev}' <<<"$CONF")
check "CHECK passes on a healthy attachment" cni CHECK nsc-a test-0 "" "$CONF_A"
ip route del "$IPA/32" dev "$HOST_IF"
check "CHECK fails when the host route is removed" bash -c "! CNI_COMMAND=CHECK CNI_CONTAINERID=test-0 CNI_NETNS=/var/run/netns/nsc-a CNI_IFNAME=eth0 CNI_PATH='$CNI_PATH' '$PLUGIN' <<<'$CONF_A'"

echo "-- DEL (criterion 5)"
for i in "${!NAMESPACES[@]}"; do cni DEL "${NAMESPACES[$i]}" "test-$i" >/dev/null; done
check "no links, port records or leases left" test "$(leak_report)" = "0 0 0"
check "DEL is idempotent" cni DEL nsc-a test-0
check "DEL without a netns succeeds" bash -c "CNI_COMMAND=DEL CNI_CONTAINERID=test-0 CNI_IFNAME=eth0 CNI_PATH='$CNI_PATH' '$PLUGIN' <<<'$CONF'"

echo "-- $CYCLES ADD/DEL cycles"
start=$(date +%s.%N); failed=0
for n in $(seq 1 "$CYCLES"); do
    cni ADD nsc-a "cycle-$n" >/dev/null || failed=$((failed + 1))
    cni DEL nsc-a "cycle-$n" >/dev/null || failed=$((failed + 1))
done
elapsed=$(echo "$(date +%s.%N) - $start" | bc)
check "all $CYCLES cycles succeeded" test "$failed" -eq 0
check "no leaks after $CYCLES cycles" test "$(leak_report)" = "0 0 0"
printf "     %.1f ms per ADD+DEL\n" "$(echo "$elapsed * 1000 / $CYCLES" | bc -l)"

echo "== $NET: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
