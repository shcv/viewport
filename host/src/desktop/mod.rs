//! A native window for the embedded viewer. The application owns its
//! renderer and content. The adapter owns platform input, IME positioning,
//! clipboard and the accessibility tree. An idle window does not poll.
mod access;
mod system;
mod contacts;
mod files;
use super::Event;
use accesskit_winit::{Adapter, Event as AccessEvent, WindowEvent as AccessEventKind};
use arboard::Clipboard;
use serde::Deserialize;
use serde_json::value::RawValue;
use std::{sync::Arc, time::{Duration, Instant}};
pub use winit;
use winit::{
    application::ApplicationHandler,
    dpi::{LogicalPosition, LogicalSize},
    event::{ElementState, KeyEvent, MouseButton, MouseScrollDelta, TouchPhase, WindowEvent},
    event_loop::{ActiveEventLoop, ControlFlow, EventLoop, EventLoopProxy},
    keyboard::{Key, ModifiersState, NamedKey},
    window::{CursorIcon, Window, WindowId},
};

/// The state JSON contains "ui" (a Viewport snapshot), optionally "cursor",
/// plus any other app-specific data. All event coordinates are logical.
pub trait Application {
    fn state(&self) -> &str;
    /// The last event changed nothing: neither the state nor what to draw.
    fn same(&self) -> bool { false }
    fn dispatch(&mut self, window: &Window, event: Event) -> Result<bool, String>;
    /// What to write to the files that "requests" in the state asks to save.
    fn data(&self) -> &[u8] { &[] }
    fn resize(&mut self, width: u32, height: u32, scale: f32) -> Result<(), String>;
    fn draw(&mut self) -> Result<bool, String>;
    /// After `Waker::wake`. Take what another thread left for this one.
    fn woken(&mut self, _window: &Window) -> Result<(), String> { Ok(()) }
    fn close_requested(&mut self, _window: &Window) -> bool { true }
}

/// Asks the window for attention from another thread.
#[derive(Clone)]
pub struct Waker(EventLoopProxy<Message>);

impl Waker {
    pub fn wake(&self) {
        // The only error is that the window has closed.
        let _ = self.0.send_event(Message::Wake);
    }
}

enum Message { Access(AccessEvent), File(files::Answer), Paste(String), Wake }

impl From<AccessEvent> for Message {
    fn from(e: AccessEvent) -> Self { Self::Access(e) }
}

pub struct Options {
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub min_size: (u32, u32),
    /// Optional finite run for display and packaging checks.
    pub frames: Option<u32>,
}

impl Default for Options {
    fn default() -> Self {
        Self { title: "Viewport".to_string(), width: 1280, height: 800, min_size: (320, 240), frames: None }
    }
}

#[derive(Default, Deserialize, Clone, Copy)]
struct Bounds { x: f32, y: f32, width: f32, height: f32 }
#[derive(Default, Deserialize, Clone, Copy)]
struct Selection { anchor: usize, caret: usize }
#[derive(Default, Deserialize)]
struct Snapshot {
    nodes: Vec<access::Item>,
    focus: Option<u32>,
    scope: Option<u32>,
    selection: Option<Selection>,
    caret: Option<Bounds>,
    #[serde(default)]
    composing: bool,
}

impl Snapshot {
    fn item(&self, id: u32) -> Option<&access::Item> {
        self.nodes.iter().find(|n| n.id == id)
    }

    /// Whether a finger has moved far enough to scroll. Sideways only over a
    /// table, and not when it began on something to drag.
    fn swiped(&self, from: Point, to: Point) -> bool {
        let (dx, dy) = ((to.x - from.x).abs(), (to.y - from.y).abs());
        let under = |roles: &[&str]| self.nodes.iter().any(|n| {
            let b = n.bounds;
            roles.contains(&n.role.as_str()) && from.x >= b.x && from.x < b.x + b.width && from.y >= b.y && from.y < b.y + b.height
        });
        (dy > 8. && dy > dx) || (dx > 8. && under(&["grid"]) && !under(&["slider", "separator", "textbox"]))
    }

