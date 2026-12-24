//! A cube, drawn by the app inside an area that Viewport lays out.
//! main.c lays out the interface and calls the cube_* functions.
use std::{cell::Cell, rc::Rc};
use viewport_runtime::{
    gfx::{Frame, wgpu},
    painter::{Handle, Painter},
};

/// What the C side can change between frames.
#[derive(Clone, Copy, Default)]
struct View {
    area: [f32; 4],
    angle: f32,
}

/// `Cube` in C. Shares its state with the painter it made.
pub struct Cube(Rc<Cell<View>>);

struct Gpu {
    device: wgpu::Device,
    pipeline: wgpu::RenderPipeline,
    uniform: wgpu::Buffer,
    group: wgpu::BindGroup,
    depth: Option<((u32, u32), wgpu::TextureView)>,
}

struct CubePainter {
    view: Rc<Cell<View>>,
    gpu: Option<Gpu>,
}

const DEPTH: wgpu::TextureFormat = wgpu::TextureFormat::Depth24Plus;

impl Gpu {
    fn new(device: &wgpu::Device, format: wgpu::TextureFormat) -> Self {
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("cube"),
            source: wgpu::ShaderSource::Wgsl(include_str!("cube.wgsl").into()),
        });
        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("cube"),
            layout: None,
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: Some("vs"),
                compilation_options: Default::default(),
                buffers: &[],
            },
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some("fs"),
                compilation_options: Default::default(),
                targets: &[Some(format.into())],
            }),
            primitive: Default::default(),
            depth_stencil: Some(wgpu::DepthStencilState {
                format: DEPTH,
                depth_write_enabled: Some(true),
                depth_compare: Some(wgpu::CompareFunction::Less),
                stencil: Default::default(),
                bias: Default::default(),
            }),
            multisample: Default::default(),
            multiview_mask: None,
            cache: None,
        });
        let uniform = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("cube"),
            size: 16,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("cube"),
            layout: &pipeline.get_bind_group_layout(0),
            entries: &[wgpu::BindGroupEntry { binding: 0, resource: uniform.as_entire_binding() }],
        });
        Self { device: device.clone(), pipeline, uniform, group, depth: None }
    }
}

impl Painter for CubePainter {
    fn paint(&mut self, frame: Frame) -> Result<(), String> {
        let View { area: [x, y, w, h], angle } = self.view.get();
        if self.gpu.as_ref().is_none_or(|g| g.device != *frame.device) {
            self.gpu = Some(Gpu::new(frame.device, frame.format));
        }
        let gpu = self.gpu.as_mut().ok_or("missing cube resources")?;
        if gpu.depth.as_ref().is_none_or(|d| d.0 != frame.size) {
            let texture = frame.device.create_texture(&wgpu::TextureDescriptor {
                label: Some("cube depth"),
                size: wgpu::Extent3d { width: frame.size.0, height: frame.size.1, depth_or_array_layers: 1 },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: DEPTH,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
                view_formats: &[],
            });
            gpu.depth = Some((frame.size, texture.create_view(&Default::default())));
        }
        let (_, depth) = gpu.depth.as_ref().ok_or("missing depth buffer")?;
        frame.queue.write_buffer(&gpu.uniform, 0, bytemuck::cast_slice(&[angle, w / h.max(1.), 0., 0.]));
        let mut pass = frame.encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("cube"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: frame.view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::WHITE), store: wgpu::StoreOp::Store },
            })],
            depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                view: depth,
                depth_ops: Some(wgpu::Operations { load: wgpu::LoadOp::Clear(1.), store: wgpu::StoreOp::Discard }),
                stencil_ops: None,
            }),
            ..Default::default()
        });
        // The area may reach past the target while a window is resized.
        let (right, bottom) = ((x + w).min(frame.size.0 as f32), (y + h).min(frame.size.1 as f32));
        let (x, y) = (x.max(0.), y.max(0.));
        if right - x >= 1. && bottom - y >= 1. {
            pass.set_viewport(x, y, right - x, bottom - y, 0., 1.);
            pass.set_pipeline(&gpu.pipeline);
            pass.set_bind_group(0, &gpu.group, &[]);
            pass.draw(0..36, 0..1);
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn cube_new() -> *mut Cube {
    Box::into_raw(Box::new(Cube(Rc::default())))
}

/// # Safety
/// Pass a live cube. The painter may outlive it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cube_painter(cube: *const Cube) -> *mut Handle {
    // SAFETY: borrowed for this call.
    let view = unsafe { &*cube }.0.clone();
    Handle::into_raw(CubePainter { view, gpu: None })
}

/// The area is in target pixels, the angle in radians.
///
/// # Safety
/// Pass a live cube.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cube_set(cube: *const Cube, x: f32, y: f32, width: f32, height: f32, angle: f32) {
    // SAFETY: borrowed for this call.
    unsafe { &*cube }.0.set(View { area: [x, y, width, height], angle });
}

/// # Safety
/// Pass null or a live cube, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cube_free(cube: *mut Cube) {
    if !cube.is_null() {
        // SAFETY: the caller returns ownership.
        drop(unsafe { Box::from_raw(cube) });
    }
}
