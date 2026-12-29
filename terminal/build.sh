#!/bin/sh
# Build the terminal on Linux or macOS. With --release it is optimized, and
# with --test it is a program that tests it. A word after that picks tests by
# their names. With --small it is `vp` without a window, in one file that also
# runs on other Linux computers, for servers.
# Needs libghostty-vt: tools/get-terminal-library.sh puts it in target/.
set -eu
cd "$(dirname "$0")/.."
target=${CARGO_TARGET_DIR:-target}
if [ "${1:-}" = --small ]; then
    mkdir -p "$target/release"
    linker=
    if [ "$(uname)" = Linux ]; then linker="-target $(uname -m)-linux-musl -fllvm -flld"; fi
    # shellcheck disable=SC2086
    "${ZIG:-zig}" build-exe -O ReleaseSmall -fstrip $linker -lc -femit-bin="$target/release/vp-small" --dep viewport \
        -Mroot=terminal/small_main.zig -Mviewport=zig/src/main.zig
    echo "$target/release/vp-small"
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
# What runs modules and what compiles them. Always optimized, and each by
# itself, so that the first has nothing of the compiler.
mkdir -p "$target/$kind"
for program in module compile; do
    CARGO_TARGET_DIR=$target/module cargo build --locked --release --manifest-path module/Cargo.toml -p viewport-$program
    cp -p "$target/module/release/vp-$program" "$target/$kind/.vp-$program"
    mv -f "$target/$kind/.vp-$program" "$target/$kind/vp-$program"
done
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
# What shows pictures and documents lies beside it.
[ "$name" != vp ] || VP="$target/$kind/vp" viewers/build.sh "$target/$kind/modules"
