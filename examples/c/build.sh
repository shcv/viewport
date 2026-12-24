#!/bin/sh
# Build on Linux/macOS from anywhere in the checkout.
set -eu
cd "$(dirname "$0")/../.."
if [ "${1:-}" = --web ]; then exec runtime/build-web.sh examples/c/panel.c; fi
(cd zig && "${ZIG:-zig}" build c -Doptimize=ReleaseSmall)
cargo rustc --locked -p viewport-runtime --lib --crate-type cdylib
target=${CARGO_TARGET_DIR:-target}/debug
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Iinclude examples/c/panel.c \
    -Lzig/zig-out/lib -lviewport_ui -L"$target" -lviewport_runtime \
    -Wl,-rpath,"$(cd "$target" && pwd)" -lm -o "$target/viewport-panel"
echo "$target/viewport-panel"
