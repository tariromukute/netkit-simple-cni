/* SPDX-License-Identifier: GPL-2.0-only OR BSD-2-Clause */
/* netkit-simple-cni extension ABI, version NK_ABI_VERSION.
 *
 * What the CNI promises BPF programs that run alongside its datapath: the
 * layout of the maps it pins, where it pins them, and what its counters mean.
 * Included by the base datapath (nk_fwd.bpf.c) and by extensions; userspace
 * (the CNI, nk-load) writes the same layouts as raw bytes, as documented on
 * each struct.
 *
 * Maps. The CNI owns and writes them; extensions may only read them. An
 * extension declares the maps it reads with the NK_MAP_* macros below and
 * lists them under "uses" in its manifest; the loader then binds them to the
 * live, pinned base maps instead of creating private copies. Pinned at
 *   <pin root>/<base object>/maps/<map name>
 * with <pin root> = /sys/fs/bpf/netkit-simple-cni by default.
 *
 * IPv4 only in ABI 1.
 */
#ifndef NK_ABI_H
#define NK_ABI_H

#include <linux/types.h>

#define NK_ABI_VERSION 1

/* ---- endpoint flags (nk_endpoint.flags, nk_port.flags) ---- */
#define NK_EP_L2      0x1   /* Ethernet addresses must be rewritten on local delivery */
#define NK_EP_NO_PEER 0x2   /* deliver with bpf_redirect(), not bpf_redirect_peer() */
#define NK_EP_VETH    0x4   /* the attachment is a veth pair (else netkit) */

/* nk_endpoints: container IPv4 (network byte order) -> endpoint.
 * Raw layout (24 bytes): ifindex (LE u32) | mac[6] | host_mac[6] |
 * port_id (LE u32) | flags (LE u32). mac and host_mac are adjacent so one
 * 12-byte store rewrites Ethernet dst+src. */
struct nk_endpoint {
	__u32 ifindex;     /* destination device: netkit primary or veth host end */
	__u8  mac[6];      /* the container's MAC                               */
	__u8  host_mac[6]; /* that device's own MAC                             */
	__u32 port_id;     /* the CNI's logical port                            */
	__u32 flags;       /* NK_EP_*                                           */
};

/* nk_ports: port id -> port. Raw layout (28 bytes): ifindex (LE u32) |
 * addr (4 bytes, network order) | mac[6] | host_mac[6] | net_id (LE u32) |
 * flags (LE u32). net_id identifies the CNI network (the first 4 bytes of the
 * SHA-256 of its name, little-endian). */
struct nk_port {
	__u32 ifindex;
	__u32 addr;        /* IPv4, network byte order */
	__u8  mac[6];
	__u8  host_mac[6];
	__u32 net_id;
	__u32 flags;       /* NK_EP_* */
};

/* nk_ifindex: host-side device ifindex -> port id (LE u32). The reverse of
 * nk_ports, for programs that start from skb->ifindex. */

/* nk_config: key 0 -> host-wide settings. Raw layout (8 bytes):
 * uplink_ifindex (LE u32, 0 = none) | flags (LE u32, reserved). */
struct nk_config {
	__u32 uplink_ifindex;
	__u32 flags;
};

/* nk_stats: per-CPU u64 counters of the base datapath. Indices are ABI: new
 * counters are appended, existing ones never move. */
enum nk_stat {
	NK_ST_PEER_REDIRECT, NK_ST_PEER_MISS, NK_ST_PEER_NONIP, NK_ST_PEER_TTL, NK_ST_PEER_ERR,
	NK_ST_ING_REDIRECT,  NK_ST_ING_MISS,  NK_ST_ING_NONIP,  NK_ST_ING_TTL,  NK_ST_ING_ERR,
	NK_ST_PEER_WIRE,     NK_ST_ING_WIRE,
	NK_ST_MAX
};

#define NK_MAX_ENDPOINTS 65536

/* ---- map declarations (BPF side). Use these, unmodified, so the loader can
 * bind an extension's map to the pinned base map: bpftool requires identical
 * type, key/value size and max_entries. ---- */
#ifdef __bpf__
#define NK_MAP_ENDPOINTS                                  \
	struct {                                          \
		__uint(type, BPF_MAP_TYPE_HASH);          \
		__uint(max_entries, NK_MAX_ENDPOINTS);    \
		__type(key, __u32);                       \
		__type(value, struct nk_endpoint);        \
	} nk_endpoints SEC(".maps")

#define NK_MAP_PORTS                                      \
	struct {                                          \
		__uint(type, BPF_MAP_TYPE_HASH);          \
		__uint(max_entries, NK_MAX_ENDPOINTS);    \
		__type(key, __u32);                       \
		__type(value, struct nk_port);            \
	} nk_ports SEC(".maps")

#define NK_MAP_IFINDEX                                    \
	struct {                                          \
		__uint(type, BPF_MAP_TYPE_HASH);          \
		__uint(max_entries, NK_MAX_ENDPOINTS);    \
		__type(key, __u32);                       \
		__type(value, __u32);                     \
	} nk_ifindex SEC(".maps")

#define NK_MAP_CONFIG                                     \
	struct {                                          \
		__uint(type, BPF_MAP_TYPE_ARRAY);         \
		__uint(max_entries, 1);                   \
		__type(key, __u32);                       \
		__type(value, struct nk_config);          \
	} nk_config SEC(".maps")

#define NK_MAP_STATS                                      \
	struct {                                          \
		__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);  \
		__uint(max_entries, NK_ST_MAX);           \
		__type(key, __u32);                       \
		__type(value, __u64);                     \
	} nk_stats SEC(".maps")
#endif /* __bpf__ */

#endif /* NK_ABI_H */
