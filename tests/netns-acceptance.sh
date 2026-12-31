#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Acceptance suite for netkit-simple-cni, driven through plain network
# namespaces so no container runtime is involved: addressing, static IPs,
# connectivity, CHECK, DEL, the rollback of a failed ADD and a re-created uplink
# (bpf configs), leak-free ADD/DEL cycles for every config, host-teardown.sh
# (--all, pin roots), and for `"datapath": "bpf"` configs the map entries, links
# and the fast-path proof: container <-> container traffic must bypass the
# host's IP forwarding. Running under a real runtime is covered by
# nerdctl-acceptance.sh.
#
#   tests/netns-acceptance.sh [conflist] [cycles]
#
# bpf configs use the BPF object and nk-attach from build/ (`make build`) and a
# separate pin directory, so they never touch an installed datapath.
#
# With EXTENSIONS="nk_null ..." set, every ADD/DEL/CHECK also runs the chained
# netkit-ext plugin with those extensions -- the conformance test: the whole
# suite must pass unchanged with extensions in front of the base datapath.
#
# Every config also gets a stand-in uplink: a veth pair whose far end sits in a
# "remote" namespace, reached through the host. For bpf configs it becomes the
# plugin's `uplink`, and the suite checks that container <-> remote traffic
# takes the BPF wire path in both directions. No NIC is needed.
#
# Must run as root. Tears down the network's host state at the end.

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
DATAPATH=$(jq -r '.datapath // "host"' <<<"$CONF")

if [ "$DATAPATH" = bpf ]; then
    [ -f "$REPO/build/nk_fwd.bpf.o" ] && [ -x "$REPO/build/nk-attach" ] ||
        { echo "bpf config needs build/ -- run 'make build' first"; exit 1; }
    CONF=$(jq -c --arg d "$REPO/build" '. + {bpfDir: $d}' <<<"$CONF")
    export NETKIT_CNI_BPF_PIN=/sys/fs/bpf/netkit-simple-cni-test
    MAPS="$NETKIT_CNI_BPF_PIN/nk_fwd/maps"; LINKS="$NETKIT_CNI_BPF_PIN/nk_fwd/links"
    ATTACH=$( [ "$DEVICE" = veth ] && echo tcx_ingress || echo netkit_peer )
    REDIRECT_STAT=$( [ "$DEVICE" = veth ] && echo 5 || echo 0 )   # ST_ING_REDIRECT / ST_PEER_REDIRECT
fi
read -r -a EXT_LIST <<<"${EXTENSIONS:-}"
if [ ${#EXT_LIST[@]} -gt 0 ]; then
    [ "$DATAPATH" = bpf ] || { echo "EXTENSIONS need a bpf config"; exit 1; }
    EXT_PLUGIN=$REPO/pkg/netkit-ext
    EXT_CONF=$(jq -cn --arg v "$(jq -r .cniVersion <<<"$CONF")" --arg n "$NET" --arg d "$REPO/build" \
                     --args '{cniVersion: $v, name: $n, type: "netkit-ext", bpfDir: $d,
                              extensions: $ARGS.positional}' "${EXT_LIST[@]}")
fi

PASS=0; FAIL=0
pass() { echo "  PASS  $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $*"; FAIL=$((FAIL + 1)); }
check() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }

# cni_run <cmd> <plugin> <netns> <containerid> <cni_args> <conf>
cni_run() {
    CNI_COMMAND=$1 CNI_CONTAINERID=$4 CNI_NETNS=/var/run/netns/$3 \
        CNI_IFNAME=eth0 CNI_ARGS=$5 "$2" <<<"$6"
}

with_prev() { jq -c --argjson p "$2" '. + {prevResult: $p}' <<<"$1"; }

# cni <cmd> <netns> <containerid> [cni_args] [conf] -- the conflist as a runtime
# would run it: netkit-simple-cni, then netkit-ext when EXTENSIONS is set
# (DEL in reverse order).
cni() {
    local cmd=$1 ns=$2 cid=$3 args=${4:-} conf=${5:-$CONF} out prev
    if [ ${#EXT_LIST[@]} -eq 0 ]; then
        cni_run "$cmd" "$PLUGIN" "$ns" "$cid" "$args" "$conf"; return
    fi
    case $cmd in
        ADD)
            out=$(cni_run ADD "$PLUGIN" "$ns" "$cid" "$args" "$conf") || { echo "$out"; return 1; }
            cni_run ADD "$EXT_PLUGIN" "$ns" "$cid" "$args" "$(with_prev "$EXT_CONF" "$out")" ;;
        DEL)
            prev=$(jq -c '.prevResult // {}' <<<"$conf")
            cni_run DEL "$EXT_PLUGIN" "$ns" "$cid" "$args" "$(with_prev "$EXT_CONF" "$prev")" >/dev/null || return 1
            cni_run DEL "$PLUGIN" "$ns" "$cid" "$args" "$conf" ;;
        CHECK)
            cni_run CHECK "$PLUGIN" "$ns" "$cid" "$args" "$conf" || return 1
            cni_run CHECK "$EXT_PLUGIN" "$ns" "$cid" "$args" "$(with_prev "$EXT_CONF" "$(jq -c .prevResult <<<"$conf")")" ;;
    esac
}

