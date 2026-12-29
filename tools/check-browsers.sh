#!/bin/sh
# Build the four browser apps, then test each in Chromium (WebGL2 and
# WebGPU) and Firefox, three browsers at a time.
# PLAYWRIGHT names an installed playwright/index.mjs. Optional: CHROMIUM and
# FIREFOX paths, SKIP_BUILD=1 to test the last build.
set -u
cd "$(dirname "$0")/.."
: "${PLAYWRIGHT:?set PLAYWRIGHT to an installed playwright/index.mjs}"
logs=${CARGO_TARGET_DIR:-target}/browser-tests
mkdir -p "$logs"
rm -f "$logs/failed"

build() { # Not in parallel: the builds share a target directory.
    "$@" >"$logs/build.log" 2>&1 || { tail -c 3000 "$logs/build.log"; echo "FAIL  $*"; exit 1; }
}
if [ -z "${SKIP_BUILD:-}" ]; then
    build examples/gallery/build.sh --web
    build examples/c/build.sh --web
    build examples/painter/build.sh --web
    build examples/display/build.sh --web
fi

run() { # label, browser, backend, test
    if BROWSER=$2 timeout 120 node "$4" "$3" >"$logs/$1.log" 2>&1; then
        echo "ok    $1"
    else
        echo "FAIL  $1"; tail -c 1500 "$logs/$1.log"; : >"$logs/failed"
    fi
}
for app in examples/c examples/painter examples/gallery examples/display; do
    name=$(echo "$app" | tr / -)
    run "$name-webgl" chromium webgl "$app/browser.mjs" &
    run "$name-webgpu" chromium webgpu "$app/browser.mjs" &
    run "$name-firefox" firefox webgl "$app/browser.mjs" &
    wait
done
[ ! -e "$logs/failed" ]
