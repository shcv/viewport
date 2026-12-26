//! One C callback and one borrowed frame contract, for a native window or a canvas.
use crate::{device::Device, painter::Handle};
use std::ffi::c_void;
use viewport_gfx::{DrawList,Gfx};
use viewport_host::Event;

#[repr(C)]
pub struct View {
    width: f32,
    height: f32,
    scale: f32,
}

#[repr(C)]
struct Bytes {
    ptr: *const u8,
    len: usize,
}

impl From<&[u8]> for Bytes {
    fn from(s: &[u8]) -> Self { Self { ptr: s.as_ptr(), len: s.len() } }
}

impl From<&str> for Bytes {
    fn from(s: &str) -> Self { Self { ptr: s.as_ptr(), len: s.len() } }
}

#[repr(C)]
pub struct Input {
    kind: Bytes,
    text: Bytes,
    x: f32,
    y: f32,
    target: u32,
    modifiers: u32,
    a: u32,
    b: u32,
    dx: f32,
    dy: f32,
    zoom: f32,
    time: f64,
    less_motion: u32,
    command_key: u32,
    data: Bytes,
}

/// Milliseconds from some starting point, never zero.
#[cfg(not(target_arch = "wasm32"))]
fn now() -> f64 {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    START.get_or_init(std::time::Instant::now).elapsed().as_secs_f64() * 1000. + 1.
}

#[cfg(target_arch = "wasm32")]
#[wasm_bindgen::prelude::wasm_bindgen]
extern "C" {
    #[wasm_bindgen(js_namespace = performance)]
    fn now() -> f64;
}

#[repr(C)]
pub struct Frame {
    scene: DrawList,
    state: Bytes,
    data: Bytes,
    same: u32,
}

pub(crate) type Callback = unsafe extern "C" fn(*mut c_void, *const View, *const Input, *mut Frame) -> i32;

pub(crate) struct CApp {
    pub(crate) device: Device,
    callback: Callback,
    user: *mut c_void,
    view: View,
    pub(crate) state: String,
    /// What to write to files, for the requests in the state.
    pub(crate) data: Vec<u8>,
    /// The last event changed nothing.
    pub(crate) same: bool,
    /// The user prefers less motion.
    pub(crate) less_motion: bool,
    /// "mod" in shortcuts is Command.
    pub(crate) command_key: bool,
}

impl CApp {
    /// # Safety
    /// The callback must initialize the frame on success, lending its
    /// contents until the next event. The context outlives this instance.
    pub(crate) unsafe fn start(gfx: Gfx, scale: f32, callback: Callback, user: *mut c_void, painter: Option<Handle>) -> Result<Self,String> {
        let (w,h) = gfx.size;
        if !scale.is_finite() || scale <= 0. { return Err("invalid display scale".into()); }
        let view = View { width: w as f32 / scale, height: h as f32 / scale, scale };
        let mut app = Self { device: Device::new(gfx), callback, user, view, state: String::new(), data: Vec::new(), same: false, less_motion: false, command_key: cfg!(target_os = "macos") };
        app.device.painter = painter;
        app.event(Event::new("layout"))?;
        Ok(app)
    }

    pub(crate) fn resize_view(&mut self, width: u32, height: u32, scale: f32) -> Result<(), String> {
        if !scale.is_finite() || scale <= 0. { return Err("invalid display scale".into()); }
        self.device.resize(width, height)?;
        self.view = View { width: width as f32 / scale, height: height as f32 / scale, scale };
        self.event(Event::new("layout"))?;
        Ok(())
    }

    pub(crate) fn event(&mut self, e: Event) -> Result<bool, String> {
        let input = Input {
            kind: e.kind.into(), text: e.text.into(), x: e.x, y: e.y,
            target: e.target, modifiers: e.modifiers, a: e.a, b: e.b, dx: e.dx, dy: e.dy, zoom: e.zoom,
            time: now(), less_motion: self.less_motion.into(), command_key: self.command_key.into(),
            data: e.data.into(),
        };
        let mut frame = std::mem::MaybeUninit::<Frame>::uninit();
        // SAFETY: callback and user context remain valid for the entire
        // event loop. Frame borrows until the next callback on success.
        let handled = unsafe { (self.callback)(self.user, &self.view, &input, frame.as_mut_ptr()) };
        if handled < 0 { return Err(format!("application rejected {} ({handled})", e.kind)); }
        let frame = unsafe { frame.assume_init() };
        self.same = frame.same != 0;
        if self.same { return Ok(handled != 0); }
        if frame.state.ptr.is_null() || frame.state.len == 0 { return Err("missing frame state".into()); }
        let state = unsafe { std::slice::from_raw_parts(frame.state.ptr, frame.state.len) };
        self.state.clear();
        self.state.push_str(std::str::from_utf8(state).map_err(|e| e.to_string())?);
        self.data.clear();
        if frame.data.len > 0 {
            if frame.data.ptr.is_null() { return Err("missing file contents".into()); }
            self.data.extend_from_slice(unsafe { std::slice::from_raw_parts(frame.data.ptr, frame.data.len) });
        }
        unsafe { self.device.prepare(&frame.scene)?; }
        Ok(handled != 0)
    }
}

