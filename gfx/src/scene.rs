//! Upload an embedded Viewport frame and keep drawing it while app content
//! changes independently (e.g. a model orbit or a video).
use crate::{Frame, Gfx, Glyph, Layer, Rect, Ui};

/// Matches DrawList in zig/src/viewer/embedded.zig. Borrows all pointers.
#[repr(C)]
pub struct DrawList {
    pub rects: *const Rect,
    pub rect_count: usize,
    pub glyphs: *const Glyph,
    pub glyph_count: usize,
    pub layers: *const Layer,
    pub layer_count: usize,
    pub atlas: *const u8,
    pub atlas_width: u32,
    pub atlas_height: u32,
    pub atlas_revision: u32,
}

#[derive(Default)]
pub struct Scene {
    rects: Vec<Rect>,
    glyphs: Vec<Glyph>,
    layers: Vec<Layer>,
    revision: Option<u32>,
}

impl Scene {
    /// Call this when switching viewer or device.
    pub fn invalidate_atlas(&mut self) {
        self.revision = None;
    }

    /// Copy the instance streams and upload changed atlas pixels.
    ///
    /// # Safety
    /// Each nonempty pointer in the list must address the indicated number
    /// of initialized elements, readable throughout the call. The atlas is
    /// one byte per pixel, with tightly packed rows.
    pub unsafe fn update(&mut self, gfx: &mut Gfx, list: &DrawList) -> Result<(), String> {
        unsafe fn copy<T: Copy>(vec: &mut Vec<T>, ptr: *const T, len: usize) {
            vec.clear();
            if len != 0 {
                // SAFETY: the caller guarantees a valid nonempty slice.
                vec.extend_from_slice(unsafe { std::slice::from_raw_parts(ptr, len) });
            }
        }
        // SAFETY: all slices are borrowed only during this call.
        unsafe {
            copy(&mut self.rects, list.rects, list.rect_count);
            copy(&mut self.glyphs, list.glyphs, list.glyph_count);
            copy(&mut self.layers, list.layers, list.layer_count);
            if self.revision != Some(list.atlas_revision) {
                let len = (list.atlas_width as usize)
                    .checked_mul(list.atlas_height as usize)
                    .filter(|n| *n > 0 && *n <= isize::MAX as usize)
                    .ok_or("invalid atlas size")?;
                let pixels = std::slice::from_raw_parts(list.atlas, len);
                gfx.set_atlas(list.atlas_width, list.atlas_height, pixels);
                self.revision = Some(list.atlas_revision);
            }
        }
        Ok(())
    }

    pub fn draw(&self, gfx: &mut Gfx, app: impl FnOnce(Frame)) -> Result<bool, String> {
        gfx.draw_layers(Ui { rects: &self.rects, glyphs: &self.glyphs }, &self.layers, app)
    }
}
