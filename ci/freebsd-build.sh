#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# CI on FreeBSD: the engine SDK installed as webkit-engine installs it, the
# framework built against it staged and then in place, link-check, and
# render-check on a virtual display. Run as root, in the FreeBSD system or,
# for arm64, in its root file system (freebsd-arm64-xtools.sh).
#
# SDK_PLATFORM: the engine SDK, for example freebsd15-amd64.
# NO_RENDER: set to skip the page that is rendered (see the end of this file).
# PLUGIN_CPU: the cpu folder of a system's GStreamer plugins: x86_64, aarch64.

# GNUstep.sh reads unset variables.
set -e +u
freebsd-version -u
here=$(cd "$(dirname "$0")/.." && pwd)
. /usr/local/GNUstep/System/Library/Makefiles/GNUstep.sh
# The engine SDK, checked, and installed as webkit-engine installs it.
mkdir -p /tmp/sdk && cd /tmp/sdk
base=https://github.com/webkit-on-gnustep/webkit-engine/releases/download/continuous
fetch -q "$base/webkit-engine-$SDK_PLATFORM.tar.zst" "$base/webkit-engine-$SDK_PLATFORM.tar.zst.sha256"
sha256 -c "$(cut -d' ' -f1 webkit-engine-$SDK_PLATFORM.tar.zst.sha256)" webkit-engine-$SDK_PLATFORM.tar.zst
git clone -q --depth 1 https://github.com/webkit-on-gnustep/webkit-engine.git /tmp/webkit-engine
cd /tmp/webkit-engine
SDK=/tmp/sdk/webkit-engine-$SDK_PLATFORM.tar.zst gmake
# First as Software.app installs: the engine into a staging
# folder, then the framework built against it there, linked to
# the folder the engine will be in.
gmake install GNUSTEP_INSTALLATION_DOMAIN=LOCAL DESTDIR=/tmp/stage
cd "$here"
gmake GNUSTEP_INSTALLATION_DOMAIN=LOCAL DESTDIR=/tmp/stage
libs=$(gnustep-config --variable=GNUSTEP_LOCAL_LIBRARIES)
rp=$(find . -name 'libWebKit.so*' -type f | head -1 | xargs readelf -d | grep RUNPATH)
echo "staged build: $rp"
# Relative to libWebKit only: no staging folder, and no path that
# climbs to / to name the domain's folder (a server's /Local is a
# client's /Network).
case $rp in *'$ORIGIN'*) ;; *) echo "staged build: RUNPATH isn't relative to \$ORIGIN"; exit 1 ;; esac
case $rp in */tmp/stage*) echo "staged build: RUNPATH names the staging folder"; exit 1 ;; esac
case $rp in *"$libs"*) echo "staged build: RUNPATH names $libs"; exit 1 ;; esac
gmake clean
cd /tmp/webkit-engine
gmake install GNUSTEP_INSTALLATION_DOMAIN=LOCAL
# The framework, then an application's view of it.
cd "$here"
gmake
gmake install GNUSTEP_INSTALLATION_DOMAIN=LOCAL
cd tests
gmake
./obj/link-check
# A system's plugin folder (Library/WebKit/GStreamer) is searched.
mkdir -p "$(gnustep-config --variable=GNUSTEP_LOCAL_LIBRARY)/WebKit/GStreamer"
./obj/link-check
# With a folder for this computer's architecture in it (as NextBSD's
# Software.app installs plugins for both), that one is searched instead.
mkdir -p "$(gnustep-config --variable=GNUSTEP_LOCAL_LIBRARY)/WebKit/GStreamer/$PLUGIN_CPU-freebsd"
./obj/link-check
# Not under qemu-user (the arm64 chroot of freebsd-arm64-xtools.sh): WebKit's web
# process does not get as far as loading a page there, though the same build
# renders on real arm64 (Debian, the Raspberry Pi) and on amd64 FreeBSD.
if [ -z "${NO_RENDER:-}" ]; then
  # A page, rendered: the engine, its helper processes, the web
  # process extension, and a frame arriving in a view.
  # The display is stopped when the script ends: a background
  # process holds the VM's session open, and the job never finishes.
  Xvfb :99 -screen 0 1280x1024x24 -nolisten tcp > /tmp/xvfb.log 2>&1 &
  xvfb=$!
  trap 'kill $xvfb' EXIT
  sleep 3
  DISPLAY=:99 ./obj/render-check > /tmp/render.log 2>&1 &
  pid=$!
  n=0
  while kill -0 $pid 2>/dev/null && [ $n -lt 150 ]; do sleep 2; n=$((n+1)); done
  grep render-check /tmp/render.log || true
  if kill -0 $pid 2>/dev/null; then
    echo "render-check did not exit; where its threads are:"
    procstat -kk $pid
    ps -axww -o pid,ppid,state,wchan,command | grep -E 'render-check|WPE'
    kill -9 $pid
    exit 1
  fi
  wait $pid
fi