in_ns() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
ip_of() { jq -r '.ips[0].address' <<<"$1" | cut -d/ -f1; }

NAMESPACES=(nsc-a nsc-b nsc-c nsc-d)
# Stand-in uplink: nkup<oct> (host) <-> veth <-> "remote" netns nsc-r.
OCT=$(cut -d. -f2 <<<"${SUBNET%/*}")
UPLINK_DEV="nkup$OCT"; REMOTE_NS=nsc-r
UPLINK_HOST="10.199.$OCT.1"; REMOTE_IP="10.199.$OCT.2"
cleanup_uplink() { ip link del "$UPLINK_DEV" 2>/dev/null; ip netns del "$REMOTE_NS" 2>/dev/null; }
cleanup() {
    for i in "${!NAMESPACES[@]}"; do
        cni DEL "${NAMESPACES[$i]}" "test-$i" >/dev/null 2>&1
        ip netns del "${NAMESPACES[$i]}" 2>/dev/null
        rm -rf "/etc/netns/${NAMESPACES[$i]}"
    done
    cleanup_uplink
}
trap cleanup EXIT

fwd_count() { nstat -az IpForwDatagrams | awk '/IpForwDatagrams/ {print $2}'; }

map_len() { bpftool map dump pinned "$MAPS/$1" -j 2>/dev/null | jq length || echo 0; }
# link pins of containers (not the stand-in uplink), base and extensions
pair_links() { find "$NETKIT_CNI_BPF_PIN" -path '*/links/*' ! -name 'nkup*' 2>/dev/null | wc -l; }

bpf_stat() {   # summed per-CPU counter
    bpftool map dump pinned "$MAPS/nk_stats" -j |
        jq --argjson k "$1" '[.[] | (.formatted // .) | select(.key == $k) | .values[].value] | add // 0'
}

endpoints_in_subnet() {
    local a b
    IFS=. read -r a b _ _ <<<"${SUBNET%/*}"
    [ -e "$MAPS/nk_endpoints" ] || { echo 0; return; }
    bpftool map dump pinned "$MAPS/nk_endpoints" -j |
        jq --arg a "$(printf '0x%02x' "$a")" --arg b "$(printf '0x%02x' "$b")" \
           '[.[] | select(.key[0] == $a and .key[1] == $b)] | length'
}

leak_report() {
    local links records leases
    links=$(ip -o link show | grep -cE "^[0-9]+: ${PREFIX}[0-9a-f]{8}[@:]")
    records=$(find "$STATE_ROOT/$NET/ports" -name '*.json' 2>/dev/null | wc -l)
    leases=$(find "$IPAM_ROOT/$NET" -type f ! -name lock ! -name 'last_reserved_ip*' 2>/dev/null | wc -l)
    echo "$links $records $leases"
}

echo "== netkit-simple-cni acceptance: $NET (device=$DEVICE mode=$MODE datapath=$DATAPATH subnet=$SUBNET${EXTENSIONS:+ extensions=$EXTENSIONS})"
cleanup

