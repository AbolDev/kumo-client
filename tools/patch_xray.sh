#!/usr/bin/env bash
# Applies the patches of tools/xray_patch to an Xray-core source folder before it is built for Android.
#
#   bash tools/patch_xray.sh <Xray-core source dir>
#
# capget.patch: KernelTunSupported (proxy/wireguard/tun_linux.go) asks the kernel for the capabilities of the process with the
# version 3 of the call, which writes two structures (24 bytes), and gives it room for one (12). On 64-bit CPUs the 12 bytes
# written past it go unnoticed; on a 32-bit ARM phone they overwrite a saved return address, and every WireGuard server then kills
# the process ("unexpected return pc for ... CreateObject called from 0x18", "traceback did not unwind completely", or a
# SIGSEGV in mallocgc). The release binaries of Xray only pass by luck of the frame layout (they are built with -l=4). Not merged
# upstream: https://github.com/XTLS/Xray-core/pull/7274
set -euo pipefail

src="${1:?the Xray-core source folder}"
here="$(cd "$(dirname "$0")" && pwd)"
file="$src/proxy/wireguard/tun_linux.go"

if grep -q 'var data \[2\]unix.CapUserData' "$file"; then
  echo "Xray: capget is already fixed"
  exit 0
fi
# The code must be the one the patch is made for: a change upstream is looked at, not guessed at.
git -C "$src" apply --check "$here/xray_patch/capget.patch"
git -C "$src" apply "$here/xray_patch/capget.patch"
grep -q 'var data \[2\]unix.CapUserData' "$file"
echo "Xray: capget patched"
