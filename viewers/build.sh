#!/bin/sh
# Build the viewers: modules that each show one kind of file. They go to the
# folder that is named, or target/debug/modules, where `vp` finds them. It also
# packs them, so build the terminal first; terminal/build.sh does both.
set -eu
cd "$(dirname "$0")/.."
to=${1:-target/debug/modules}
mkdir -p "$to"
rust=$PWD/target/viewers
for name in picture pdf; do
    # The features are those that vp-module has. SIMD makes pages a third
    # faster, but PNG slower.
    simd=
    [ $name = picture ] || simd=+simd128
    CARGO_TARGET_DIR=$rust$simd RUSTFLAGS="${simd:+-C target-feature=$simd}" cargo build --quiet --locked --release \
        --target wasm32-unknown-unknown --manifest-path viewers/Cargo.toml -p viewer-$name
    "${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip -target wasm32-freestanding -mcpu=generic+bulk_memory+sign_ext+nontrapping_fptoint+multivalue+mutable_globals+reference_types$simd \
        -fno-entry -rdynamic -femit-bin="$to/$name.wasm" --dep viewport \
        "-Mroot=viewers/$name/main.zig" -Mviewport=zig/src/main.zig "$rust$simd/wasm32-unknown-unknown/release/libviewer_$name.a"
    ${LOADER:-} "${VP:-target/debug/vp}" --pack "$to/$name.wasm" --about "viewers/$name/app.json"
done
echo "$to"
