#!/usr/bin/env bash
# Re-downloads the pinned wgpu-native release (see VERSION.md) and installs
# a stripped lib/libwgpu_native.so next to this script. Safe to re-run.
set -euo pipefail

VERSION="v22.1.0.5"
URL="https://github.com/gfx-rs/wgpu-native/releases/download/${VERSION}/wgpu-linux-x86_64-release.zip"
SHA256="851984418f237aae593cda2a6f44a03afc1cc6e444662222ed2f9f6bc4c776fc"

cd "$(dirname "${BASH_SOURCE[0]}")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Fetching ${URL} ..."
curl -sL -o "$tmp/wgpu.zip" "$URL"

echo "$SHA256  $tmp/wgpu.zip" | sha256sum -c -

unzip -o -q "$tmp/wgpu.zip" -d "$tmp/extracted"

mkdir -p lib
strip --strip-unneeded -o lib/libwgpu_native.so "$tmp/extracted/lib/libwgpu_native.so"

echo "Installed $(du -h lib/libwgpu_native.so | cut -f1) lib/libwgpu_native.so"
