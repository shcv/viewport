//! Own the native window and forward events synchronously to a C app.
use super::{device::backends, callback::{CApp, Callback}, guard, painter::Handle, string};
use std::{ffi::{c_char, c_void}, sync::Mutex};
use viewport_gfx::Gfx;
use viewport_host::{Event, desktop::{self, Application, Options, Waker, winit::window::Window}};

#[repr(C)]
pub struct Settings {
    title: *const c_char,
    width: u32,
    height: u32,
    backend: u32,
    frame_limit: u32,
    painter: *mut Handle,
}

impl Application for CApp {
    fn dispatch(&mut self, _: &Window, e: Event) -> Result<bool, String> { self.event(e) }
    fn state(&self) -> &str { &self.state }
    fn same(&self) -> bool { self.same }
    fn data(&self) -> &[u8] { &self.data }

    fn resize(&mut self, width: u32, height: u32, scale: f32) -> Result<(), String> {
        self.resize_view(width, height, scale)
    }

    fn draw(&mut self) -> Result<bool, String> { self.device.draw() }
    fn woken(&mut self, _: &Window) -> Result<(), String> { self.event(Event::new("layout")).map(|_| ()) }
}

static WAKER: Mutex<Option<Waker>> = Mutex::new(None);

/// Build the page again soon. From any thread, and without effect while no
/// window is open.
#[unsafe(no_mangle)]
pub extern "C" fn vp_window_wake() {
    if let Ok(waker) = WAKER.lock() && let Some(waker) = &*waker { waker.wake(); }
}

/// # Safety
/// Call once on the main thread with a live options record, a function
/// that initializes Frame on success and a context valid until return.
/// Callbacks must not unwind across the language boundary.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_window_run(settings: *const Settings, callback: Option<Callback>, user: *mut c_void) -> i32 {
    guard(-1, || {
        // SAFETY: settings and title are borrowed for this call.
        let s = unsafe { settings.as_ref() }.ok_or("missing window settings")?;
        let painter = unsafe { Handle::take(s.painter) };
        let callback = callback.ok_or("missing frame callback")?;
        let mut opts = Options::default();
        if !s.title.is_null() { opts.title = unsafe { string(s.title)? }.to_owned(); }
        if s.width > 0 { opts.width = s.width; }
        if s.height > 0 { opts.height = s.height; }
        opts.frames = (s.frame_limit != 0).then_some(s.frame_limit);
        let backend = backends(s.backend)?;
        let result = desktop::run(opts, move |window, waker| {
            if let Ok(mut to) = WAKER.lock() { *to = Some(waker); }
            let size = window.inner_size();
            let scale = window.scale_factor() as f32;
            let gfx = pollster::block_on(Gfx::window(window, size.width, size.height, backend))?;
            // SAFETY: the caller keeps the callback and context alive.
            unsafe { CApp::start(gfx, scale, callback, user, painter) }
        });
        if let Ok(mut to) = WAKER.lock() { *to = None; }
        result?;
        Ok(0)
    })
}
