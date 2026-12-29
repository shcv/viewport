//! Runs one app module (specs/modules.md). Whoever starts it writes messages to
//! its input and reads messages from its output. The first message in is the
//! module, or before that the file with its code, if `vp-compile` made one.
//! After that this process locks itself in, and from then on neither the
//! module, nor a mistake in the engine, can reach anything but those two pipes.
//! Grants are kept by the other side, and never by this one.
//!
//! A message is: its length without this head (4 bytes), what it is (1 byte),
//! a number (4 bytes), and its contents. All numbers are little-endian.
mod compiled;
mod interpreted;
#[path = "../../sandbox.rs"]
mod sandbox;
#[path = "../../settings.rs"]
mod settings;

use std::fs::File;
use std::io::{self, BufWriter, Read, Write};
use std::os::fd::FromRawFd;
use std::time::Instant;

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
/// To this: the path of the module's code. Back: why that was of no use, or
/// nothing if it is.
const CODE: u8 = 6;

const MOST_BYTES: usize = 64 << 20;
const MOST_MEMORY: usize = 512 << 20;
/// For each turn. Several seconds of work on an ordinary computer, which is
/// enough for a picture of 48 megapixels.
const FUEL: u64 = 10_000_000_000;

pub struct State {
    out: BufWriter<&'static File>,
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
    Ok(Some((
        head[4],
        u32::from_le_bytes(head[5..].try_into().unwrap()),
        data,
    )))
}

fn main() {
    let Err(why) = run() else { return };
    let mut out = pipe(1);
    let _ = write(&mut out, END, 0, why.as_bytes());
    std::process::exit(1);
}

/// A module that is running, whatever runs it. Errors are for the user.
trait App {
    fn state(&mut self) -> &mut State;
    /// Each of these gets `FUEL`.
    fn start(&mut self) -> Result<(), String>;
    fn receive(&mut self, kind: u8, id: u32, data: &[u8]) -> Result<(), String>;
    fn wake(&mut self) -> Result<(), String>;
}

fn run() -> Result<(), String> {
    // Without a buffer, so that `readable` knows of everything that waits.
    let mut input = pipe(0);
    let mut code = None;
    let bytes = loop {
        match read(&mut input).map_err(|e| e.to_string())? {
            Some((CODE, _, path)) => {
                // Files are out of reach later, and so is new code.
                let got = compiled::load(&path);
                let why = got.as_ref().err().map_or("", String::as_str);
                write(&mut pipe(1), CODE, 0, why.as_bytes()).map_err(|e| e.to_string())?;
                code = got.ok();
            }
            Some((MODULE, _, bytes)) => break bytes,
            _ => return Err("no module".into()),
        }
    };
    sandbox::enter(&[]).map_err(|e| format!("this computer cannot lock it in: {e}"))?;

    let state = State {
        out: BufWriter::with_capacity(64 << 10, pipe(1)),
        begun: Instant::now(),
        wake: None,
    };
    let mut app: Box<dyn App> = match code {
        Some(code) => Box::new(compiled::Compiled::new(&code, state)?),
        None => Box::new(interpreted::Interpreted::new(&bytes, state)?),
    };
    drop(bytes);
    turn(&mut *app, |a| a.start())?;
    loop {
        let state = app.state();
        let left = state.wake.map(|at| (at - state.now()).max(0.0));
        if !sandbox::readable(0, left).map_err(|e| e.to_string())? {
            state.wake = None;
            turn(&mut *app, |a| a.wake())?;
            continue;
        }
        let Some((kind, id, data)) = read(&mut input).map_err(|e| e.to_string())? else {
            return Ok(());
        };
        turn(&mut *app, |a| a.receive(kind, id, &data))?;
    }
}

fn turn(
    app: &mut dyn App,
    work: impl FnOnce(&mut dyn App) -> Result<(), String>,
) -> Result<(), String> {
    let start = Instant::now();
    work(app)?;
    let took = start.elapsed().as_micros().min(u128::from(u32::MAX)) as u32;
    let out = &mut app.state().out;
    write(out, IDLE, took, &[])
        .and_then(|()| out.flush())
        .map_err(|e| e.to_string())
}

const TOO_LONG: &str = "it worked for too long without a pause";

fn missing(name: &str) -> String {
    format!("the module has no {name}")
}

/// All that a module has: these, by the same names.
impl State {
    fn send(&mut self, memory: &[u8], kind: u32, id: u32, at: u32, len: u32) -> Result<(), String> {
        let data = memory
            .get(at as usize..)
            .and_then(|b| b.get(..len as usize))
            .ok_or("sent what it does not have")?;
        if kind > u32::from(LOG) || kind == u32::from(END) || data.len() > MOST_BYTES {
            return Err("sent something unknown".into());
        }
        write(&mut self.out, kind as u8, id, data).map_err(|e| e.to_string())
    }

    fn now(&self) -> f64 {
        // Whole milliseconds. Finer ones help to spy on other programs.
        self.begun.elapsed().as_millis() as f64
    }

    /// Since 1970, in UTC. Where the user is, the viewer says.
    fn date(&self) -> f64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0.0, |d| d.as_millis() as f64)
    }

    fn wake(&mut self, after: f64) {
        let at = self.now() + if after >= 1.0 { after } else { 1.0 };
        self.wake = Some(self.wake.map_or(at, |old| old.min(at)));
    }
}