    fn selected(&self) -> Option<&str> {
        let s = self.selection?;
        let item = self.item(self.focus?).filter(|n| !n.secret)?;
        let text = item.value.as_deref()?;
        text.get(s.anchor.min(s.caret)..s.anchor.max(s.caret)).filter(|s| !s.is_empty())
    }
}

#[derive(Default, Deserialize)]
struct State {
    ui: Snapshot,
    #[serde(default)]
    cursor: String,
    /// When to send a "frame" event, in milliseconds from now. Zero: once the
    /// frame is on the screen.
    #[serde(default)]
    wake: Option<f64>,
    /// Ask the application before closing the window.
    #[serde(default)]
    unsaved: bool,
    #[serde(default)]
    requests: Vec<files::Request>,
    /// Wants every point of the pointer, not only the last for each frame.
    #[serde(default)]
    trail: bool,
}

impl State {
    /// Most frames say the same about the elements as the last one. Then these
    /// are not read again. Looking for where they end would take as long as
    /// reading them, so this compares the text up to there.
    fn read(text: &str, last: State, told: &mut Told) -> serde_json::Result<State> {
        let Told { text: old, nodes } = told;
        if nodes.end > 0 && text.as_bytes().get(..nodes.end) == Some(&old.as_bytes()[..nodes.end]) {
            let rest = [&text[..nodes.start], "[]", &text[nodes.end..]].concat();
            let mut state: State = serde_json::from_str(&rest)?;
            state.ui.nodes = last.ui.nodes;
            return Ok(state);
        }
        #[derive(Deserialize)]
        struct Outer<'a> { #[serde(borrow)] ui: Inner<'a> }
        #[derive(Deserialize)]
        struct Inner<'a> { #[serde(borrow)] nodes: &'a RawValue }
        let state = serde_json::from_str(text)?;
        let list = serde_json::from_str::<Outer>(text)?.ui.nodes.get();
        let start = list.as_ptr() as usize - text.as_ptr() as usize;
        *told = Told { text: text.to_owned(), nodes: start..start + list.len() };
        Ok(state)
    }
}

/// The state that the elements were last read from, and where they are in it.
#[derive(Default)]
struct Told { text: String, nodes: std::ops::Range<usize> }

const BLINK: Duration = Duration::from_millis(530);
/// How long a finger rests on something to ask for its menu.
const HOLD: Duration = Duration::from_millis(500);
const SHIFT: u32 = 1;
const CTRL: u32 = 2;
const ALT: u32 = 4;
const META: u32 = 8;
type Point = LogicalPosition<f32>;

/// Mice and touchpads report up to thousands of times a second, and each event
/// builds the page. So these wait for the next frame, or for another event.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Motion {
    Move { at: Point, touch: bool },
    Scroll { x: f32, y: f32, modifiers: u32 },
}

impl Motion {
    /// Both in one, or None if the first has to be sent before the second.
    fn with(self, next: Motion) -> Option<Motion> {
        match (self, next) {
            (Motion::Move { touch: a, .. }, Motion::Move { touch: b, .. }) if a == b => Some(next),
            (Motion::Scroll { x, y, modifiers }, Motion::Scroll { x: dx, y: dy, modifiers: m }) if m == modifiers =>
                Some(Motion::Scroll { x: x + dx, y: y + dy, modifiers }),
            _ => None,
        }
    }
}

struct Surface<A> {
    app: A,
    adapter: Adapter,
    window: Arc<Window>,
    state: State,
    told: Told,
    clipboard: Option<Clipboard>,
    mouse: Point,
    touch: contacts::Contacts,
    clicks: Option<(Instant, Point, u32)>,
    modifiers: u32,
    focused: bool,
    caret_on: bool,
    blink: Option<Instant>,
    wake: Option<Instant>,
    hold: Option<Instant>,
    ime: bool,
    /// Where the input method was told that the caret is.
    ime_at: Option<[f32; 4]>,
    scale: f64,
    proxy: EventLoopProxy<Message>,
    /// The last request that was done.
    asked: u32,
    closing: bool,
    motion: Option<Motion>,
    /// The points of that motion, if the page wants them.
    trail: Vec<(Point, Instant)>,
    /// The last motion changed nothing, so the next one likely does not either.
    idle: bool,
    /// The frame being built is drawn right after.
    drawing: bool,
    /// The last frame is on the screen, and asked for another one.
    lively: bool,
}

