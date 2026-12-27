#!/bin/sh
# Build the terminal on Linux or macOS. With --release it is optimized, and
# with --test it is a program that tests it. A word after that picks tests by
# their names. With --show or --offer it is only `vp show` or `vp offer`, in one
# file that also runs on other Linux computers.
# Needs libghostty-vt: tools/get-terminal-library.sh puts it in target/.
set -eu
cd "$(dirname "$0")/.."
target=${CARGO_TARGET_DIR:-target}
if [ "${1:-}" = --show ] || [ "${1:-}" = --offer ]; then
    one=${1#--}
    mkdir -p "$target/release"
    linker=
    if [ "$(uname)" = Linux ]; then linker="-target $(uname -m)-linux-musl -fllvm -flld"; fi
    # shellcheck disable=SC2086
    "${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip $linker -lc -femit-bin="$target/release/vp-$one" --dep viewport \
        -Mroot="terminal/${one}_main.zig" -Mviewport=zig/src/main.zig
    echo "$target/release/vp-$one"
    exit
fi
vt=${GHOSTTY_VT:-target/ghostty-vt}
[ -f "$vt/lib/libghostty-vt.a" ] || { echo "First run tools/get-terminal-library.sh" >&2; exit 1; }
kind=debug mode=Debug command=build-exe name=vp
case "${1:-}" in
    --release) kind=release mode=ReleaseSafe ;;
    --test) command="test --test-no-exec ${2:+--test-filter $2}" name=vp-test ;;
esac
cargo rustc --locked -p viewport-runtime --lib --crate-type cdylib $([ $kind = release ] && echo --release)
cargo build --locked -p viewport-module $([ $kind = release ] && echo --release)
if [ "$name" = vp-test ]; then
    # Apps for the tests: good ones, and one that is not. What a program offers
    # runs in the real `vp`.
    terminal/build.sh
    examples/monitor/build.sh
    examples/journal/build.sh --plain
    "${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip -target wasm32-freestanding -fno-entry -rdynamic -femit-bin=target/modules/bad.wasm terminal/bad_module.zig
fi
linker=
# With the target named, it uses the system's loader, as the Rust library does,
# even if Zig itself came with another one. For the linker see zig/build.zig.
if [ "$(uname)" = Linux ]; then linker="-target $(uname -m)-linux-gnu.2.36 -mcpu=baseline -fllvm -flld -fallow-shlib-undefined"; fi
# shellcheck disable=SC2086 # Several words each.
"${ZIG:-zig}" $command -O $mode $linker -Iinclude -I"$vt/include" -lc -L"$target/$kind" -lviewport_runtime -rpath "$(cd "$target/$kind" && pwd)" \
    -femit-bin="$target/$kind/$name" --dep viewport \
    -Mroot=terminal/main.zig -Mviewport=zig/src/main.zig "$vt/lib/libghostty-vt.a"
echo "$target/$kind/$name"
