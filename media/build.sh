#!/bin/sh
# Build vp-media on Linux from anywhere in the checkout. With --release it goes
# where the rest of a release is.
set -eu
cd "$(dirname "$0")/.."
kind=debug
if [ "${1:-}" = --release ]; then kind=release; fi
out=${CARGO_TARGET_DIR:-target}/$kind
mkdir -p "$out"
# shellcheck disable=SC2046 # Several words.
${CC:-cc} -std=c11 -O2 -Wall -Wextra -Werror -o "$out/vp-media" media/main.c $(pkg-config --cflags --libs libavcodec libavutil libswresample libswscale)
echo "$out/vp-media"