impl<A: Application> Surface<A> {
    fn publish(&mut self) -> Result<(), String> {
        let last = std::mem::take(&mut self.state);
        self.state = State::read(self.app.state(), last, &mut self.told).map_err(|e| format!("invalid semantic snapshot: {e}"))?;
        self.wake = self.state.wake.filter(|ms| *ms > 0.).map(|ms| Instant::now() + Duration::from_secs_f64((ms / 1000.).min(1e6)));
        let ui = &self.state.ui;
        let window = &self.window;
        window.set_cursor_visible(self.state.cursor != "none");
        window.set_cursor(match self.state.cursor.as_str() {
            "text" => CursorIcon::Text,
            "pointer" => CursorIcon::Pointer,
            "ew-resize" => CursorIcon::EwResize,
            "ns-resize" => CursorIcon::NsResize,
            "grab" => CursorIcon::Grab,
            "grabbing" => CursorIcon::Grabbing,
            "crosshair" => CursorIcon::Crosshair,
            "move" => CursorIcon::Move,
            "nwse-resize" => CursorIcon::NwseResize,
            "nesw-resize" => CursorIcon::NeswResize,
            "not-allowed" => CursorIcon::NotAllowed,
            "wait" => CursorIcon::Wait,
            _ => CursorIcon::Default,
        });
        if ui.caret.is_some() != self.ime {
            self.ime = ui.caret.is_some();
            self.ime_at = None;
            window.set_ime_allowed(self.ime);
        }
        if let Some(c) = ui.caret && self.ime_at != Some([c.x, c.y, c.width, c.height]) {
            self.ime_at = Some([c.x, c.y, c.width, c.height]);
            window.set_ime_cursor_area(Point::new(c.x, c.y), LogicalSize::new(c.width.max(1.), c.height));
        }
        if !self.ime || ui.composing || !self.focused {
            self.blink = None;
        } else if self.blink.is_none() {
            self.blink = Some(Instant::now() + BLINK);
        }
        self.adapter.update_if_active(|| ui.tree(&window.title(), self.scale, window.inner_size().into()));
        if !self.drawing { window.request_redraw(); }
        let mut from = 0;
        for request in std::mem::take(&mut self.state.requests) {
            let data = self.app.data().get(from..from + request.size).ok_or("missing file contents")?;
            from += request.size;
            if request.id <= self.asked { continue; }
            self.asked = request.id;
            match request.what {
                files::What::Close => { self.closing = true; continue; }
                files::What::Copy => {
                    if let (Some(to), Ok(text)) = (self.clipboard.as_mut(), std::str::from_utf8(data)) { let _ = to.set_text(text.to_owned()); }
                    continue;
                }
                files::What::Paste => {
                    if let Some(Ok(text)) = self.clipboard.as_mut().map(|c| c.get_text()) { let _ = self.proxy.send_event(Message::Paste(text)); }
                    continue;
                }
                files::What::Select => {
                    if let (Some(to), Ok(text)) = (self.clipboard.as_mut(), std::str::from_utf8(data)) { system::select(to, text); }
                    continue;
                }
                files::What::Selected => {
                    if let Some(text) = self.clipboard.as_mut().and_then(system::selected) { let _ = self.proxy.send_event(Message::Paste(text)); }
                    continue;
                }
                files::What::Link => { if let Ok(to) = std::str::from_utf8(data) { system::open(to); } continue; }
                files::What::Notify => { if let Ok(text) = std::str::from_utf8(data) { system::notify(&request.title, text); } continue; }
                files::What::Title => { if let Ok(text) = std::str::from_utf8(data) { self.window.set_title(text); } continue; }
                files::What::Attention => {
                    if !self.focused { self.window.request_user_attention(Some(winit::window::UserAttentionType::Informational)); }
                    continue;
                }
                files::What::Fullscreen => {
                    let to = self.window.fullscreen().is_none().then_some(winit::window::Fullscreen::Borderless(None));
                    self.window.set_fullscreen(to);
                    continue;
                }
                files::What::Open | files::What::Save => {}
            }
            let proxy = self.proxy.clone();
            // The only error is that the window has closed.
            request.run(&self.window, data.to_vec(), move |answer| { let _ = proxy.send_event(Message::File(answer)); });
        }
        Ok(())
    }

