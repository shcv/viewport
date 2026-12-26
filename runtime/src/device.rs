use crate::painter::Handle;
use viewport_gfx::{DrawList, Gfx, Scene};
#[cfg(not(target_arch = "wasm32"))]
use viewport_gfx::wgpu::Backends;

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn backends(which: u32) -> Result<Backends, String> {
    match which {
        0 => Ok(Backends::PRIMARY | Backends::GL),
        1 => Ok(Backends::VULKAN),
        2 => Ok(Backends::GL),
        3 => Ok(Backends::METAL),
        4 => Ok(Backends::DX12),
        _ => Err("unknown graphics backend".into()),
    }
}

#[cfg(not(target_arch = "wasm32"))]
fn report(problem: &str) { eprintln!("viewport: {problem}"); }

#[cfg(target_arch = "wasm32")]
#[wasm_bindgen::prelude::wasm_bindgen]
extern "C" {
    #[wasm_bindgen(js_namespace = console, js_name = error)]
    fn report(problem: &str);
}

pub struct Device {
    pub(crate) gfx: Gfx,
    scene: Scene,
    pub(crate) painter: Option<Handle>,
}

impl Device {
    pub fn new(gfx: Gfx) -> Self { Self { gfx, scene: Scene::default(), painter: None } }

    pub fn resize(&mut self, width: u32, height: u32) -> Result<(), String> {
        if width == 0 || height == 0 || width.max(height) > self.gfx.device.limits().max_texture_dimension_2d {
            return Err("invalid device dimensions".into());
        }
        self.gfx.resize(width, height);
        Ok(())
    }

    pub unsafe fn prepare(&mut self, list: &DrawList) -> Result<(), String> {
        let limits = self.gfx.device.limits();
        if list.atlas.is_null() || list.atlas_width.max(list.atlas_height) > limits.max_texture_dimension_2d ||
            (list.rect_count != 0 && list.rects.is_null()) || (list.glyph_count != 0 && list.glyphs.is_null()) ||
            (list.layer_count != 0 && list.layers.is_null()) || (list.effect_count != 0 && list.effects.is_null()) ||
            (list.paint_count != 0 && list.paints.is_null()) {
            return Err("invalid scene buffers".into());
        }
        // SAFETY: called only while the producer lends all buffers.
        unsafe { self.scene.update(&mut self.gfx, list) }
    }

    pub fn draw(&mut self) -> Result<bool, String> {
        let mut painted = Ok(());
        let painter = &mut self.painter;
        let drawn = self.scene.draw(&mut self.gfx, |mut frame| match painter {
            Some(p) => painted = p.0.paint(frame),
            None => frame.clear([1.; 4]),
        })?;
        for problem in self.gfx.problems() { report(&problem); }
        // Draw again until all effects are ready.
        painted.map(|_| drawn && !self.gfx.waiting())
    }
}

#[cfg(not(target_arch = "wasm32"))]
mod native {
use super::{Device, Gfx, DrawList, backends};
use crate::{guard, painter::Handle};
use std::ptr;

#[unsafe(no_mangle)]
pub extern "C" fn vp_device_new(width: u32, height: u32, backend: u32) -> *mut Device {
    guard(ptr::null_mut(), || {
        let gfx = pollster::block_on(Gfx::offscreen(width, height, backends(backend)?))?;
        Ok(Box::into_raw(Box::new(Device::new(gfx))))
    })
}

/// # Safety
/// The caller lends exclusive use of a live device.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_resize(device: *mut Device, width: u32, height: u32) -> i32 {
    guard(-1, || {
        // SAFETY: the caller lends the device exclusively.
        unsafe { device.as_mut() }.ok_or("missing device")?.resize(width, height)?;
        Ok(0)
    })
}

/// # Safety
/// The caller lends exclusive use of a live device.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_reset(device: *mut Device) {
    // SAFETY: the caller lends the device exclusively.
    if let Some(d) = unsafe { device.as_mut() } { d.scene.invalidate_atlas(); }
}

/// # Safety
/// The caller lends a live device and gives up the painter, even on failure.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_set_painter(device: *mut Device, painter: *mut Handle) -> i32 {
    guard(-1, || {
        // SAFETY: see above.
        let painter = unsafe { Handle::take(painter) };
        unsafe { device.as_mut() }.ok_or("missing device")?.painter = painter;
        Ok(0)
    })
}

/// # Safety
/// Pass a live device and a scene from vp_ui_frame. All scene arrays
/// must remain valid until the function returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_render(device: *mut Device, scene: *const DrawList) -> i32 {
    guard(-1, || {
        // SAFETY: a live, exclusive device and borrowed, initialized scene.
        let d = unsafe { device.as_mut() }.ok_or("missing device")?;
        let scene = unsafe { scene.as_ref() }.ok_or("missing scene")?;
        unsafe { d.prepare(scene)?; }
        d.draw()?;
        Ok(0)
    })
}

/// # Safety
/// Borrow a live device and a writable, nonoverlapping buffer of capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_read(device: *const Device, out: *mut u8, capacity: usize) -> i32 {
    guard(-1, || {
        // SAFETY: caller guarantees a live device.
        let d = unsafe { device.as_ref() }.ok_or("missing device")?;
        let (w, h) = d.gfx.size;
        if out.is_null() || capacity as u64 / 4 < u64::from(w) * u64::from(h) {
            return Err("readback buffer too small".into());
        }
        let rgba = d.gfx.read_pixels()?;
        // SAFETY: checked capacity, unique output, separate allocation.
        unsafe { ptr::copy_nonoverlapping(rgba.as_ptr(), out, rgba.len()) };
        Ok(0)
    })
}

/// # Safety
/// A non-null device must be owned by the caller and freed exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_device_free(device: *mut Device) {
    if !device.is_null() {
        // SAFETY: exclusive ownership returned by the caller.
        unsafe { drop(Box::from_raw(device)) };
    }
}

}
