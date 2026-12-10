/* SPDX-License-Identifier: GPL-2.0-only OR BSD-2-Clause */
/* Minimal BPF program support for netkit-simple-cni.
 *
 * Just the handful of helpers and macros nk_fwd.bpf.c uses, so the program
 * builds with clang and the kernel's own uapi headers (linux-libc-dev) --
 * no libbpf-dev needed on the build host. Helper numbers are fixed kernel ABI
 * (see ___BPF_FUNC_MAPPER in <linux/bpf.h>).
 */
#ifndef NK_BPF_H
#define NK_BPF_H

#include <linux/bpf.h>
#include <linux/types.h>

#define SEC(name) __attribute__((section(name), used))
#undef __always_inline   /* <linux/stddef.h> defines a non-forcing one */
#define __always_inline inline __attribute__((always_inline))

/* BTF-defined maps, the layout libbpf (and bpftool) expect. */
#define __uint(name, val)  int (*name)[val]
#define __type(name, val)  typeof(val) *name

#define bpf_htons(x) __builtin_bswap16(x)
#define bpf_ntohs(x) __builtin_bswap16(x)

static void *(*bpf_map_lookup_elem)(void *map, const void *key) = (void *)1;
static long (*bpf_skb_store_bytes)(struct __sk_buff *skb, __u32 offset,
                                   const void *from, __u32 len, __u64 flags) = (void *)9;
static long (*bpf_l3_csum_replace)(struct __sk_buff *skb, __u32 offset,
                                   __u64 from, __u64 to, __u64 size) = (void *)10;
static long (*bpf_redirect)(__u32 ifindex, __u64 flags) = (void *)23;
static long (*bpf_redirect_peer)(__u32 ifindex, __u64 flags) = (void *)155;
static long (*bpf_fib_lookup)(void *ctx, struct bpf_fib_lookup *params,
                              int plen, __u32 flags) = (void *)69;
static long (*bpf_redirect_neigh)(__u32 ifindex, struct bpf_redir_neigh *params,
                                  int plen, __u64 flags) = (void *)152;

#endif