    /// Send it with the next frame, or at once if it is likely to need none.
    fn later(&mut self, next: Motion) -> Result<(), String> {
        if let Motion::Move { at, .. } = next && self.state.trail { self.trail.push((at, Instant::now())); }
        if self.idle && self.motion.is_none() && matches!(next, Motion::Move { .. }) {
            self.motion = Some(next);
            return self.catch_up().map(|_| ());
        }
        let both = match self.motion {
            None => Some(next),
            Some(first) => first.with(next),
        };
        if both.is_none() { self.catch_up()?; }
        self.motion = Some(both.unwrap_or(next));
        self.window.request_redraw();
        Ok(())
    }

    /// Send the motion that waits. Returns whether there was one.
    fn catch_up(&mut self) -> Result<bool, String> {
        match self.motion.take() {
            None => return Ok(false),
            Some(Motion::Move { at, touch }) => self.pointer("move", at, touch)?,
            Some(Motion::Scroll { x, y, modifiers }) => { self.send(Event { x, y, modifiers, ..Event::new("scroll") })?; }
        }
        Ok(true)
    }

    /// Build the page at most once, and draw it. Returns whether it is on the
    /// screen.
    fn redraw(&mut self) -> Result<bool, String> {
        let lively = std::mem::take(&mut self.lively);
        self.drawing = true;
        let built = self.catch_up().and_then(|moved| if lively && !moved { self.send(Event::new("frame")).map(|_| ()) } else { Ok(()) });
        self.drawing = false;
        built?;
        self.window.pre_present_notify();
        let drawn = self.app.draw()?;
        if self.state.wake == Some(0.) {
            self.lively = drawn;
            if drawn { self.window.request_redraw(); }
        }
        Ok(drawn)
    }

    fn answer(&mut self, a: files::Answer) -> Result<(), String> {
        let event = Event { target: a.id, ..Event::new("file") };
        match &a.outcome {
            files::Outcome::File { place, data, last } => self.send(Event { text: place, data, b: u32::from(!last), ..event }),
            files::Outcome::Canceled => self.send(Event { a: 1, ..event }),
            files::Outcome::Failed(why) => self.send(Event { a: 2, text: why, ..event }),
        }.map(|_| ())
    }

    /// After the motion that waits, so that events keep their order.
    fn send(&mut self, event: Event) -> Result<bool, String> {
        self.catch_up()?;
        if !matches!(event.kind, "move" | "blink" | "release" | "frame") {
            self.caret_on = true;
            self.blink = None;
        }
        let moved = event.kind == "move";
        let handled = self.app.dispatch(&self.window, event)?;
        self.idle = moved && self.app.same();
        if !self.app.same() { self.publish()?; }
        Ok(handled)
    }

    fn pointer(&mut self, kind: &str, p: Point, touch: bool) -> Result<(), String> {
        let mut count = 1;
        if kind == "down" {
            if let Some((t, q, n)) = self.clicks
                && t.elapsed().as_millis() < 400 && (p.x - q.x).hypot(p.y - q.y) < 6.
            { count = n % 3 + 1; }
            self.clicks = Some((Instant::now(), p, count));
        }
        let data: Vec<u8> = std::mem::take(&mut self.trail).into_iter().filter(|_| kind == "move")
            .flat_map(|(p, at)| [p.x, p.y, at.elapsed().as_secs_f32() * 1000.]).flat_map(f32::to_le_bytes).collect();
        self.send(Event { data: &data, kind, x: p.x, y: p.y, a: count, b: u32::from(touch), modifiers: self.modifiers, ..Event::default() })?;
        Ok(())
    }

