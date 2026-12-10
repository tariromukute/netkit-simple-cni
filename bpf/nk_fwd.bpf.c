// SPDX-License-Identifier: GPL-2.0-only
/* netkit-simple-cni base BPF datapath: forward between local containers, and
 * between containers and an uplink NIC, without the host IP stack.
 *
 * The maps and their layouts are the extension ABI (nk_abi.h): local endpoints
 * (container IPv4 -> destination device), ports, the uplink, counters. All are
 * written by the CNI. Two entry points:
 *
 *   nk_peer     netkit/peer on every container's netkit pair. Runs in the
 *               source's netkit_xmit(), i.e. on everything the container
 *               sends. bpf_redirect_peer() is rejected outside tc ingress
 *               (skb_do_redirect), so a local hit is bpf_redirect()ed to the
 *               destination's primary device; its netkit_xmit() then hands
 *               the packet to the destination namespace.
 *
 *   nk_ingress  tcx/ingress on a host-side device: the host end of a veth
 *               pair (the veth comparison arm), or the uplink NIC (wire ->
 *               container). At tc ingress bpf_redirect_peer() is allowed, so a
 *               hit goes straight into the destination namespace -- unless
 *               the endpoint asks for NK_EP_NO_PEER, which uses a plain
 *               bpf_redirect() to the device instead (the destination's
 *               transmit path then queues it once more). That mode exists to
 *               reproduce a veth datapath without the peer redirect.
 *
 * Container -> wire: a destination that is not a local container is looked up
 * in the host FIB. If the route leaves through the configured uplink, the
 * packet gets the next hop's MAC and goes straight to the NIC; if the
 * neighbour isn't resolved yet, bpf_redirect_neigh() resolves it. Anything
 * else -- the host, the internet (with NAT), routes through other devices --
 * passes on unchanged, as does anything that is not IPv4 and anything whose
 * TTL would expire.
 *
 * "Passes on" means NETKIT_NEXT / TCX_NEXT, not PASS: with nothing attached
 * after this program the result is identical (the hook's default is pass),
 * but a program attached after it still sees the traffic it declined.
 * Extensions normally run *before* it (bpf_mprog order) and return NEXT for
 * whatever they don't handle.
 *
 * Every redirect is treated as the routed hop it replaces: TTL is
 * decremented. Local deliveries in L2 mode rewrite the Ethernet addresses to
 * the destination container and its host end, because netkit_xmit() (6.11+)
 * drops frames not addressed to the receiving device, and so does a veth's
 * receive path.
 */
#include <stddef.h>
#include <linux/if_ether.h>
#include <linux/if_link.h>
#include <linux/ip.h>
#include <linux/pkt_cls.h>
#include "nk_bpf.h"
#include "nk_abi.h"

#define AF_INET 2

NK_MAP_ENDPOINTS;
NK_MAP_PORTS;     /* owned here, written by the CNI; for extensions */
NK_MAP_IFINDEX;   /* owned here, written by the CNI; for extensions */
NK_MAP_CONFIG;
NK_MAP_STATS;

/* offsets from a program's NK_ST_*_REDIRECT base */
#define ST_REDIRECT 0
#define ST_MISS     1
#define ST_NONIP    2
#define ST_TTL      3
#define ST_ERR      4

static __always_inline void count(__u32 idx)
{
	__u64 *c = bpf_map_lookup_elem(&nk_stats, &idx);

	if (c)
		*c += 1;
}

#define PASS  0   /* not ours: pass on (already counted) */
#define LOCAL 1   /* destination is a local container: *ep */
#define WIRE  2   /* IPv4 to somewhere else: try the uplink */

static __always_inline int classify(struct __sk_buff *skb, __u32 st,
                                    struct nk_endpoint **ep, __u8 *ttl)
{
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	struct iphdr *ip = (void *)(eth + 1);

	if ((void *)(ip + 1) > data_end || eth->h_proto != bpf_htons(ETH_P_IP)) {
		count(st + ST_NONIP);
		return PASS;
	}
	if (ip->ttl <= 1) {   /* let the host stack send time-exceeded */
		count(st + ST_TTL);
		return PASS;
	}
	*ttl = ip->ttl;
	*ep = bpf_map_lookup_elem(&nk_endpoints, &ip->daddr);
	return *ep ? LOCAL : WIRE;
}

static __always_inline int dec_ttl(struct __sk_buff *skb, __u8 ttl)
{
	__u8 new_ttl = ttl - 1;

	/* ttl is the first byte of the 16-bit word it shares with protocol;
	 * passing it zero-extended is the usual (little-endian) idiom. */
	if (bpf_l3_csum_replace(skb, ETH_HLEN + offsetof(struct iphdr, check), ttl, new_ttl, 2))
		return -1;
	return bpf_skb_store_bytes(skb, ETH_HLEN + offsetof(struct iphdr, ttl), &new_ttl, 1, 0) ? -1 : 0;
}

