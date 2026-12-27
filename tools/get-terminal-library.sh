#!/bin/sh
# Build libghostty-vt, which terminal/ uses to understand what programs print,
# into target/ghostty-vt. It needs a newer Zig than the rest of this project, so
# that comes too: from ziglang.org into target/, or set ZIG_FOR_VT to another.
set -eu
cd "$(dirname "$0")/.."
version=vt-1.1.0 commit=58deb5fb92503433c9da25047f9e7932b0ef1a2c
root=$(pwd)/target
zig=${ZIG_FOR_VT:-}
mkdir -p "$root"
if [ -z "$zig" ]; then
    zig=$root/zig17/x/zig
    if [ ! -x "$zig" ]; then
        case "$(uname -sm)" in
            "Linux x86_64") name=zig-x86_64-linux-0.17.1 sum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
            *) echo "Set ZIG_FOR_VT to Zig 0.17" >&2; exit 1 ;;
        esac
        mkdir -p "$root/zig17/x"
        curl -fsSL -o "$root/zig17/zig.tar.xz" "https://ziglang.org/download/0.17.1/$name.tar.xz"
        echo "$sum  $root/zig17/zig.tar.xz" | sha256sum -c - >&2
        tar -xJf "$root/zig17/zig.tar.xz" -C "$root/zig17/x" --strip-components=1
        rm "$root/zig17/zig.tar.xz"
    fi
fi
source=$root/ghostty-src/g
[ -d "$source" ] || git -c advice.detachedHead=false clone --depth 1 --branch "$version" https://github.com/ghostty-org/ghostty.git "$source"
[ "$(git -C "$source" rev-parse HEAD)" = "$commit" ] || { echo "$source is not $version as it was reviewed" >&2; exit 1; }
cd "$source"
ZIG_GLOBAL_CACHE_DIR=$root/zig17/cache "$zig" build -Demit-lib-vt -Doptimize=ReleaseFast -j2 --prefix "$root/ghostty-vt"
echo "$root/ghostty-vt"