    fn edit_clipboard(&mut self, key: &str) -> Result<(), String> {
        let Some(clipboard) = self.clipboard.as_mut() else { return Ok(()); };
        match key {
            "v" => if let Ok(text) = clipboard.get_text() {
                self.send(Event { text: &text, ..Event::new("paste") })?;
            },
            "c" | "x" => if let Some(text) = self.state.ui.selected()
                && clipboard.set_text(text.to_owned()).is_ok() && key == "x" {
                self.send(Event::new("cut"))?;
            },
            _ => {}
        }
        Ok(())
    }

    fn key(&mut self, e: KeyEvent) -> Result<(), String> {
        let down = e.state == ElementState::Pressed;
        let name = match &e.logical_key {
            Key::Character(s) => s.as_str(),
            Key::Named(NamedKey::Space) => " ",
            Key::Named(k) => &format!("{k:?}"),
            _ => "",
        };
        let primary = self.modifiers & (CTRL | META) != 0 && self.modifiers & ALT == 0;
        let key = name.to_ascii_lowercase();
        if down && primary && self.state.ui.selection.is_some() && matches!(key.as_str(), "c" | "x" | "v") {
            return self.edit_clipboard(&key);
        }
        let kind = if !down { "release" } else if e.repeat { "repeat" } else { "key" };
        let plain = match plain(&e) {
            Key::Character(s) => s.chars().next().map_or(0, u32::from),
            Key::Named(NamedKey::Space) => 32,
            _ => 0,
        };
        let typed = e.text.as_deref().filter(|t| !t.chars().any(char::is_control)).unwrap_or_default();
        let handled = self.send(Event { text: name, modifiers: self.modifiers, a: plain, data: typed.as_bytes(), ..Event::new(kind) })?;
        if !handled && down && !primary && self.state.ui.selection.is_some() && !self.state.ui.composing
            && let Some(text) = e.text.as_deref()
            && !text.is_empty() && !text.chars().any(char::is_control) {
            self.send(Event { text, ..Event::new("text") })?;
        }
        Ok(())
    }

    fn resized(&mut self) -> Result<(), String> {
        let size = self.window.inner_size();
        self.scale = self.window.scale_factor();
        if size.width != 0 && size.height != 0 {
            self.app.resize(size.width, size.height, self.scale as f32)?;
            self.publish()?;
        }
        Ok(())
    }

