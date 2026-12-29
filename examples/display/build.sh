#!/bin/sh
# Build on Linux/macOS from anywhere in the checkout: a program, or with
# --web a static site in target/display-web. With --release it is optimized,
# which is several times faster to run and slower to build.
set -eu
cd "$(dirname "$0")/../.."
target=${CARGO_TARGET_DIR:-target}
if [ "${1:-}" = --web ]; then exec runtime/build-web.sh examples/display/display.zig "$target/display-web"; fi
kind=debug mode=Debug
if [ "${1:-}" = --release ]; then kind=release mode=ReleaseSafe; fi
cargo rustc --locked -p viewport-runtime --lib --crate-type cdylib ${1:-}
linker=
if [ "$(uname)" = Linux ]; then linker="-fllvm -flld"; fi # See zig/build.zig.
# shellcheck disable=SC2086
"${ZIG:-zig}" build-exe -O $mode $linker -Iinclude -lc -L"$target/$kind" -lviewport_runtime -rpath "$(cd "$target/$kind" && pwd)" \
    -femit-bin="$target/$kind/viewport-display" --dep viewport -Mroot=examples/display/main.zig -Mviewport=zig/src/main.zig
echo "$target/$kind/viewport-display"
