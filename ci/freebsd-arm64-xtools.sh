#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# CI for FreeBSD on arm64 without an emulated machine. GitHub's runners have
# no KVM for arm64, and a whole aarch64 VM, clang included, is many times
# slower than the build needs. In an amd64 FreeBSD VM (which has KVM) this
# makes an aarch64 FreeBSD root file system, runs its programs through
# qemu-user, and swaps its compiler for the VM's own amd64 clang and lld,
# aimed at aarch64, as poudriere does with native-xtools. Only configure,
# make, pkg and the like are emulated; compiling and linking run natively.
# (The same method builds Gershwin's Raspberry Pi 5 image: gershwin-desktop,
# targets/nextbsd/xtools.sh.)
#
#   FREEBSD_RELEASE=15.2 freebsd-arm64-xtools.sh setup <packages...>
#       the root file system, its packages, the compiler swap
#   freebsd-arm64-xtools.sh put <directory> <path in the root file system>
#   freebsd-arm64-xtools.sh run <script>
#       the script, in the chroot, as root
#
# Run as root in the amd64 VM, which needs git or whatever the script needs
# only in the root file system: pkg installs it there.

set -eu

ROOTFS=${ROOTFS:-/rootfs}
WORK=${WORK:-/tmp/xtools-work}
HERE=$(cd "$(dirname "$0")" && pwd)
QEMU=/usr/local/bin/qemu-aarch64-static

die() { echo "freebsd-arm64-xtools: $*" >&2; exit 1; }

setup() {
	: "${FREEBSD_RELEASE:?the release, for example 15.2}"
	mkdir -p "$ROOTFS" "$WORK"

	env ASSUME_ALWAYS_YES=yes pkg install -q qemu-user-static patchelf
	service qemu_user_static onestart
	binmiscctl list | grep -q "$QEMU" || die "qemu-user-static registered no aarch64 image activator"

	# The release's aarch64 base system, checked.
	base=https://download.freebsd.org/releases/arm64/aarch64/$FREEBSD_RELEASE-RELEASE
	fetch -q -o "$WORK/base.txz" "$base/base.txz"
	# MANIFEST lists each distribution set: name, SHA256, size, ...
	fetch -q -o "$WORK/MANIFEST" "$base/MANIFEST"
	want=$(awk '$1 == "base.txz" { print $2 }' "$WORK/MANIFEST")
	[ -n "$want" ] || die "no checksum of base.txz for $FREEBSD_RELEASE"
	[ "$(sha256 -q "$WORK/base.txz")" = "$want" ] || die "base.txz does not match its checksum"
	tar -C "$ROOTFS" -xpf "$WORK/base.txz"

	# imgact_binmisc finds the interpreter inside the chroot.
	mkdir -p "$ROOTFS/usr/local/bin"
	cp "$QEMU" "$ROOTFS$QEMU"
	mount -t devfs devfs "$ROOTFS/dev"
	mkdir -p "$ROOTFS/dev/fd"
	mount -t fdescfs fdescfs "$ROOTFS/dev/fd"
	cp /etc/resolv.conf "$ROOTFS/etc/resolv.conf"
	[ "$(chroot "$ROOTFS" uname -m)" = arm64 ] || die "the root file system does not run under qemu-user"

	# Packages, installed in the chroot so that their scripts run there.
	chroot "$ROOTFS" certctl rehash
	chroot "$ROOTFS" env ASSUME_ALWAYS_YES=yes pkg bootstrap -f
	chroot "$ROOTFS" env ASSUME_ALWAYS_YES=yes pkg install -y "$@"
	cc_swap
}

# The root file system's clang is aarch64, and emulated: swap it for the VM's.
cc_swap() {
	triple=$(chroot "$ROOTFS" /usr/bin/clang -dumpmachine)
	echo "freebsd-arm64-xtools: compiling for $triple"
	# The VM's amd64 runtime linker and libraries, read-only; the root file
	# system's own /lib and /usr/lib are aarch64.
	mkdir -p "$ROOTFS/nxb"
	mount -t nullfs -o ro / "$ROOTFS/nxb"
	# Patched copies, not the VM's own binaries: DT_RPATH rather than RUNPATH
	# because it also covers the libraries' own dependencies; otherwise rtld
	# falls back to the root file system's hints and loads aarch64 libc.
	mkdir -p "$ROOTFS/nxbt/usr/bin" "$ROOTFS/nxbt/usr/lib"
	for t in /usr/bin/clang /usr/bin/ld.lld; do
		d="$ROOTFS/nxbt/usr/bin/${t##*/}"
		cp "$(realpath "$t")" "$d"
		patchelf --set-interpreter /nxb/libexec/ld-elf.so.1 --force-rpath \
		    --set-rpath /nxb/lib:/nxb/usr/lib:/nxb/usr/local/lib "$d"
	done
	ln -s ld.lld "$ROOTFS/nxbt/usr/bin/ld"
	# clang takes C++ mode from the name it is called by, and finds its
	# headers relative to its own path.
	ln -s clang "$ROOTFS/nxbt/usr/bin/clang++"
	ln -s /nxb/usr/lib/clang "$ROOTFS/nxbt/usr/lib/clang"

	cc -static -O2 -Wall -Werror -DXCC_TRIPLE="\"$triple\"" -o "$WORK/xcc" "$HERE/xcc.c"
	for p in clang clang++ cc c++; do
		[ -e "$ROOTFS/usr/bin/$p" ] || die "the root file system has no /usr/bin/$p"
		rm -f "$ROOTFS/usr/bin/$p"
		cp "$WORK/xcc" "$ROOTFS/usr/bin/$p"
	done

	# Prove that the swapped compiler makes programs that run, here, in
	# seconds, rather than after the build has spent an hour.
	printf '#include <stdio.h>\nint main(void){puts("xtools ok");return 0;}\n' > "$ROOTFS/tmp/xtools.c"
	printf '#include <string>\nint main(){std::string s("ok");return s.size()!=2;}\n' > "$ROOTFS/tmp/xtools.cc"
	chroot "$ROOTFS" clang -o /tmp/xtools /tmp/xtools.c
	chroot "$ROOTFS" clang++ -o /tmp/xtools-cc /tmp/xtools.cc
	file "$ROOTFS/tmp/xtools" | grep -q 'ARM aarch64' || die "the swapped cc did not make aarch64 code"
	chroot "$ROOTFS" /tmp/xtools
	chroot "$ROOTFS" /tmp/xtools-cc
	rm -f "$ROOTFS"/tmp/xtools*
}

put() {
	[ $# -eq 2 ] || die "usage: put <directory> <path in the root file system>"
	mkdir -p "$ROOTFS$2"
	cp -R "$1/." "$ROOTFS$2/"
}

run() {
	[ $# -eq 1 ] || die "usage: run <script>"
	cp "$1" "$ROOTFS/tmp/ci-step.sh"
	chroot "$ROOTFS" /bin/sh /tmp/ci-step.sh
}

cmd=${1:?usage: freebsd-arm64-xtools.sh setup|put|run ...}
shift
case $cmd in
setup | put | run) "$cmd" "$@" ;;
*) die "unknown command $cmd" ;;
esac
