#!/bin/sh
# Build an app that implements vp_web_open, in freestanding C11 or Zig. Pass
# one source file and optionally a directory for the generated static site.
# A Zig app may import its own files, and Viewport as "viewport".
# Set VIEWPORT_CRATE to link an app crate with its own painter.
set -eu
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 APP.c|APP.zig [output-directory]" >&2
    exit 1
fi
root=$(cd "$(dirname "$0")/.." && pwd)
app=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
out=${2:-}
if [ -n "$out" ]; then mkdir -p "$out"; out=$(cd "$out" && pwd); fi
cd "$root"
target=${CARGO_TARGET_DIR:-target}
out=${out:-$target/viewport-web}
mkdir -p "$out" "$target"
. ./tools/wasm-bindgen.sh
zig=${ZIG:-zig}
crate=${VIEWPORT_CRATE:-viewport-runtime}
build=$(mktemp -d "$(cd "$target" && pwd)/web.XXXXXXXX")
trap 'rm -f "$build/client.o" "$build/viewer.o"; rmdir "$build"' EXIT
object() { # name, then what to build
    name=$1; shift
    "$zig" build-obj -OReleaseSmall -fPIC -fno-stack-check -fcompiler-rt -target wasm32-freestanding \
        -femit-bin="$build/$name.o" -Iinclude --dep viewport "$@" -Mviewport=zig/src/main.zig
}
case $app in
*.zig)
    object client "-Mroot=$app"
    set -- -Clink-arg="$build/client.o" ;;
*)
    "$zig" cc -std=c11 -Wall -Wextra -Werror -target wasm32-freestanding -Oz -Iinclude -c "$app" -o "$build/client.o"
    object viewer -Mroot=zig/src/embedded_c.zig
    set -- -Clink-arg="$build/client.o" -Clink-arg="$build/viewer.o" ;;
esac
cargo rustc --locked -p "$crate" --profile web --lib --crate-type cdylib \
    --no-default-features --target wasm32-unknown-unknown -- "$@"
"$bindgen" --target web --no-typescript --remove-name-section --remove-producers-section \
    --out-name viewport_runtime --out-dir "$out" \
    "$target/wasm32-unknown-unknown/web/$(echo "$crate" | tr - _).wasm"
cp runtime/web/index.html runtime/web/app.js host/web/viewport.js host/web/files.js "$out/"
echo "$out"
