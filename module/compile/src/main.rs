//! Reads a module and writes code for this computer, which `vp-module` can run.
//! The module may be a stranger's, so this locks itself in before it looks at
//! it: a mistake in the compiler gives nothing but wrong code, which runs behind
//! the same lock. Nobody but `vp` may choose what is compiled, or keep it.
#[path = "../../sandbox.rs"]
mod sandbox;
#[path = "../../settings.rs"]
mod settings;

use std::io::{Read, Write};

const MOST_BYTES: u64 = 64 << 20;
/// Of processor time, in seconds, and of memory.
const LONGEST: u64 = 120;
const MOST_MEMORY: u64 = 8 << 30;

fn main() {
    if let Err(why) = run() {
        eprintln!("vp-compile: {why}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    // The app may already run without it, so this can wait for others.
    unsafe { libc::setpriority(libc::PRIO_PROCESS, 0, 5) };
    sandbox::limit(libc::RLIMIT_CPU, LONGEST).map_err(|e| e.to_string())?;
    sandbox::limit(libc::RLIMIT_AS, MOST_MEMORY).map_err(|e| e.to_string())?;
    let engine = settings::engine().map_err(|e| e.to_string())?;
    // Its threads have to run before the lock, which allows no new ones.
    rayon::ThreadPoolBuilder::new()
        .build_global()
        .map_err(|e| e.to_string())?;
    rayon::broadcast(|_| ());
    // With many threads, the memory allocator wants to know how many processors
    // there are, and looks for that in files.
    let refused = [libc::SYS_openat, libc::SYS_sched_getaffinity];
    sandbox::enter(&refused).map_err(|e| format!("this computer cannot lock it in: {e}"))?;

    let mut module = Vec::new();
    std::io::stdin()
        .take(MOST_BYTES + 1)
        .read_to_end(&mut module)
        .map_err(|e| e.to_string())?;
    if module.len() as u64 > MOST_BYTES {
        return Err("too large".into());
    }
    let code = engine
        .precompile_module(&module)
        .map_err(|e| format!("{e:#}"))?;
    let mut out = std::io::stdout();
    out.write_all(&code)
        .and_then(|()| out.flush())
        .map_err(|e| e.to_string())
}
