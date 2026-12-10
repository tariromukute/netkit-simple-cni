// SPDX-License-Identifier: GPL-2.0-only
/* nk_null: an extension that does nothing.
 *
 * Every packet is handed on to the next program (NETKIT_NEXT / TCX_NEXT), so
 * attaching it in front of the base datapath changes no behaviour. What it
 * costs is the cost of the extension point itself: one more program in the
 * bpf_mprog chain per packet.
 */
#include <linux/if_link.h>
#include "nk_bpf.h"
#include "nk_abi.h"

SEC("netkit/peer")
int nk_null_peer(struct __sk_buff *skb)
{
	return NETKIT_NEXT;
}

SEC("tcx/ingress")
int nk_null_ingress(struct __sk_buff *skb)
{
	return TCX_NEXT;
}

char _license[] SEC("license") = "GPL";
