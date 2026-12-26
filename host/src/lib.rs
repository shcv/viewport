//! Platform adapters for Viewport applications. All input coordinates
//! are logical and all text offsets are bytes in UTF-8.
#[derive(Default)]
pub struct Event<'a> {
    pub kind: &'a str,
    pub text: &'a str,
    pub x: f32,
    pub y: f32,
    pub target: u32,
    pub modifiers: u32,
    pub a: u32,
    pub b: u32,
    /// For gesture events x/y is the current center of the contacts.
    pub dx: f32,
    pub dy: f32,
    pub zoom: f32,
    /// The contents of a file.
    pub data: &'a [u8],
}

impl<'a> Event<'a> {
    pub fn new(kind: &'a str) -> Self {
        Self { kind, ..Self::default() }
    }
}

#[cfg(all(feature = "desktop", not(target_arch = "wasm32")))]
pub mod desktop;
