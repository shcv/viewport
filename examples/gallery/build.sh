#!/bin/sh
# Build on Linux/macOS from anywhere in the checkout: a program, or with
# --web a static site in target/gallery-web.
set -eu
cd "$(dirname "$0")/../.."
target=${CARGO_TARGET_DIR:-target}
if [ "${1:-}" = --web ]; then exec runtime/build-web.sh examples/gallery/app.zig "$target/gallery-web"; fi
cargo rustc --locked -p viewport-runtime --lib --crate-type cdylib
linker=
if [ "$(uname)" = Linux ]; then linker="-fllvm -flld"; fi # See zig/build.zig.
# shellcheck disable=SC2086
"${ZIG:-zig}" build-exe $linker -Iinclude -lc -L"$target/debug" -lviewport_runtime -rpath "$(cd "$target/debug" && pwd)" \
    -femit-bin="$target/debug/viewport-gallery" --dep viewport -Mroot=examples/gallery/main.zig -Mviewport=zig/src/main.zig
echo "$target/debug/viewport-gallery"
