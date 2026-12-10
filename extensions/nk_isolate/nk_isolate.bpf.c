// SPDX-License-Identifier: GPL-2.0-only
/* nk_isolate: group-based isolation between containers.
 *
 * Every port may carry a group (nk_iso_groups: port id -> group, written by
 * the setup hook from the network config or the container's CNI_ARGS). A
 * container-to-container packet between two grouped ports in *different*
 * groups is dropped; everything else -- same group, an ungrouped port on
 * either side, traffic to the host, the internet or the wire -- is handed on
 * to the base datapath unchanged.
 *
 * It uses only the published base maps: nk_ifindex to find the sending port
 * from skb->ifindex, and nk_endpoints to find the destination port. Both are
 * bound to the live base maps by the loader (manifest "uses").
 */
#include <linux/if_ether.h>
#include <linux/if_link.h>
#include <linux/ip.h>
#include <linux/pkt_cls.h>
#include "nk_bpf.h"
#include "nk_abi.h"

NK_MAP_ENDPOINTS;
NK_MAP_IFINDEX;

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, NK_MAX_ENDPOINTS);
	__type(key, __u32);                 /* port id */
	__type(value, __u32);               /* group   */
} nk_iso_groups SEC(".maps");

enum { ISO_PASSED, ISO_DROPPED, ISO_MAX };

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, ISO_MAX);
	__type(key, __u32);
	__type(value, __u64);
} nk_iso_stats SEC(".maps");

static __always_inline void count(__u32 idx)
{
	__u64 *c = bpf_map_lookup_elem(&nk_iso_stats, &idx);

	if (c)
		*c += 1;
}

/* 1: drop, 0: hand on */
static __always_inline int isolated(struct __sk_buff *skb)
{
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	struct iphdr *ip = (void *)(eth + 1);
	struct nk_endpoint *dst;
	__u32 ifindex = skb->ifindex, *src_port, *gs, *gd;

	if ((void *)(ip + 1) > data_end || eth->h_proto != bpf_htons(ETH_P_IP))
		return 0;
	src_port = bpf_map_lookup_elem(&nk_ifindex, &ifindex);
	dst = bpf_map_lookup_elem(&nk_endpoints, &ip->daddr);
	if (!src_port || !dst)
		return 0;                           /* not container to container */
	gs = bpf_map_lookup_elem(&nk_iso_groups, src_port);
	gd = bpf_map_lookup_elem(&nk_iso_groups, &dst->port_id);
	if (!gs || !gd || *gs == *gd) {
		count(ISO_PASSED);
		return 0;
	}
	count(ISO_DROPPED);
	return 1;
}

SEC("netkit/peer")
int nk_isolate_peer(struct __sk_buff *skb)
{
	return isolated(skb) ? NETKIT_DROP : NETKIT_NEXT;
}

SEC("tcx/ingress")
int nk_isolate_ingress(struct __sk_buff *skb)
{
	return isolated(skb) ? TCX_DROP : TCX_NEXT;
}

char _license[] SEC("license") = "GPL";