# A resolver the namespaces can reach: the host's is usually 127.0.0.53.
UPSTREAM_DNS=$(awk '/^nameserver/ {print $2; exit}' /run/systemd/resolve/resolv.conf 2>/dev/null)
UPSTREAM_DNS=${UPSTREAM_DNS:-1.1.1.1}
setup_uplink() {
    ip netns add "$REMOTE_NS"
    ip link add "$UPLINK_DEV" type veth peer name nkupr
    ip link set nkupr netns "$REMOTE_NS"
    ip addr add "$UPLINK_HOST/24" dev "$UPLINK_DEV"; ip link set "$UPLINK_DEV" up
    ip -n "$REMOTE_NS" addr add "$REMOTE_IP/24" dev nkupr
    ip -n "$REMOTE_NS" link set nkupr up; ip -n "$REMOTE_NS" link set lo up
    ip -n "$REMOTE_NS" route add "$SUBNET" via "$UPLINK_HOST"
}
setup_uplink
if [ "$DATAPATH" = bpf ]; then
    CONF=$(jq -c --arg u "$UPLINK_DEV" '. + {uplink: $u}' <<<"$CONF")
    WIRE_STAT=$( [ "$DEVICE" = veth ] && echo 11 || echo 10 )   # ST_ING_WIRE / ST_PEER_WIRE
fi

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
check "static IP honoured" test "$(ip_of "$RC")" = "$STATIC_IP"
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
if [ "$DATAPATH" = bpf ]; then
    check "BPF program attached on $ATTACH of the host end" \
        test -n "$("$REPO/build/nk-attach" query "$HOST_IF" "$ATTACH" 2>/dev/null)"
    check "an endpoint per container ($(endpoints_in_subnet) of 4)" test "$(endpoints_in_subnet)" -eq 4
    check "a port and an ifindex entry per container" \
        bash -c "[ $(map_len nk_ports) -eq 4 ] && [ $(map_len nk_ifindex) -eq 4 ]"
    check "the base program is linked (pinned bpf_link)" bash -c "ls $LINKS/$HOST_IF@* >/dev/null"
    for e in "${EXT_LIST[@]}"; do
        check "extension $e linked on the pair" bash -c "ls $NETKIT_CNI_BPF_PIN/$e/links/$HOST_IF@* >/dev/null"
        # The program each manifest links on this device's hook.
        prog_for() { jq -r --arg d "$DEVICE" '.programs[] | select(.device == $d) | .name' "$1" | head -1; }
        ext_id=$(bpftool prog show pinned "$NETKIT_CNI_BPF_PIN/$e/progs/$(prog_for "$REPO/extensions/$e/$e.json")" -j | jq .id)
        base_id=$(bpftool prog show pinned "$NETKIT_CNI_BPF_PIN/nk_fwd/progs/$(prog_for "$REPO/bpf/nk_fwd.json")" -j | jq .id)
        order=$("$REPO/build/nk-attach" query "$HOST_IF" "$ATTACH" | tr '\n' ' ')
        check "extension $e runs before the base program ($order)" \
            bash -c "[[ ' $order' == *' $ext_id '*'$base_id '* ]]"
    done
    # A second bpf network shares the host's maps: its ports must not reuse
    # this network's port ids (nk_ports is keyed by port id alone).
    NET2="$NET-second"
    CONF2=$(jq -c --arg n "$NET2" --arg s "10.198.$OCT.0/24" --arg g "10.198.$OCT.1" \
        '.name = $n | .ipam.subnet = $s | .ipam.gateway = $g' <<<"$CONF")
    ip netns add nsc-e
    if cni_run ADD "$PLUGIN" nsc-e test-9 "" "$CONF2" >/dev/null; then
        ids=$(jq -s -c 'map(.port_id)' "$STATE_ROOT/$NET/ports/"*.json)
        id2=$(jq .port_id "$STATE_ROOT/$NET2/ports/test-9-eth0.json")
        check "a second network's port id ($id2) is not one of $NET's ($ids)" \
            bash -c "jq -e --argjson x $id2 'index(\$x) == null' <<<'$ids'"
        check "nk_ports holds both networks' ports" test "$(map_len nk_ports)" -eq 5
    else
        fail "ADD on a second bpf network"
    fi
    cni_run DEL "$PLUGIN" nsc-e test-9 "" "$CONF2" >/dev/null 2>&1
    ip netns del nsc-e
    "$REPO/scripts/host-teardown.sh" "$NET2" >/dev/null 2>&1
fi

echo "-- connectivity"
check "a -> b ping"             in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$IPB"
check "b -> a ping"             in_ns nsc-b ping -c 3 -i 0.2 -W 1 "$IPA"
check "a -> static c ping"      in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$STATIC_IP"
check "a -> gateway ping"       in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$GATEWAY"
check "host -> a ping"          ping -c 3 -i 0.2 -W 1 "$IPA"
check "a -> internet ping"      in_ns nsc-a ping -c 3 -i 0.2 -W 2 1.1.1.1
check "a -> internet DNS+HTTPS" in_ns nsc-a curl -sf --max-time 10 -o /dev/null https://example.com
check "a -> b is one routed hop (reply ttl=63)" \
    bash -c "ip netns exec nsc-a ping -c 1 -W 1 $IPB | grep -q ttl=63"
