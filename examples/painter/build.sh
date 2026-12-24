#!/bin/sh
# Build on Linux/macOS from anywhere in the checkout. --web builds a site.
set -eu
cd "$(dirname "$0")/../.."
target=${CARGO_TARGET_DIR:-target}
if [ "${1:-}" = --web ]; then
    VIEWPORT_CRATE=viewport-example-painter exec runtime/build-web.sh examples/painter/main.c "$target/painter-web"
fi
(cd zig && "${ZIG:-zig}" build c -Doptimize=ReleaseSmall)
cargo build --locked -p viewport-example-painter
target=$target/debug
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Iinclude examples/painter/main.c \
    -Lzig/zig-out/lib -lviewport_ui -L"$target" -lviewport_example_painter \
    -Wl,-rpath,"$(cd "$target" && pwd)" -lm -o "$target/viewport-painter"
echo "$target/viewport-painter"
