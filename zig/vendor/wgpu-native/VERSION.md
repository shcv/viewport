# Vendored wgpu-native

- **Version**: `v22.1.0.5` (tag on [gfx-rs/wgpu-native](https://github.com/gfx-rs/wgpu-native/releases))
- **Platform**: `linux-x86_64`, release (non-debug) build
- **Source**: `https://github.com/gfx-rs/wgpu-native/releases/download/v22.1.0.5/wgpu-linux-x86_64-release.zip`
- **Archive sha256**: `851984418f237aae593cda2a6f44a03afc1cc6e444662222ed2f9f6bc4c776fc`

## Why v22, not the latest release

The latest releases (v25+) require `GLIBC_2.43` symbols in their prebuilt
`libwgpu_native` (specifically `asinf`/`acosf`/`sinhf`/`coshf`, pulled in by a
GL-backend dependency) — those symbol versions are only a few months old and
newer than most installed glibcs as of this writing. v22.1.0.5's shared
library tops out at `GLIBC_2.28` (verified via `readelf -sV`), which any
reasonably current Linux runs. v22 also predates the `WGPUStringView`-based
string ABI churn in the webgpu-headers spec, so its C header
(`include/webgpu/webgpu.h`) uses plain `char const *` labels — a simpler,
more stable target for hand-written bindings than the newer spec.

## What's vendored vs. gitignored

- `include/` (headers, ~93 KB total) — **committed**, small and stable.
- `lib/libwgpu_native.so` (~7.3 MB, stripped) — **gitignored** (see repo-root
  `.gitignore`); fetch it with `./fetch.sh` before running GPU tests/demo.
  `zig build test` does not need this file present: the GPU code loads it at
  *runtime* via `std.DynLib` (see `../../src/viewer/gpu/wgpu_native.zig`), so
  its absence just means the GPU tests skip (`error.SkipZigTest`), not that
  the build fails.

## Re-fetching

```sh
cd zig/vendor/wgpu-native && ./fetch.sh
```

Downloads the same pinned archive above, verifies its sha256, extracts
`lib/libwgpu_native.so`, and strips debug symbols (matching what's described
here). Requires `curl`, `unzip`, `sha256sum`, `strip` on `PATH`.