if command -v iperf3 >/dev/null; then
    in_ns nsc-b iperf3 -s -D -1 -p 5301 >/dev/null 2>&1; sleep 0.5
    fwd0=$(fwd_count); [ "$DATAPATH" = bpf ] && red0=$(bpf_stat "$REDIRECT_STAT")
    check "a -> b iperf3 TCP"   in_ns nsc-a iperf3 -c "$IPB" -p 5301 -t 2
    fwd_delta=$(( $(fwd_count) - fwd0 ))
    # The fast-path proof: which forwarding engine carried it.
    if [ "$DATAPATH" = bpf ]; then
        red_delta=$(( $(bpf_stat "$REDIRECT_STAT") - red0 ))
        echo "     host forwarded $fwd_delta packets, BPF redirected $red_delta"
        check "fast path: host IP forwarding stayed flat" test "$fwd_delta" -lt 100
        check "fast path: BPF redirect counter rose" test "$red_delta" -gt 1000
    else
        echo "     host forwarded $fwd_delta packets"
        check "host path: the host IP-forwarded the transfer" test "$fwd_delta" -gt 1000
    fi
    in_ns nsc-b iperf3 -s -D -1 -p 5302 >/dev/null 2>&1; sleep 0.5
    check "a -> b iperf3 UDP"   in_ns nsc-a iperf3 -c "$IPB" -p 5302 -u -b 100M -t 2
fi

echo "-- container <-> remote over the uplink ($UPLINK_DEV)"
check "a -> remote ping" in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$REMOTE_IP"
# A connection *opened* from outside: the host datapath accepts only replies
# into the subnet (NKCNI-FORWARD), so FORWARD drops it, as Docker does. The
# bpf datapath has no policy on this path yet (README, known limitations).
if [ "$DATAPATH" = bpf ]; then
    check "remote -> a ping (no policy on the bpf path)" ip netns exec "$REMOTE_NS" ping -c 3 -i 0.2 -W 1 "$IPA"
else
    check "remote -> a ping is dropped by FORWARD (replies only)" \
        bash -c "! ip netns exec $REMOTE_NS ping -c 2 -i 0.2 -W 1 $IPA"
fi
if [ "$DATAPATH" = bpf ]; then
    check "nk_ingress attached to the uplink" \
        test -n "$("$REPO/build/nk-attach" query "$UPLINK_DEV" tcx_ingress 2>/dev/null)"
fi
if command -v iperf3 >/dev/null; then
    ip netns exec "$REMOTE_NS" iperf3 -s -D -1 -p 5303 >/dev/null 2>&1; sleep 0.5
    fwd0=$(fwd_count); [ "$DATAPATH" = bpf ] && w0=$(bpf_stat "$WIRE_STAT")
    check "a -> remote iperf3 TCP" in_ns nsc-a iperf3 -c "$REMOTE_IP" -p 5303 -t 2
    fwd_delta=$(( $(fwd_count) - fwd0 ))
    if [ "$DATAPATH" = bpf ]; then
        w_delta=$(( $(bpf_stat "$WIRE_STAT") - w0 ))
        echo "     egress: host forwarded $fwd_delta, BPF sent $w_delta to the uplink"
        check "egress fast path: host IP forwarding stayed flat" test "$fwd_delta" -lt 100
        check "egress fast path: BPF wire counter rose" test "$w_delta" -gt 1000
    else
        echo "     egress: host forwarded $fwd_delta"
        check "egress host path: the host IP-forwarded it" test "$fwd_delta" -gt 1000
    fi
    ip netns exec "$REMOTE_NS" iperf3 -s -D -1 -p 5304 >/dev/null 2>&1; sleep 0.5
    fwd0=$(fwd_count); [ "$DATAPATH" = bpf ] && i0=$(bpf_stat 5)
    check "remote -> a iperf3 TCP (-R)" in_ns nsc-a iperf3 -c "$REMOTE_IP" -p 5304 -t 2 -R
    fwd_delta=$(( $(fwd_count) - fwd0 ))
    if [ "$DATAPATH" = bpf ]; then
        i_delta=$(( $(bpf_stat 5) - i0 ))
        echo "     ingress: host forwarded $fwd_delta, BPF redirected $i_delta from the uplink"
        check "ingress fast path: host IP forwarding stayed flat" test "$fwd_delta" -lt 100
        check "ingress fast path: uplink redirect counter rose" test "$i_delta" -gt 1000
    else
        echo "     ingress: host forwarded $fwd_delta"
        check "ingress host path: the host IP-forwarded it" test "$fwd_delta" -gt 1000
    fi
