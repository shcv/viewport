//! The C application and the UI library link into the same WebAssembly
//! module. Only browser events and the semantic snapshot cross into JS.
use crate::{callback::{CApp, Callback}, painter::Handle};
use std::{ffi::c_void, ptr};
use viewport_gfx::{Gfx,wgpu::Backends};
use viewport_host::Event;
use viewport_text::c::{Context,Table};
use wasm_bindgen::prelude::*;

#[repr(C)]
struct Client {
    user: *mut c_void,
    update: Option<Callback>,
    destroy: Option<unsafe extern "C" fn(*mut c_void)>,
    painter: *mut Handle,
}

unsafe extern "C" {
    #[allow(improper_ctypes)]
    fn vp_web_open(table: *const Table, out: *mut Client) -> i32;
}

impl Drop for Client {
    fn drop(&mut self) {
        if let Some(drop) = self.destroy {
            // SAFETY: the application's factory transfers one instance.
            unsafe { drop(self.user) };
        }
    }
}

/// Field order ensures client destruction precedes table and engine.
#[wasm_bindgen]
pub struct BrowserApp {
    app: CApp,
    /// For the next "move".
    trail: Vec<u8>,
    _client: Client,
    _table: Box<Table>,
    _text: Box<Context>,
}

#[wasm_bindgen]
impl BrowserApp {
    pub async fn open(canvas: web_sys::HtmlCanvasElement, scale: f32, backend: &str) -> Result<BrowserApp,String> {
        console_error_panic_hook::set_once();
        let backends = match backend {
            "webgl" => Backends::GL,
            "webgpu" => Backends::BROWSER_WEBGPU,
            _ => Backends::BROWSER_WEBGPU | Backends::GL,
        };
        let gfx = Gfx::canvas(canvas,backends).await?;
        let mut text = Box::<Context>::default();
        let table = Box::new(Table::new(&mut *text));
        let mut client = Client { user: ptr::null_mut(), update: None, destroy: None, painter: ptr::null_mut() };
        // SAFETY: the C factory writes into a single initialized descriptor.
        let status = unsafe { vp_web_open(&*table, &mut client) };
        if status != 0 { return Err(format!("vp_web_open failed ({status})")); }
        // SAFETY: a successful factory gives up its painter.
        let painter = unsafe { Handle::take(client.painter) };
        let update = client.update.ok_or("missing application callback")?;
        // SAFETY: all borrowed resources are owned by the returned wrapper.
        let app = unsafe { CApp::start(gfx, scale, update, client.user, painter) }?;
        Ok(Self { app, trail: Vec::new(), _client: client, _table: table, _text: text })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn dispatch(&mut self, kind: &str, text: &str, target: u32, x: f32, y: f32, modifiers: u32, a: u32, b: u32, dx: f32, dy: f32, zoom: f32) -> Result<bool,String> {
        self.app.event(Event { kind, text, target, x, y, modifiers, a, b, dx, dy, zoom, data: &std::mem::take(&mut self.trail) })
    }
    /// The points of the next "move". See "trail" in viewport.h.
    pub fn trail(&mut self, points: &[f32]) { self.trail = points.iter().flat_map(|v| v.to_le_bytes()).collect(); }
    pub fn same(&self) -> bool { self.app.same }
    /// The answer to a request. See "file" in viewport.h.
    pub fn file(&mut self, id: u32, status: u32, more: u32, text: &str, data: &[u8]) -> Result<bool,String> {
        self.app.event(Event { text, target: id, a: status, b: more, data, ..Event::new("file") })
    }
    pub fn data(&self) -> Vec<u8> { self.app.data.clone() }
    pub fn set_less_motion(&mut self, yes: bool) { self.app.less_motion = yes; }
    pub fn set_command_key(&mut self, yes: bool) { self.app.command_key = yes; }
    pub fn state(&self) -> String { self.app.state.clone() }
    pub fn backend(&self) -> String { format!("{:?} {}", self.app.device.gfx.info.backend, self.app.device.gfx.info.name) }
    pub fn resize(&mut self, width: u32, height: u32, scale: f32) -> Result<(),String> { self.app.resize_view(width, height, scale) }
    pub fn draw(&mut self) -> Result<bool,String> { self.app.device.draw() }
}
