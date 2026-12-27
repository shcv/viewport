#!/bin/sh
# Build on Linux or macOS. It needs neither a window nor the runtime.
set -eu
cd "$(dirname "$0")/../.."
mkdir -p target/debug
linker=
if [ "$(uname)" = Linux ]; then linker="-target $(uname -m)-linux-musl -fllvm -flld"; fi # See zig/build.zig.
# shellcheck disable=SC2086
"${ZIG:-zig}" build-exe $linker -lc -femit-bin=target/debug/viewport-report --dep viewport \
    -Mroot=examples/report/main.zig -Mviewport=zig/src/main.zig
echo target/debug/viewport-report
