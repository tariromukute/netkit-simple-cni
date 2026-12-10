#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Acceptance test for the example extension nk_isolate, chained after
# netkit-simple-cni through netkit-ext -- the conflist a runtime would run:
#
#   netkit-simple-cni (bpf datapath)  ->  netkit-ext {extensions: [nk_isolate]}
#
# Four namespaces: a and b in group 1, c in group 2 (NK_ISOLATE_GROUP in
# CNI_ARGS), d ungrouped. Same group talks, different groups do not, an
# ungrouped port talks to everyone, and the gateway and internet stay reachable
# from every group. CHECK and DEL must cover the extension's state too.
#
#   tests/isolate-acceptance.sh [bpf conflist]
#
# Uses build/ (`make build`) and the test pin directory, like
# netns-acceptance.sh. Must run as root.

set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
CONFLIST=${1:-$REPO/examples/netkit-bpf.conflist}
PLUGIN=$REPO/pkg/netkit-simple-cni
EXT_PLUGIN=$REPO/pkg/netkit-ext
export CNI_PATH="$REPO/pkg:/opt/cni/bin"
export NETKIT_CNI_BPF_PIN=/sys/fs/bpf/netkit-simple-cni-test
STATE_ROOT=/var/lib/cni/netkit-simple-cni

[ -f "$REPO/build/nk_isolate.bpf.o" ] || { echo "run 'make build' first"; exit 1; }
NET=$(jq -r .name "$CONFLIST")
CONF=$(jq -c --arg d "$REPO/build" '.plugins[0] + {cniVersion: .cniVersion, name: .name, bpfDir: $d}' "$CONFLIST")
[ "$(jq -r '.datapath // "host"' <<<"$CONF")" = bpf ] || { echo "needs a bpf config"; exit 1; }
EXT_CONF=$(jq -cn --arg v "$(jq -r .cniVersion <<<"$CONF")" --arg n "$NET" --arg d "$REPO/build" \
                 '{cniVersion: $v, name: $n, type: "netkit-ext", bpfDir: $d, extensions: ["nk_isolate"]}')
GATEWAY=$(jq -r '.ipam.gateway' <<<"$CONF")
ISO="$NETKIT_CNI_BPF_PIN/nk_isolate"

PASS=0; FAIL=0
pass() { echo "  PASS  $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $*"; FAIL=$((FAIL + 1)); }
check() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }

cni_run() {   # <cmd> <plugin> <netns> <containerid> <cni_args> <conf>
    CNI_COMMAND=$1 CNI_CONTAINERID=$4 CNI_NETNS=/var/run/netns/$3 \
        CNI_IFNAME=eth0 CNI_ARGS=$5 "$2" <<<"$6"
}
with_prev() { jq -c --argjson p "$2" '. + {prevResult: $p}' <<<"$1"; }
add() {       # <netns> <containerid> <cni_args>
    local out
    out=$(cni_run ADD "$PLUGIN" "$1" "$2" "$3" "$CONF") || { echo "$out"; return 1; }
    cni_run ADD "$EXT_PLUGIN" "$1" "$2" "$3" "$(with_prev "$EXT_CONF" "$out")"
}
del() {       # <netns> <containerid>
    cni_run DEL "$EXT_PLUGIN" "$1" "$2" "" "$(with_prev "$EXT_CONF" '{}')" >/dev/null
    cni_run DEL "$PLUGIN" "$1" "$2" "" "$CONF" >/dev/null
}
in_ns() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
ip_of() { jq -r '.ips[0].address' <<<"$1" | cut -d/ -f1; }
ping1() { in_ns "$1" ping -c 2 -i 0.2 -W 1 "$2"; }
iso_stat() {  # 0 passed, 1 dropped (summed per-CPU)
    bpftool map dump pinned "$ISO/maps/nk_iso_stats" -j |
        jq --argjson k "$1" '[.[] | (.formatted // .) | select(.key == $k) | .values[].value] | add // 0'
}
groups_len() { bpftool map dump pinned "$ISO/maps/nk_iso_groups" -j 2>/dev/null | jq length || echo 0; }

