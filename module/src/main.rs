//! Runs one app module (specs/modules.md). Whoever starts it writes messages to
//! its input and reads messages from its output. The first message in is the
//! module. After that this process locks itself in, and from then on neither
//! the module, nor a mistake in the engine, can reach anything but those two
//! pipes. Grants are kept by the other side, and never by this one.
//!
//! A message is: its length without this head (4 bytes), what it is (1 byte),
//! a number (4 bytes), and its contents. All numbers are little-endian.
mod sandbox;

use std::fs::File;
use std::io::{self, BufWriter, Read, Write};
use std::os::fd::FromRawFd;
use std::time::Instant;
use wasmi::{Caller, Config, Engine, Extern, Linker, Memory, Module, Store, StoreLimits, StoreLimitsBuilder, TypedFunc};

// 0 is from the viewer or for it, as frames of the protocol, and 1 a request of
// the module or the answer to it. For those the number says which.
/// The module ended. The contents say why.
const END: u8 = 2;
/// A line for whoever writes the module.
const LOG: u8 = 3;
/// The module dealt with everything so far. The number is how long the last
/// turn took, in microseconds.
const IDLE: u8 = 4;
const MODULE: u8 = 5;

const MOST_BYTES: usize = 64 << 20;
const MOST_MEMORY: usize = 512 << 20;
/// For each turn. Several seconds of work on an ordinary computer, which is
/// enough for a picture of 48 megapixels.
const FUEL: u64 = 10_000_000_000;

struct State {
    out: BufWriter<&'static File>,
    memory: Option<Memory>,
    limits: StoreLimits,
    begun: Instant,
    /// When it wants its next turn, in milliseconds since `begun`.
    wake: Option<f64>,
}

/// Never closed: that is one of the things that this process cannot do.
fn pipe(fd: i32) -> &'static File {
    Box::leak(Box::new(unsafe { File::from_raw_fd(fd) }))
}

fn write(out: &mut impl Write, kind: u8, id: u32, data: &[u8]) -> io::Result<()> {
    let mut head = [0; 9];
    head[..4].copy_from_slice(&(data.len() as u32).to_le_bytes());
    head[4] = kind;
    head[5..].copy_from_slice(&id.to_le_bytes());
    out.write_all(&head)?;
    out.write_all(data)
}

