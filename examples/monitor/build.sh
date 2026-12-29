#!/bin/sh
# Build both parts on Linux: the module, and the program that has it inside and
# runs on any Linux computer. `vp --pack` says in the module what it is, so build
# the terminal first (terminal/build.sh).
set -eu
cd "$(dirname "$0")/../.."
mkdir -p target/modules target/debug
"${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip -target wasm32-freestanding -mcpu=generic+bulk_memory+sign_ext+nontrapping_fptoint \
    -fno-entry -rdynamic -femit-bin=target/modules/monitor.wasm --dep viewport \
    -Mroot=examples/monitor/front.zig -Mviewport=zig/src/main.zig
vp=${VP:-target/debug/vp}
[ -x "$vp" ] || vp=target/release/vp
${LOADER:-} "$vp" --pack target/modules/monitor.wasm --about examples/monitor/app.json
"${ZIG:-zig}" build-exe -O ReleaseSafe -target "$(uname -m)-linux-musl" -fllvm -flld -lc -femit-bin=target/debug/viewport-monitor \
    --dep viewport --dep front -Mroot=examples/monitor/main.zig -Mviewport=zig/src/main.zig -Mfront=target/modules/monitor.wasm
echo target/debug/viewport-monitor