NS=(nsi-a nsi-b nsi-c nsi-d)
ARGS=("IgnoreUnknown=1;NK_ISOLATE_GROUP=1" "IgnoreUnknown=1;NK_ISOLATE_GROUP=1"
      "IgnoreUnknown=1;NK_ISOLATE_GROUP=2" "")
cleanup() {
    for i in "${!NS[@]}"; do del "${NS[$i]}" "iso-$i" 2>/dev/null; ip netns del "${NS[$i]}" 2>/dev/null; done
}
trap cleanup EXIT

echo "== nk_isolate acceptance on $NET"
cleanup
for ns in "${NS[@]}"; do ip netns add "$ns"; done

echo "-- ADD (a, b: group 1; c: group 2; d: none)"
for i in "${!NS[@]}"; do
    R[$i]=$(add "${NS[$i]}" "iso-$i" "${ARGS[$i]}")
    check "ADD ${NS[$i]} through the chain" jq -e '.ips[0].address' <<<"${R[$i]}"
    IP[$i]=$(ip_of "${R[$i]}")
done
echo "     a=${IP[0]} b=${IP[1]} c=${IP[2]} d=${IP[3]}"
check "three ports carry a group" test "$(groups_len)" -eq 3
check "extension record written" test -f "$STATE_ROOT/$NET/ext/iso-0-eth0.json"

echo "-- isolation"
check "a -> b (same group)"            ping1 nsi-a "${IP[1]}"
check "b -> a (same group)"            ping1 nsi-b "${IP[0]}"
dropped0=$(iso_stat 1)
check "a -> c blocked (other group)"   bash -c "! ip netns exec nsi-a ping -c 2 -i 0.2 -W 1 ${IP[2]}"
check "c -> b blocked (other group)"   bash -c "! ip netns exec nsi-c ping -c 2 -i 0.2 -W 1 ${IP[1]}"
check "the drops were nk_isolate's"    test "$(iso_stat 1)" -ge $((dropped0 + 4))
check "d -> a (ungrouped)"             ping1 nsi-d "${IP[0]}"
check "c -> d (ungrouped)"             ping1 nsi-c "${IP[3]}"
check "a -> gateway"                   ping1 nsi-a "$GATEWAY"
check "c -> gateway"                   ping1 nsi-c "$GATEWAY"
check "c -> internet"                  in_ns nsi-c ping -c 2 -i 0.2 -W 2 1.1.1.1
echo "     nk_isolate: passed $(iso_stat 0), dropped $(iso_stat 1)"

echo "-- CHECK"
EXT_A=$(with_prev "$EXT_CONF" "${R[0]}")
check "CHECK passes"                   cni_run CHECK "$EXT_PLUGIN" nsi-a iso-0 "${ARGS[0]}" "$EXT_A"
PORT_A=$(jq -r .port_id "$STATE_ROOT/$NET/ports/iso-0-eth0.json")
bpftool map delete pinned "$ISO/maps/nk_iso_groups" key hex \
    $(printf '%02x %02x %02x %02x' $((PORT_A & 255)) $(((PORT_A >> 8) & 255)) $(((PORT_A >> 16) & 255)) $(((PORT_A >> 24) & 255)))
check "CHECK fails once a's group is gone" bash -c "! CNI_COMMAND=CHECK CNI_CONTAINERID=iso-0 CNI_NETNS=/var/run/netns/nsi-a CNI_IFNAME=eth0 CNI_ARGS='${ARGS[0]}' '$EXT_PLUGIN' <<<'$EXT_A'"
check "a without a group reaches c"    ping1 nsi-a "${IP[2]}"

echo "-- DEL"
for i in "${!NS[@]}"; do del "${NS[$i]}" "iso-$i"; done
check "no groups left"                 test "$(groups_len)" -eq 0
check "no nk_isolate links left"       test "$(find "$ISO/links" -mindepth 1 2>/dev/null | wc -l)" -eq 0
check "no extension records left"      test "$(find "$STATE_ROOT/$NET/ext" -name '*.json' 2>/dev/null | wc -l)" -eq 0

"$REPO/scripts/host-teardown.sh" "$NET" >/dev/null
check "teardown unloads the extension" test ! -e "$ISO"

echo "== nk_isolate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
