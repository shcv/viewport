//! What `vp-compile` and `vp-module` have to agree about.
use wasmtime::{Config, Engine};

/// The same kinds of modules as the interpreter takes (run/src/interpreted.rs).
pub fn engine() -> wasmtime::Result<Engine> {
    let mut config = Config::new();
    config.consume_fuel(true);
    // This would need a file in memory, which the lock does not allow.
    config.memory_init_cow(false);
    config
        .wasm_multi_memory(false)
        .wasm_memory64(false)
        .wasm_tail_call(false)
        .wasm_relaxed_simd(false);
    // It would come before the reason in what the user reads.
    config.wasm_backtrace_max_frames(None);
    Engine::new(&config)
}
