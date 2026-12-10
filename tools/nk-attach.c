// SPDX-License-Identifier: GPL-2.0-only
/* nk-attach: attach, detach and inspect BPF programs on netkit and tcx hooks.
 *
 *   nk-attach link   PINNED_PROG DEV TYPE LINK_PIN [--first | --last | --before PROG_ID]
 *                                                  [--expect-rev N]
 *                                  attach as a bpf_link and pin the link;
 *                                  unpinning it (rm LINK_PIN) detaches
 *   nk-attach query  DEV TYPE      attached program ids in order, one per line
 *   nk-attach query-json DEV TYPE  {"revision": N, "programs": [{"prog_id", "link_id"}]}
 *   nk-attach detach-all DEV TYPE  detach everything on the hook, links included
 *   nk-attach attach PINNED_PROG DEV TYPE    prog-based attachment (legacy)
 *   nk-attach detach PINNED_PROG DEV TYPE
 *
 *   TYPE: netkit_primary | netkit_peer | tcx_ingress | tcx_egress
 *
 * Ordering follows bpf_mprog: --last (the default) appends; --first puts the
 * program at the front; --before puts it directly before the program with
 * that id. --expect-rev makes the attach fail if the hook changed since its
 * revision was read (query-json), so concurrent attaches can't interleave.
 *
 * bpftool (<= 7.5) can load and pin these programs but not attach them, and
 * the testbed has no libbpf-dev, so this talks to the bpf() syscall directly
 * using only <linux/bpf.h>. A pinned link survives this process; the device
 * going away detaches it (the pin then refers to a defunct link and should be
 * removed).
 */
#include <errno.h>
#include <linux/bpf.h>
#include <net/if.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

#define MAX_PROGS 64

static int sys_bpf(int cmd, union bpf_attr *attr)
{
	return syscall(__NR_bpf, cmd, attr, sizeof(*attr));
}

static int parse_type(const char *s)
{
	if (!strcmp(s, "netkit_primary")) return BPF_NETKIT_PRIMARY;
	if (!strcmp(s, "netkit_peer"))    return BPF_NETKIT_PEER;
	if (!strcmp(s, "tcx_ingress"))    return BPF_TCX_INGRESS;
	if (!strcmp(s, "tcx_egress"))     return BPF_TCX_EGRESS;
	return -1;
}

static int is_netkit(int type)
{
	return type == BPF_NETKIT_PRIMARY || type == BPF_NETKIT_PEER;
}

static int die(const char *what, const char *arg)
{
	fprintf(stderr, "nk-attach: %s %s: %s\n", what, arg, strerror(errno));
	return 1;
}

static int usage(void)
{
	fprintf(stderr,
		"usage: nk-attach link PINNED_PROG DEV TYPE LINK_PIN [--first|--last|--before PROG_ID] [--expect-rev N]\n"
		"       nk-attach query|query-json|detach-all DEV TYPE\n"
		"       nk-attach attach|detach PINNED_PROG DEV TYPE\n"
		"TYPE: netkit_primary | netkit_peer | tcx_ingress | tcx_egress\n");
	return 2;
}

static int obj_get(const char *path)
{
	union bpf_attr attr;

	memset(&attr, 0, sizeof(attr));
	attr.pathname = (__u64)(unsigned long)path;
	return sys_bpf(BPF_OBJ_GET, &attr);
}

/* Fill prog_ids/link_ids (in hook order); returns the count, or -1. */
static int query(unsigned int ifindex, int type, __u32 *prog_ids, __u32 *link_ids, __u64 *revision)
{
	union bpf_attr attr;

	memset(&attr, 0, sizeof(attr));
	attr.query.target_ifindex = ifindex;
	attr.query.attach_type = type;
	attr.query.prog_ids = (__u64)(unsigned long)prog_ids;
	attr.query.link_ids = (__u64)(unsigned long)link_ids;
	attr.query.count = MAX_PROGS;
	if (sys_bpf(BPF_PROG_QUERY, &attr))
		return -1;
	if (revision)
		*revision = attr.query.revision;
	return attr.query.count < MAX_PROGS ? attr.query.count : MAX_PROGS;
}

