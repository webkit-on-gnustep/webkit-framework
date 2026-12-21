/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * freebsd-arm64-xtools.sh installs this as clang, clang++, cc and c++ in the
 * aarch64 root file system. It is built static for amd64, so the kernel runs
 * it natively: a shell script would be an aarch64 /bin/sh, emulated on every
 * compiler call. It runs the amd64 clang the script copied into the root
 * file system, which compiles for aarch64 at the speed of the machine.
 *
 * XCC_TRIPLE: the target, as the root file system's own clang names it.
 */

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define XCC_BIN "/nxbt/usr/bin/"

#ifndef XCC_TRIPLE
#error "XCC_TRIPLE is the target, for example \"aarch64-unknown-freebsd15.2\""
#endif

int
main(int argc, char **argv)
{
	const char *base = strrchr(argv[0], '/');
	char **nv = calloc(argc + 3, sizeof(*nv));
	int cxx, i, n = 0;

	base = base ? base + 1 : argv[0];
	if (nv == NULL) {
		return 127;
	}
	/* clang picks C or C++ mode from argv[0], not from its real path. */
	cxx = strstr(base, "++") != NULL;
	nv[n++] = cxx ? "clang++" : "clang";
	nv[n++] = "--target=" XCC_TRIPLE;
	for (i = 1; i < argc; i++) {
		nv[n++] = argv[i];
	}
	execv(cxx ? XCC_BIN "clang++" : XCC_BIN "clang", nv);
	return 127;
}
