//! App-owned GPU drawing beneath the interface. An app implements Painter in
//! its own Rust crate, which depends on this one and builds a single library
//! with both sets of C symbols. The app controls its painter through its own
//! C functions. Viewport only passes the handle along.
use viewport_gfx::Frame;

pub trait Painter {
    /// Clear the target, then draw. The interface is drawn on top. Create
    /// GPU resources here on first use, and again if the device changes.
    fn paint(&mut self, frame: Frame) -> Result<(), String>;
}

/// `VpPainter` in C.
pub struct Handle(pub(crate) Box<dyn Painter>);

impl Handle {
    /// Ownership goes to the C caller, then to a window, device or client.
    pub fn into_raw(painter: impl Painter + 'static) -> *mut Handle {
        Box::into_raw(Box::new(Handle(Box::new(painter))))
    }

    /// # Safety
    /// Pass null or an unused result of `into_raw`. This takes ownership.
    pub(crate) unsafe fn take(raw: *mut Handle) -> Option<Handle> {
        // SAFETY: see above.
        (!raw.is_null()).then(|| unsafe { *Box::from_raw(raw) })
    }
}

/// # Safety
/// Pass null or a painter that was not given to a window, device or client.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_painter_free(painter: *mut Handle) {
    // SAFETY: the caller returns ownership.
    drop(unsafe { Handle::take(painter) });
}