    fn handle(&mut self, event: WindowEvent) -> Result<(), String> {
        use WindowEvent::*;
        match event {
            Resized(_) | ScaleFactorChanged { .. } => self.resized()?,
            Focused(focused) => {
                self.focused = focused;
                if focused { self.send(Event::new("active"))?; }
                if !focused {
                    self.modifiers = 0;
                    self.touch = contacts::Contacts::default();
                    self.send(Event::new("inactive"))?;
                } else if self.state.ui.caret.is_some() {
                    self.send(Event { a: 1, ..Event::new("blink") })?;
                    self.caret_on = true;
                } else {
                    self.publish()?;
                }
            }
            CursorMoved { position, .. } if self.touch.empty() => {
                self.mouse = position.to_logical(self.scale);
                self.later(Motion::Move { at: self.mouse, touch: false })?;
            }
            CursorLeft { .. } if self.touch.empty() => {
                self.later(Motion::Move { at: Point::new(-1., -1.), touch: false })?;
            }
            MouseInput { button: MouseButton::Left, state, .. } if self.touch.empty() => {
                self.pointer(if state.is_pressed() { "down" } else { "up" }, self.mouse, false)?;
            }
            MouseInput { button: b @ (MouseButton::Middle | MouseButton::Right), state, .. } if self.touch.empty() => {
                let a = if b == MouseButton::Middle { 2 } else { 3 };
                let event = Event { x: self.mouse.x, y: self.mouse.y, modifiers: self.modifiers, a, b: u32::from(state.is_pressed()), ..Event::new("button") };
                if !self.send(event)? && b == MouseButton::Right && state.is_pressed() { self.send(Event { x: self.mouse.x, y: self.mouse.y, modifiers: self.modifiers, ..Event::new("menu") })?; }
            }
            MouseWheel { delta, .. } => {
                let (x, y) = match delta {
                    MouseScrollDelta::LineDelta(x, y) => (-x * 30., -y * 30.),
                    MouseScrollDelta::PixelDelta(delta) => {
                        let delta: Point = delta.to_logical(self.scale);
                        (-delta.x, -delta.y)
                    }
                };
                // Shift turns a plain wheel sideways.
                let (x, y) = if x == 0. && self.modifiers & SHIFT != 0 { (y, 0.) } else { (x, y) };
                self.later(Motion::Scroll { x, y, modifiers: self.modifiers })?;
            }
            Touch(t) => {
                let p: Point = t.location.to_logical(self.scale);
                let surface = t.phase == TouchPhase::Started && self.state.ui.scope.is_none() &&
                    self.state.ui.nodes.iter().rfind(|n| {
                        let b = n.bounds;
                        (n.surface || n.raised) && p.x >= b.x && p.x < b.x + b.width && p.y >= b.y && p.y < b.y + b.height
                    }).is_some_and(|n| n.surface);
                let swiped = self.touch.start().is_some_and(|from| self.state.ui.swiped(from, p));
                let step = self.touch.update(t.id, t.phase, p, surface, swiped);
                let resting = self.touch.start().is_some_and(|from| (p.x - from.x).hypot(p.y - from.y) < 8.);
                self.hold = if t.phase == TouchPhase::Started { Some(Instant::now() + HOLD) } else { self.hold }.filter(|_| resting);
                match step {
                    contacts::Step::Pointer("move") => self.later(Motion::Move { at: p, touch: true })?,
                    contacts::Step::Pointer(kind) => self.pointer(kind, p, true)?,
                    contacts::Step::Scroll { x, y, first } => {
                        if first { self.send(Event::new("cancel"))?; }
                        self.later(Motion::Scroll { x, y, modifiers: 0 })?;
                    }
                    contacts::Step::Transform(event) => { self.send(event)?; }
                    contacts::Step::Ignore => {}
                }
            }
            PinchGesture { delta, .. } => {
                self.send(Event { x: self.mouse.x, y: self.mouse.y, zoom: (delta as f32).clamp(-3., 3.).exp(),
                    modifiers: self.modifiers, ..Event::new("gesture") })?;
            }
            ModifiersChanged(m) => {
                let m: ModifiersState = m.state();
                self.modifiers = u32::from(m.shift_key()) * SHIFT | u32::from(m.control_key()) * CTRL
                    | u32::from(m.alt_key()) * ALT | u32::from(m.super_key()) * META;
            }
            KeyboardInput { event, is_synthetic: false, .. } => self.key(event)?,
            // Said each time the caret moves. An answer to that would go in circles.
            Ime(winit::event::Ime::Preedit(text, _)) if text.is_empty() && !self.state.ui.composing => {}
            Ime(winit::event::Ime::Preedit(text, cursor)) => {
                let a = cursor.map(|c| c.0 as u32).unwrap_or(u32::MAX);
                self.send(Event { text: &text, a, ..Event::new("preedit") })?;
            }
            Ime(winit::event::Ime::Commit(text)) => {
                self.send(Event { text: &text, ..Event::new("ime") })?;
            }
            Ime(winit::event::Ime::Disabled) if self.state.ui.composing => {
                self.send(Event::new("preedit"))?;
            }
            _ => {}
        }
        Ok(())
    }
}

/// The key as if no modifier was held.
#[cfg(not(target_os = "android"))]
fn plain(e: &KeyEvent) -> Key { winit::platform::modifier_supplement::KeyEventExtModifierSupplement::key_without_modifiers(e) }
#[cfg(target_os = "android")]
fn plain(e: &KeyEvent) -> Key { e.logical_key.clone() }

struct Runner<A, F> {
    options: Options,
    open: Option<F>,
    surface: Option<Surface<A>>,
    proxy: EventLoopProxy<Message>,
    error: Option<String>,
}

