#!/bin/sh
# Build the module. `vp --pack` says in the file what it is and what it wants, so
# build the terminal first (terminal/build.sh). With --plain it is left without.
set -eu
cd "$(dirname "$0")/../.."
mkdir -p target/modules
out=target/modules/journal.wasm
[ "${1:-}" != --plain ] || out=target/modules/journal.plain.wasm
"${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip -target wasm32-freestanding -mcpu=generic+bulk_memory+sign_ext+nontrapping_fptoint \
    -fno-entry -rdynamic -femit-bin="$out" --dep viewport \
    -Mroot=examples/journal/main.zig -Mviewport=zig/src/main.zig
[ "${1:-}" != --plain ] || exit 0
vp=${VP:-target/debug/vp}
[ -x "$vp" ] || vp=target/release/vp
${LOADER:-} "$vp" --pack target/modules/journal.wasm --about examples/journal/app.json
echo target/modules/journal.wasm