/// Null once the other side has closed.
fn read(from: &mut impl Read) -> io::Result<Option<(u8, u32, Vec<u8>)>> {
    let mut head = [0; 9];
    let mut at = 0;
    while at < head.len() {
        match from.read(&mut head[at..])? {
            0 if at == 0 => return Ok(None),
            0 => return Err(io::ErrorKind::UnexpectedEof.into()),
            n => at += n,
        }
    }
    let size = u32::from_le_bytes(head[..4].try_into().unwrap()) as usize;
    if size > MOST_BYTES {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut data = vec![0; size];
    from.read_exact(&mut data)?;
    Ok(Some((head[4], u32::from_le_bytes(head[5..].try_into().unwrap()), data)))
}

fn main() {
    let Err(why) = run() else { return };
    let mut out = pipe(1);
    let _ = write(&mut out, END, 0, why.as_bytes());
    std::process::exit(1);
}

fn run() -> Result<(), String> {
    // Without a buffer, so that `readable` knows of everything that waits.
    let mut input = pipe(0);
    let Some((MODULE, _, bytes)) = read(&mut input).map_err(|e| e.to_string())? else {
        return Err("no module".into());
    };
    sandbox::enter().map_err(|e| format!("this computer cannot lock it in: {e}"))?;

    let mut config = Config::default();
    config.consume_fuel(true);
    let engine = Engine::new(&config);
    let module = Module::new(&engine, &bytes).map_err(|e| format!("not a module that can run: {e}"))?;
    drop(bytes);
    let limits = StoreLimitsBuilder::new().memory_size(MOST_MEMORY).memories(1).tables(4).table_elements(1 << 20).instances(1).build();
    let mut store = Store::new(&engine, State { out: BufWriter::with_capacity(64 << 10, pipe(1)), memory: None, limits, begun: Instant::now(), wake: None });
    store.limiter(|s| &mut s.limits);
    let mut linker = Linker::new(&engine);
    offer(&mut linker).map_err(|e| e.to_string())?;
    store.set_fuel(FUEL).unwrap();
    let instance = linker.instantiate_and_start(&mut store, &module).map_err(explain)?;
    let missing = |name: &str| format!("the module has no {name}");
    let memory = instance.get_memory(&store, "memory").ok_or_else(|| missing("memory"))?;
    store.data_mut().memory = Some(memory);
    let start: TypedFunc<(), ()> = instance.get_typed_func(&store, "vp_start").map_err(|_| missing("vp_start"))?;
    let buffer: TypedFunc<u32, u32> = instance.get_typed_func(&store, "vp_buffer").map_err(|_| missing("vp_buffer"))?;
    let receive: TypedFunc<(u32, u32, u32), ()> = instance.get_typed_func(&store, "vp_receive").map_err(|_| missing("vp_receive"))?;
    let wake: TypedFunc<(), ()> = instance.get_typed_func(&store, "vp_wake").map_err(|_| missing("vp_wake"))?;

    turn(&mut store, |s| start.call(s, ()))?;
    loop {
        let left = store.data().wake.map(|at| (at - now(store.data())).max(0.0));
        if !sandbox::readable(0, left).map_err(|e| e.to_string())? {
            store.data_mut().wake = None;
            turn(&mut store, |s| wake.call(s, ()))?;
            continue;
        }
        let Some((kind, id, data)) = read(&mut input).map_err(|e| e.to_string())? else {
            return Ok(());
        };
        turn(&mut store, |s| {
            let at = buffer.call(&mut *s, data.len() as u32)?;
            memory.write(&mut *s, at as usize, &data).map_err(|_| wasmi::Error::new("vp_buffer gave no room"))?;
            receive.call(s, (u32::from(kind), id, data.len() as u32))
        })?;
    }
}

fn now(s: &State) -> f64 {
    // Whole milliseconds. Finer ones help to spy on other programs.
    s.begun.elapsed().as_millis() as f64
}

fn turn(store: &mut Store<State>, work: impl FnOnce(&mut Store<State>) -> Result<(), wasmi::Error>) -> Result<(), String> {
    store.set_fuel(FUEL).unwrap();
    let start = Instant::now();
    work(store).map_err(explain)?;
    let took = start.elapsed().as_micros().min(u128::from(u32::MAX)) as u32;
    let out = &mut store.data_mut().out;
    write(out, IDLE, took, &[]).and_then(|()| out.flush()).map_err(|e| e.to_string())
}

fn explain(e: wasmi::Error) -> String {
    match e.as_trap_code() {
        Some(wasmi::TrapCode::OutOfFuel) => "it worked for too long without a pause".into(),
        Some(code) => format!("it failed: {code}"),
        None => format!("it failed: {e}"),
    }
}

/// All that a module has.
fn offer(linker: &mut Linker<State>) -> Result<(), wasmi::Error> {
    linker.func_wrap("viewport", "send", |mut caller: Caller<State>, kind: u32, id: u32, at: u32, len: u32| -> Result<(), wasmi::Error> {
        let memory = match caller.data().memory {
            Some(m) => m,
            None => caller.get_export("memory").and_then(Extern::into_memory).ok_or_else(|| wasmi::Error::new("no memory"))?,
        };
        let (bytes, state) = memory.data_and_store_mut(&mut caller);
        let data = bytes.get(at as usize..).and_then(|b| b.get(..len as usize)).ok_or_else(|| wasmi::Error::new("sent what it does not have"))?;
        if kind > u32::from(LOG) || kind == u32::from(END) || data.len() > MOST_BYTES {
            return Err(wasmi::Error::new("sent something unknown"));
        }
        write(&mut state.out, kind as u8, id, data).map_err(|e| wasmi::Error::new(e.to_string()))
    })?;
    linker.func_wrap("viewport", "now", |caller: Caller<State>| now(caller.data()))?;
    // Since 1970, in UTC. Where the user is, the viewer says.
    linker.func_wrap("viewport", "date", |_: Caller<State>| {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_millis() as f64)
    })?;
    linker.func_wrap("viewport", "wake", |mut caller: Caller<State>, after: f64| {
        let at = now(caller.data()) + if after >= 1.0 { after } else { 1.0 };
        let wake = &mut caller.data_mut().wake;
        *wake = Some(wake.map_or(at, |old| old.min(at)));
    })?;
    Ok(())
}
