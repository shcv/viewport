# Source from browser builders after selecting the workspace target path.
version=0.2.130
bindgen=${WASM_BINDGEN:-}
if [ -z "$bindgen" ]; then
    if [ -x "$target/tools/bin/wasm-bindgen" ]; then
        bindgen="$target/tools/bin/wasm-bindgen"
    else
        bindgen=wasm-bindgen
    fi
fi
if [ "$("$bindgen" --version 2>/dev/null || true)" != "wasm-bindgen $version" ]; then
    echo "Install wasm-bindgen in this workspace with the following command from the current directory" >&2
    echo "cargo install --locked --root '$target/tools' wasm-bindgen-cli --version $version" >&2
    exit 1
fi