impl<A, F> Runner<A, F> {
    fn check(&mut self, event_loop: &ActiveEventLoop, result: Result<(), String>) {
        if let Err(e) = result {
            self.error = Some(e);
            event_loop.exit();
        }
    }
}

impl<A, F> ApplicationHandler<Message> for Runner<A, F>
where
    A: Application,
    F: FnOnce(Arc<Window>, Waker) -> Result<A, String>,
{
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        let Some(open) = self.open.take() else { return; };
        let options = &self.options;
        let result = (|| {
            let attrs = Window::default_attributes()
                .with_title(&options.title)
                .with_inner_size(LogicalSize::new(options.width, options.height))
                .with_min_inner_size(LogicalSize::new(options.min_size.0, options.min_size.1))
                .with_visible(false);
            let window = Arc::new(event_loop.create_window(attrs).map_err(|e| e.to_string())?);
            let adapter = Adapter::with_event_loop_proxy(event_loop, &window, self.proxy.clone());
            let app = open(window.clone(), Waker(self.proxy.clone()))?;
            let scale = window.scale_factor();
            let mut s = Surface {
                app, adapter, window, scale, state: State::default(), told: Told::default(), clipboard: Clipboard::new().ok(),
                mouse: Point::new(-1., -1.), touch: contacts::Contacts::default(), clicks: None, modifiers: 0,
                focused: false, caret_on: true, blink: None, wake: None, hold: None, ime: false, ime_at: None,
                proxy: self.proxy.clone(), asked: 0, closing: false, motion: None, trail: Vec::new(), idle: false, drawing: false, lively: false,
            };
            s.publish()?;
            s.window.set_visible(true);
            s.window.request_redraw();
            self.surface = Some(s);
            Ok(())
        })();
        self.check(event_loop, result);
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, id: WindowId, event: WindowEvent) {
        let Some(s) = &mut self.surface else { return; };
        if s.window.id() != id { return; }
        s.adapter.process_event(&s.window, &event);
        // Other events look at the page as it is after the motion.
        let motion = matches!(event, WindowEvent::RedrawRequested | WindowEvent::CursorMoved { .. } | WindowEvent::CursorLeft { .. }
            | WindowEvent::MouseWheel { .. }) || matches!(&event, WindowEvent::Touch(t) if t.phase == TouchPhase::Moved);
        if !motion && let Err(e) = s.catch_up() {
            return self.check(event_loop, Err(e));
        }
        let result = match event {
            WindowEvent::CloseRequested => {
                if s.state.unsaved { s.send(Event::new("close")).map(|_| ()) }
                else {
                    if s.app.close_requested(&s.window) { event_loop.exit(); }
                    Ok(())
                }
            }
            WindowEvent::RedrawRequested => {
                match s.redraw() {
                    Err(e) => Err(e),
                    Ok(drawn) => {
                        if let Some(left) = &mut self.options.frames {
                            if drawn { *left = left.saturating_sub(1); }
                            if *left == 0 { event_loop.exit(); }
                            else { s.window.request_redraw(); }
                        } else if !drawn && !s.window.is_minimized().unwrap_or(false) {
                            s.window.request_redraw();
                        }
                        Ok(())
                    }
                }
            }
            _ => s.handle(event),
        };
        self.check(event_loop, result);
    }

    fn user_event(&mut self, event_loop: &ActiveEventLoop, e: Message) {
        let Some(s) = &mut self.surface else { return; };
        let e = match e {
            Message::Access(e) => e,
            Message::File(answer) => {
                let result = s.answer(answer);
                return self.check(event_loop, result);
            }
            Message::Paste(text) => {
                let result = s.send(Event { text: &text, ..Event::new("paste") }).map(|_| ());
                return self.check(event_loop, result);
            }
            Message::Wake => {
                let result = s.app.woken(&s.window).and_then(|()| s.publish());
                s.window.request_redraw();
                return self.check(event_loop, result);
            }
        };
        if s.window.id() != e.window_id { return; }
        let result = (|| {
            match e.window_event {
                AccessEventKind::InitialTreeRequested => s.publish()?,
                AccessEventKind::ActionRequested(req) => {
                    if let Some(events) = s.state.ui.action(&req) {
                        for event in events { s.send(event)?; }
                    }
                }
                AccessEventKind::AccessibilityDeactivated => {}
            }
            Ok(())
        })();
        self.check(event_loop, result);
    }

    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        let Some(s) = &mut self.surface else { return; };
        if s.closing { return event_loop.exit(); }
        if let Some(t) = s.blink && t <= Instant::now() {
            s.caret_on = !s.caret_on;
            s.blink = Some(Instant::now() + BLINK);
            if let Err(e) = s.send(Event { a: s.caret_on as u32, ..Event::new("blink") }) {
                self.error = Some(e);
                event_loop.exit();
                return;
            }
        }
        if s.wake.is_some_and(|t| t <= Instant::now()) {
            s.wake = None;
            if let Err(e) = s.send(Event::new("frame")) {
                self.error = Some(e);
                event_loop.exit();
                return;
            }
        }
        if s.hold.is_some_and(|t| t <= Instant::now()) {
            s.hold = None;
            if let Some(at) = s.touch.start() {
                let result = s.send(Event { x: at.x, y: at.y, ..Event::new("menu") });
                if let Ok(true) = result { s.touch.take(); }
                if let Err(e) = result {
                    self.error = Some(e);
                    event_loop.exit();
                    return;
                }
            }
        }
        let next = [s.blink, s.wake, s.hold].into_iter().flatten().min();
        event_loop.set_control_flow(next.map(ControlFlow::WaitUntil).unwrap_or(ControlFlow::Wait));
    }
}