static int cmd_link(int argc, char **argv)
{
	const char *prog_pin = argv[2], *dev = argv[3], *link_pin = argv[5];
	union bpf_attr attr;
	unsigned int ifindex;
	__u32 flags = 0, relative_id = 0;
	__u64 expect_rev = 0;
	int type, prog_fd, link_fd;

	if ((type = parse_type(argv[4])) < 0)
		return usage();
	for (int i = 6; i < argc; i++) {
		if (!strcmp(argv[i], "--first")) {
			flags = BPF_F_BEFORE;
		} else if (!strcmp(argv[i], "--last")) {
			flags = 0;
		} else if (!strcmp(argv[i], "--before") && i + 1 < argc) {
			flags = BPF_F_BEFORE | BPF_F_ID;
			relative_id = strtoul(argv[++i], NULL, 10);
		} else if (!strcmp(argv[i], "--expect-rev") && i + 1 < argc) {
			expect_rev = strtoull(argv[++i], NULL, 10);
		} else {
			return usage();
		}
	}
	if (access(link_pin, F_OK) == 0)
		return 0;                          /* already attached by us */
	if (!(ifindex = if_nametoindex(dev)))
		return die("no such device", dev);
	if ((prog_fd = obj_get(prog_pin)) < 0)
		return die("cannot open pinned program", prog_pin);

	memset(&attr, 0, sizeof(attr));
	attr.link_create.prog_fd = prog_fd;
	attr.link_create.target_ifindex = ifindex;
	attr.link_create.attach_type = type;
	attr.link_create.flags = flags;
	if (is_netkit(type)) {
		attr.link_create.netkit.relative_id = relative_id;
		attr.link_create.netkit.expected_revision = expect_rev;
	} else {
		attr.link_create.tcx.relative_id = relative_id;
		attr.link_create.tcx.expected_revision = expect_rev;
	}
	if ((link_fd = sys_bpf(BPF_LINK_CREATE, &attr)) < 0)
		return die("cannot attach to", dev);

	memset(&attr, 0, sizeof(attr));
	attr.pathname = (__u64)(unsigned long)link_pin;
	attr.bpf_fd = link_fd;
	if (sys_bpf(BPF_OBJ_PIN, &attr))
		return die("cannot pin link at", link_pin);   /* closing link_fd detaches */
	return 0;
}

static int cmd_detach_all(unsigned int ifindex, int type, const char *dev)
{
	__u32 prog_ids[MAX_PROGS] = {0}, link_ids[MAX_PROGS] = {0};
	union bpf_attr attr;
	int n, fd;

	if ((n = query(ifindex, type, prog_ids, link_ids, NULL)) < 0)
		return die("query", dev);
	for (int i = 0; i < n; i++) {
		memset(&attr, 0, sizeof(attr));
		if (link_ids[i]) {
			attr.link_id = link_ids[i];
			if ((fd = sys_bpf(BPF_LINK_GET_FD_BY_ID, &attr)) < 0)
				return die("cannot open link on", dev);
			memset(&attr, 0, sizeof(attr));
			attr.link_detach.link_fd = fd;
			if (sys_bpf(BPF_LINK_DETACH, &attr) && errno != ENOENT)
				return die("cannot detach link from", dev);
		} else {
			attr.prog_id = prog_ids[i];
			if ((fd = sys_bpf(BPF_PROG_GET_FD_BY_ID, &attr)) < 0)
				return die("cannot open program on", dev);
			memset(&attr, 0, sizeof(attr));
			attr.target_ifindex = ifindex;
			attr.attach_bpf_fd = fd;
			attr.attach_type = type;
			if (sys_bpf(BPF_PROG_DETACH, &attr) && errno != ENOENT)
				return die("detach from", dev);
		}
		close(fd);
	}
	return 0;
}

int main(int argc, char **argv)
{
	union bpf_attr attr;
	unsigned int ifindex;
	int type, prog_fd;

	if (argc >= 6 && !strcmp(argv[1], "link"))
		return cmd_link(argc, argv);

	if (argc == 4 && (!strcmp(argv[1], "query") || !strcmp(argv[1], "query-json") ||
			  !strcmp(argv[1], "detach-all"))) {
		__u32 prog_ids[MAX_PROGS] = {0}, link_ids[MAX_PROGS] = {0};
		__u64 rev = 0;
		int n;

		if ((type = parse_type(argv[3])) < 0)
			return usage();
		if (!(ifindex = if_nametoindex(argv[2])))
			return die("no such device", argv[2]);
		if (!strcmp(argv[1], "detach-all"))
			return cmd_detach_all(ifindex, type, argv[2]);
		if ((n = query(ifindex, type, prog_ids, link_ids, &rev)) < 0)
			return die("query", argv[2]);
		if (!strcmp(argv[1], "query")) {
			for (int i = 0; i < n; i++)
				printf("%u\n", prog_ids[i]);
			return 0;
		}
		printf("{\"revision\": %llu, \"programs\": [", (unsigned long long)rev);
		for (int i = 0; i < n; i++)
			printf("%s{\"prog_id\": %u, \"link_id\": %u}", i ? ", " : "", prog_ids[i], link_ids[i]);
		printf("]}\n");
		return 0;
	}

	if (argc != 5 || (strcmp(argv[1], "attach") && strcmp(argv[1], "detach")))
		return usage();
	if ((type = parse_type(argv[4])) < 0)
		return usage();
	if (!(ifindex = if_nametoindex(argv[3])))
		return die("no such device", argv[3]);
	if ((prog_fd = obj_get(argv[2])) < 0)
		return die("cannot open pinned program", argv[2]);

	memset(&attr, 0, sizeof(attr));
	attr.target_ifindex = ifindex;
	attr.attach_bpf_fd = prog_fd;
	attr.attach_type = type;
	if (!strcmp(argv[1], "attach")) {
		if (sys_bpf(BPF_PROG_ATTACH, &attr) && errno != EEXIST)
			return die("attach to", argv[3]);
	} else {
		if (sys_bpf(BPF_PROG_DETACH, &attr) && errno != ENOENT)
			return die("detach from", argv[3]);
	}
	return 0;
}