fi

if [ "$DATAPATH" = bpf ]; then
    echo "-- uplink re-created"
    # The NIC goes away and comes back under its name with a new ifindex, as a
    # re-plugged USB NIC does: CHECK notices, and the next ADD takes it over.
    cleanup_uplink; setup_uplink
    fails() { ! "$@"; }
    check "CHECK fails while the uplink has no programs" \
        fails cni CHECK nsc-a test-0 "" "$(with_prev "$CONF" "$RA")"
    cni DEL nsc-d test-3 >/dev/null
    RD=$(cni ADD nsc-d test-3); check "ADD after the uplink came back" jq -e '.ips[0].address' <<<"$RD"
    check "nk_config points at the new uplink" \
        bash -c "bpftool map lookup pinned '$MAPS/nk_config' key hex 00 00 00 00 -j |
                 jq -e '.formatted.value.uplink_ifindex == $(cat "/sys/class/net/$UPLINK_DEV/ifindex")'"
    check "nk_ingress attached to the new uplink" \
        test -n "$("$REPO/build/nk-attach" query "$UPLINK_DEV" tcx_ingress 2>/dev/null)"
    check "a -> remote ping over the new uplink" in_ns nsc-a ping -c 3 -i 0.2 -W 1 "$REMOTE_IP"
    check "CHECK passes again" cni CHECK nsc-a test-0 "" "$(with_prev "$CONF" "$RA")"
fi