/// Run the platform loop on the main thread. The factory receives a window
/// suitable for viewport_gfx::Gfx::window.
pub fn run<A, F>(options: Options, open: F) -> Result<(), String>
where
    A: Application,
    F: FnOnce(Arc<Window>, Waker) -> Result<A, String>,
{
    let event_loop = EventLoop::<Message>::with_user_event().build().map_err(|e| e.to_string())?;
    let mut runner = Runner { options, open: Some(open), surface: None, proxy: event_loop.create_proxy(), error: None };
    event_loop.run_app(&mut runner).map_err(|e| e.to_string())?;
    runner.error.map_or(Ok(()), Err)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn elements_are_read_again_only_if_they_changed() {
        let text = |name: &str, cursor: &str| format!(r#"{{"ui":{{"nodes":[{{"id":7,"role":"button","name":"{name}"}}],"focus":7}},"cursor":"{cursor}"}}"#);
        let mut told = Told::default();
        let first = State::read(&text("Add", "default"), State::default(), &mut told).unwrap();
        assert_eq!(first.ui.nodes.len(), 1);
        let place = first.ui.nodes.as_ptr();
        let second = State::read(&text("Add", "pointer"), first, &mut told).unwrap();
        assert_eq!((second.ui.nodes.as_ptr(), second.cursor.as_str(), second.ui.focus), (place, "pointer", Some(7)));
        // One more element begins with the same text, up to the end of the list.
        let more = text("Add", "text").replace("}],", "},{\"id\":9}],");
        let third = State::read(&more, second, &mut told).unwrap();
        assert!(third.ui.nodes.len() == 2 && third.ui.item(9).is_some());
        let fourth = State::read(&text("Remove", "text"), third, &mut told).unwrap();
        assert_eq!(fourth.ui.nodes.len(), 1);
        assert!(State::read("{}", fourth, &mut told).is_err());
    }

    #[test]
    fn motion_is_joined_but_never_out_of_order() {
        let to = |x, touch| Motion::Move { at: Point::new(x, 0.), touch };
        let by = |y, modifiers| Motion::Scroll { x: 0., y, modifiers };
        assert_eq!(to(1., false).with(to(2., false)), Some(to(2., false)));
        assert_eq!(by(3., 0).with(by(4., 0)), Some(by(7., 0)));
        for (a, b) in [(to(1., false), to(1., true)), (to(1., false), by(1., 0)), (by(1., 0), to(1., false)), (by(1., 0), by(1., CTRL))] {
            assert_eq!(a.with(b), None);
        }
    }
}