/* Local delivery: TTL, and in L2 the Ethernet addresses. */
static __always_inline int rewrite_local(struct __sk_buff *skb, struct nk_endpoint *ep, __u8 ttl)
{
	if (dec_ttl(skb, ttl))
		return -1;
	if ((ep->flags & NK_EP_L2) && bpf_skb_store_bytes(skb, 0, ep->mac, 12, 0))
		return -1;
	return 0;
}

/* Container -> wire. Returns a redirect verdict, or -1 to pass the packet to
 * the host stack. Never sends traffic back out of the device it came in on. */
static __always_inline long to_wire(struct __sk_buff *skb, __u8 ttl, __u32 st_wire, __u32 st_err)
{
	struct bpf_fib_lookup fib = {};
	struct nk_config *cfg;
	void *data, *data_end;
	struct iphdr *ip;
	__u32 zero = 0, uplink;
	long rc;

	cfg = bpf_map_lookup_elem(&nk_config, &zero);
	if (!cfg || !cfg->uplink_ifindex || skb->ifindex == cfg->uplink_ifindex)
		return -1;
	uplink = cfg->uplink_ifindex;

	data = (void *)(long)skb->data;
	data_end = (void *)(long)skb->data_end;
	ip = data + ETH_HLEN;
	if ((void *)(ip + 1) > data_end)
		return -1;

	fib.family = AF_INET;
	fib.tos = ip->tos;
	fib.l4_protocol = ip->protocol;
	fib.tot_len = 0;              /* 0: GSO-aware MTU check against the skb */
	fib.ipv4_src = ip->saddr;
	fib.ipv4_dst = ip->daddr;
	fib.ifindex = skb->ifindex;
	rc = bpf_fib_lookup(skb, &fib, sizeof(fib), 0);

	if (rc == BPF_FIB_LKUP_RET_SUCCESS && fib.ifindex == uplink) {
		if (dec_ttl(skb, ttl) ||
		    bpf_skb_store_bytes(skb, 0, fib.dmac, 6, 0) ||
		    bpf_skb_store_bytes(skb, 6, fib.smac, 6, 0)) {
			count(st_err);
			return TC_ACT_SHOT;
		}
		count(st_wire);
		return bpf_redirect(uplink, 0);
	}
	if (rc == BPF_FIB_LKUP_RET_NO_NEIGH && fib.ifindex == uplink) {
		if (dec_ttl(skb, ttl)) {
			count(st_err);
			return TC_ACT_SHOT;
		}
		count(st_wire);
		return bpf_redirect_neigh(uplink, NULL, 0, 0);
	}
	return -1;
}

SEC("netkit/peer")
int nk_peer(struct __sk_buff *skb)
{
	struct nk_endpoint *ep = NULL;
	__u32 ifindex;
	__u8 ttl = 0;
	long verdict;

	switch (classify(skb, NK_ST_PEER_REDIRECT, &ep, &ttl)) {
	case LOCAL:
		break;
	case WIRE:
		verdict = to_wire(skb, ttl, NK_ST_PEER_WIRE, NK_ST_PEER_ERR);
		if (verdict >= 0)
			return verdict;
		count(NK_ST_PEER_MISS);
		return NETKIT_NEXT;
	default:
		return NETKIT_NEXT;
	}
	if (!ep)
		return NETKIT_NEXT;
	ifindex = ep->ifindex;
	if (rewrite_local(skb, ep, ttl)) {
		count(NK_ST_PEER_ERR);
		return NETKIT_DROP;
	}
	count(NK_ST_PEER_REDIRECT);
#ifdef NK_SPIKE_REDIRECT_PEER
	/* Spike only: demonstrates that skb_do_redirect() drops a peer redirect
	 * issued from a netkit hook (not at tc ingress). Never built by make. */
	return bpf_redirect_peer(ifindex, 0);
#else
	return bpf_redirect(ifindex, 0);
#endif
}

SEC("tcx/ingress")
int nk_ingress(struct __sk_buff *skb)
{
	struct nk_endpoint *ep = NULL;
	__u32 ifindex, flags;
	__u8 ttl = 0;
	long verdict;

	switch (classify(skb, NK_ST_ING_REDIRECT, &ep, &ttl)) {
	case LOCAL:
		break;
	case WIRE:
		verdict = to_wire(skb, ttl, NK_ST_ING_WIRE, NK_ST_ING_ERR);
		if (verdict >= 0)
			return verdict;
		count(NK_ST_ING_MISS);
		return TCX_NEXT;
	default:
		return TCX_NEXT;
	}
	if (!ep)
		return TCX_NEXT;
	ifindex = ep->ifindex;
	flags = ep->flags;
	if (rewrite_local(skb, ep, ttl)) {
		count(NK_ST_ING_ERR);
		return TC_ACT_SHOT;
	}
	count(NK_ST_ING_REDIRECT);
	if (flags & NK_EP_NO_PEER)
		return bpf_redirect(ifindex, 0);
	return bpf_redirect_peer(ifindex, 0);
}

char _license[] SEC("license") = "GPL";