echo "-- CHECK"
CONF_A=$(jq -c --argjson prev "$RA" '. + {prevResult: $prev}' <<<"$CONF")
check "CHECK passes on a healthy attachment" cni CHECK nsc-a test-0 "" "$CONF_A"
if [ "$DATAPATH" = bpf ]; then
    bpftool map delete pinned "$MAPS/nk_endpoints" \
        key hex $(printf '%02x ' ${IPA//./ }) 2>/dev/null
    check "CHECK fails when the bpf endpoint is removed" bash -c "! CNI_COMMAND=CHECK CNI_CONTAINERID=test-0 CNI_NETNS=/var/run/netns/nsc-a CNI_IFNAME=eth0 CNI_PATH='$CNI_PATH' NETKIT_CNI_BPF_PIN='$NETKIT_CNI_BPF_PIN' '$PLUGIN' <<<'$CONF_A'"
fi
ip route del "$IPA/32" dev "$HOST_IF"
check "CHECK fails when the host route is removed" bash -c "! CNI_COMMAND=CHECK CNI_CONTAINERID=test-0 CNI_NETNS=/var/run/netns/nsc-a CNI_IFNAME=eth0 CNI_PATH='$CNI_PATH' '$PLUGIN' <<<'$CONF_A'"

echo "-- DEL"
for i in "${!NAMESPACES[@]}"; do cni DEL "${NAMESPACES[$i]}" "test-$i" >/dev/null; done
check "no links, port records or leases left" test "$(leak_report)" = "0 0 0"
[ "$DATAPATH" = bpf ] && check "no bpf endpoints left" test "$(endpoints_in_subnet)" -eq 0
[ "$DATAPATH" = bpf ] && check "no ports, ifindex entries or pair links left" \
    bash -c "[ $(map_len nk_ports) -eq 0 ] && [ $(map_len nk_ifindex) -eq 0 ] && [ $(pair_links) -eq 0 ]"
check "DEL is idempotent" cni DEL nsc-a test-0
check "DEL without a netns succeeds" bash -c "CNI_COMMAND=DEL CNI_CONTAINERID=test-0 CNI_IFNAME=eth0 CNI_PATH='$CNI_PATH' '$PLUGIN' <<<'$CONF'"

if [ "$DATAPATH" = bpf ]; then
    echo "-- failed ADD"
    # A loader that refuses every attach makes the plugin report an error
    # after the pair and the lease exist; ADD must undo both.
    FAKE_BPF=$(mktemp -d)
    jq -n '{role: "base"}' >"$FAKE_BPF/nk_fwd.json"
    printf '#!/bin/sh\n[ "$1" = attach ] && { echo "attach refused"; exit 1; }\nexit 0\n' >"$FAKE_BPF/nk-load"
    printf '#!/bin/sh\nexit 0\n' >"$FAKE_BPF/nk-attach"
    chmod +x "$FAKE_BPF/nk-load" "$FAKE_BPF/nk-attach"
    FAIL_CONF=$(jq -c --arg d "$FAKE_BPF" '. + {bpfDir: $d} | del(.uplink)' <<<"$CONF")
    out=$(cni_run ADD "$PLUGIN" nsc-a fail-0 "" "$FAIL_CONF")
    check "ADD reports the failed attach" \
        jq -e '.code == 11 and (.msg | startswith("nk-load attach failed"))' <<<"$out"
    check "the failed ADD left no link, port record or lease" test "$(leak_report)" = "0 0 0"
    rm -rf "$FAKE_BPF"
fi

echo "-- $CYCLES ADD/DEL cycles"
start=$(date +%s.%N); failed=0
for n in $(seq 1 "$CYCLES"); do
    cni ADD nsc-a "cycle-$n" >/dev/null || failed=$((failed + 1))
    cni DEL nsc-a "cycle-$n" >/dev/null || failed=$((failed + 1))
done
elapsed=$(echo "$(date +%s.%N) - $start" | bc)
check "all $CYCLES cycles succeeded" test "$failed" -eq 0
check "no leaks after $CYCLES cycles" test "$(leak_report)" = "0 0 0"
[ "$DATAPATH" = bpf ] && check "no bpf endpoints after $CYCLES cycles" test "$(endpoints_in_subnet)" -eq 0
[ "$DATAPATH" = bpf ] && check "no ports or pair links after $CYCLES cycles" \
    bash -c "[ $(map_len nk_ports) -eq 0 ] && [ $(pair_links) -eq 0 ]"
printf "     %.1f ms per ADD+DEL\n" "$(echo "$elapsed * 1000 / $CYCLES" | bc -l)"

"$REPO/scripts/host-teardown.sh" "$NET" >/dev/null

echo "-- host-teardown.sh --all"
# A scratch state root: one network, plus the files that sit beside networks
# (extension state with a ports/ of its own among them).
TD=$(mktemp -d)
mkdir -p "$TD/state/net-x/ports" "$TD/state/ext-x/ports" "$TD/state/bpf" "$TD/ipam/net-x"
echo '{"datapath": "host"}' >"$TD/state/net-x/network.json"
echo 7 >"$TD/state/next_port_id"
NETKIT_CNI_STATE_ROOT="$TD/state" NETKIT_CNI_IPAM_ROOT="$TD/ipam" NETKIT_CNI_BPF_PIN="$TD/pin" \
    "$REPO/scripts/host-teardown.sh" --all >/dev/null 2>&1
check "--all removes the network's state and leases" \
    bash -c "[ ! -e '$TD/state/net-x' ] && [ ! -e '$TD/ipam/net-x' ]"
check "--all keeps the port-id counter, BPF hashes and extension state" \
    bash -c "[ -f '$TD/state/next_port_id' ] && [ -d '$TD/state/bpf' ] && [ -d '$TD/state/ext-x' ]"
rm -rf "$TD"

echo "-- host-teardown.sh and pin roots"
# Only bpf networks on the same pin root keep the pinned objects. net-y has no
# bpf_pin, so it counts as on the default root. No nk-load in bpf_dir: plain rm.
TD=$(mktemp -d)
mkdir -p "$TD/pin/nk_fwd" "$TD/state/net-x" "$TD/state/net-y" "$TD/state/net-z"
for n in net-x net-z; do
    jq -n --arg pin "$TD/pin" --arg dir "$TD" '{datapath: "bpf", bpf_pin: $pin, bpf_dir: $dir}' \
        >"$TD/state/$n/network.json"
done
echo '{"datapath": "bpf"}' >"$TD/state/net-y/network.json"
scratch_teardown() {
    NETKIT_CNI_STATE_ROOT="$TD/state" NETKIT_CNI_IPAM_ROOT="$TD/ipam" NETKIT_CNI_BPF_PIN="$TD/pin" \
        "$REPO/scripts/host-teardown.sh" "$@" >/dev/null 2>&1
}
scratch_teardown net-x
check "a bpf network on the same pin root keeps the pinned objects" test -d "$TD/pin/nk_fwd"
scratch_teardown net-z
check "one on another pin root doesn't" test ! -e "$TD/pin"
rm -rf "$TD"

echo "== $NET: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
