//! Viewport's graphics layer: one wgpu device, one target, and the two
//! interface primitives (rectangles and glyphs).
//!
//! Everything stays within WebGL2 limits. The app draws its own content into
//! the target first; the interface goes on top.

use bytemuck::{Pod, Zeroable};
pub use wgpu;
mod picture;
mod scene;
pub use scene::{DrawList, Picture, Scene};

/// Matches `RectInstance` in `zig/src/viewer/gpu/instances.zig`.
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct Rect {
    pub rect: [f32; 4],
    pub color: [f32; 4],
    pub clip: [f32; 4],
    /// Corner radius, border width, and the direction of a line. With a
    /// negative alpha, the place of a shape's coverage in the atlas. With one
    /// of -2 or less it is a picture: see instances.zig.
    pub style: [f32; 4],
}

impl Rect {
    fn picture(&self) -> Option<u32> { (self.color[3] <= -2.).then_some(self.color[0] as u32) }
}

/// Matches `GlyphInstance` in `zig/src/viewer/gpu/instances.zig`.
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct Glyph {
    pub rect: [f32; 4],
    pub uv: [f32; 4],
    pub color: [f32; 4],
    pub clip: [f32; 4],
}

/// Counts in a pair of consecutive instance streams. Rectangles in
/// each new layer cover the preceding layer's glyphs.
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct Layer {
    pub rects: u32,
    pub glyphs: u32,
}

/// One frame of interface, in target pixels.
pub struct Ui<'a> {
    pub rects: &'a [Rect],
    pub glyphs: &'a [Glyph],
}

#[cfg_attr(target_arch = "wasm32", allow(dead_code))]
enum Target {
    Surface(wgpu::Surface<'static>, wgpu::SurfaceConfiguration),
    Offscreen(wgpu::Texture),
}

pub struct Gfx {
    pub device: wgpu::Device,
    pub queue: wgpu::Queue,
    pub info: wgpu::AdapterInfo,
    pub format: wgpu::TextureFormat,
    pub size: (u32, u32),
    target: Target,
    ui: UiRenderer,
}

/// The texture of the current frame, for the app to draw into.
pub struct Frame<'a> {
    pub device: &'a wgpu::Device,
    pub queue: &'a wgpu::Queue,
    pub encoder: &'a mut wgpu::CommandEncoder,
    pub view: &'a wgpu::TextureView,
    pub format: wgpu::TextureFormat,
    /// Target pixels.
    pub size: (u32, u32),
}

impl Frame<'_> {
    pub fn clear(&mut self, color: [f32; 4]) {
        let [r, g, b, a] = color.map(f64::from);
        self.encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("clear"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: self.view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color { r, g, b, a }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        });
    }
}

fn text<E: std::fmt::Display>(e: E) -> String {
    e.to_string()
}

async fn open(
    instance: &wgpu::Instance,
    surface: Option<&wgpu::Surface<'static>>,
) -> Result<(wgpu::Adapter, wgpu::Device, wgpu::Queue), String> {
    let adapter = instance
        .request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: surface,
            ..Default::default()
        })
        .await
        .map_err(text)?;
    // Ask for WebGL2 limits everywhere, so desktop builds catch what a browser would reject.
    let (device, queue) = adapter
        .request_device(&wgpu::DeviceDescriptor {
            label: Some("viewport"),
            required_limits: wgpu::Limits::downlevel_webgl2_defaults().using_resolution(adapter.limits()),
            ..Default::default()
        })
        .await
        .map_err(text)?;
    Ok((adapter, device, queue))
}

impl Gfx {
    /// Draws into a texture that `read_pixels` can copy back.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn offscreen(width: u32, height: u32, backends: wgpu::Backends) -> Result<Self, String> {
        let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
        desc.backends = backends;
        let instance = wgpu::Instance::new(desc);
        let (adapter, device, queue) = open(&instance, None).await?;
        let format = wgpu::TextureFormat::Rgba8Unorm;
        if width == 0 || height == 0 || width.max(height) > device.limits().max_texture_dimension_2d {
            return Err("offscreen dimensions are out of range".into());
        }
        let texture = Self::texture(&device, format, width, height);
        let ui = UiRenderer::new(&device, &queue, format);
        let info = adapter.get_info();
        Ok(Self { device, queue, info, format, size: (width, height), target: Target::Offscreen(texture), ui })
    }

    fn texture(device: &wgpu::Device, format: wgpu::TextureFormat, width: u32, height: u32) -> wgpu::Texture {
        device.create_texture(&wgpu::TextureDescriptor {
            label: Some("offscreen"),
            size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        })
    }

    /// Attach to a native window owned by the caller. For example, pass
    /// an Arc<Window> so that the surface keeps the window alive.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn window(
        window: impl Into<wgpu::SurfaceTarget<'static>>,
        width: u32, height: u32, backends: wgpu::Backends,
    ) -> Result<Self, String> {
        let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
        desc.backends = backends;
        let instance = wgpu::Instance::new(desc);
        let surface = instance.create_surface(window).map_err(text)?;
        Self::for_surface(instance, surface, width.max(1), height.max(1)).await
    }

    /// Draws into a page's canvas, with WebGPU when the browser has it.
    #[cfg(target_arch = "wasm32")]
    pub async fn canvas(canvas: web_sys::HtmlCanvasElement, backends: wgpu::Backends) -> Result<Self, String> {
        let (width, height) = (canvas.width().max(1), canvas.height().max(1));
        let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
        desc.backends = backends;
        let instance = wgpu::util::new_instance_with_webgpu_detection(desc).await;
        let surface = instance.create_surface(wgpu::SurfaceTarget::Canvas(canvas)).map_err(text)?;
        Self::for_surface(instance, surface, width, height).await
    }

    async fn for_surface(
        instance: wgpu::Instance, surface: wgpu::Surface<'static>, width: u32, height: u32,
    ) -> Result<Self, String> {
        let (adapter, device, queue) = open(&instance, Some(&surface)).await?;
        if width.max(height) > device.limits().max_texture_dimension_2d {
            return Err("surface exceeds the maximum texture size".into());
        }
        let mut config = surface.get_default_config(&adapter, width, height).ok_or("surface not supported")?;
        // Colors are already in display space, as in the CPU painter.
        let format = config.format.remove_srgb_suffix();
        if !surface.get_capabilities(&adapter).formats.contains(&format) {
            return Err(format!("surface has no display-space {format:?} format"));
        }
        config.format = format;
        surface.configure(&device, &config);
        let (format, info) = (config.format, adapter.get_info());
        let ui = UiRenderer::new(&device, &queue, format);
        Ok(Self { device, queue, info, format, size: (width, height), target: Target::Surface(surface, config), ui })
    }

    pub fn resize(&mut self, width: u32, height: u32) {
        let size = (width.max(1), height.max(1));
        if size == self.size { return; }
        match &mut self.target {
            Target::Surface(surface, config) => {
                (config.width, config.height) = size;
                surface.configure(&self.device, config);
            }
            Target::Offscreen(texture) => {
                *texture = Self::texture(&self.device, self.format, size.0, size.1);
            }
        }
        self.size = size;
    }

    pub fn set_atlas(&mut self, width: u32, height: u32, pixels: &[u8]) {
        self.ui.set_atlas(&self.device, &self.queue, width, height, pixels);
    }

    /// Straight RGBA. Larger ones than the device can hold are halved until they fit.
    pub fn set_picture(&mut self, id: u32, revision: u32, width: u32, height: u32, pixels: &[u8]) {
        self.ui.pictures.set(&self.device, &self.queue, id, revision, width, height, pixels);
    }

    pub fn picture_revision(&self, id: u32) -> Option<u32> { self.ui.pictures.revision(id) }

    /// Free the others.
    pub fn keep_pictures(&mut self, keep: impl Fn(u32) -> bool) { self.ui.pictures.keep(keep); }

    /// `app` must clear the target. Returns false when the frame was skipped.
    pub fn draw(&mut self, ui: Ui, app: impl FnOnce(Frame)) -> Result<bool, String> {
        let layer = Layer {
            rects: ui.rects.len().try_into().map_err(text)?,
            glyphs: ui.glyphs.len().try_into().map_err(text)?,
        };
        self.draw_layers(ui, &[layer], app)
    }

    /// All layers use the same glyph atlas. Upload each instance stream
    /// once, even if a menu, a tooltip and a modal are all present.
    pub fn draw_layers(&mut self, ui: Ui, layers: &[Layer], app: impl FnOnce(Frame)) -> Result<bool, String> {
        if layers.iter().map(|l| u64::from(l.rects)).sum::<u64>() != ui.rects.len() as u64
            || layers.iter().map(|l| u64::from(l.glyphs)).sum::<u64>() != ui.glyphs.len() as u64
        {
            return Err("layer counts do not cover UI instances".into());
        }
        let (view, surface_texture) = match &self.target {
            Target::Offscreen(texture) => (texture.create_view(&Default::default()), None),
            Target::Surface(surface, config) => match surface.get_current_texture() {
                wgpu::CurrentSurfaceTexture::Success(t) | wgpu::CurrentSurfaceTexture::Suboptimal(t) => {
                    (t.texture.create_view(&Default::default()), Some(t))
                }
                wgpu::CurrentSurfaceTexture::Outdated => {
                    surface.configure(&self.device, config);
                    return Ok(false);
                }
                wgpu::CurrentSurfaceTexture::Timeout | wgpu::CurrentSurfaceTexture::Occluded => return Ok(false),
                _ => return Err("the drawing surface was lost".into()),
            },
        };
        let mut encoder = self.device.create_command_encoder(&Default::default());
        let (device, queue, format, size) = (&self.device, &self.queue, self.format, self.size);
        app(Frame { device, queue, encoder: &mut encoder, view: &view, format, size });
        self.ui.draw(Frame { device, queue, encoder: &mut encoder, view: &view, format, size }, size, ui, layers);
        self.queue.submit([encoder.finish()]);
        if let Some(t) = surface_texture {
            self.queue.present(t);
        }
        Ok(true)
    }

    /// Tightly packed RGBA rows of the offscreen target.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn read_pixels(&self) -> Result<Vec<u8>, String> {
        let Target::Offscreen(texture) = &self.target else {
            return Err("only an offscreen target can be read".into());
        };
        let row = self.size.0 * 4;
        let stride = row.next_multiple_of(wgpu::COPY_BYTES_PER_ROW_ALIGNMENT);
        let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("readback"),
            size: u64::from(stride) * u64::from(self.size.1),
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(stride), rows_per_image: None },
            },
            texture.size(),
        );
        self.queue.submit([encoder.finish()]);
        buffer.slice(..).map_async(wgpu::MapMode::Read, |_| {});
        self.device.poll(wgpu::PollType::wait_indefinitely()).map_err(text)?;
        let mapped = buffer.slice(..).get_mapped_range().map_err(text)?;
        Ok(mapped.chunks(stride as usize).flat_map(|r| r[..row as usize].to_vec()).collect())
    }
}

/// A vertex or uniform buffer that grows when needed.
struct Stream {
    buffer: Option<wgpu::Buffer>,
    label: &'static str,
}

impl Stream {
    fn write(&mut self, device: &wgpu::Device, queue: &wgpu::Queue, bytes: &[u8]) -> Option<&wgpu::Buffer> {
        if bytes.is_empty() {
            return None;
        }
        let len = bytes.len() as u64;
        if self.buffer.as_ref().is_none_or(|b| b.size() < len) {
            self.buffer = Some(device.create_buffer(&wgpu::BufferDescriptor {
                label: Some(self.label),
                size: len.next_power_of_two(),
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            }));
        }
        let buffer = self.buffer.as_ref()?;
        queue.write_buffer(buffer, 0, bytes);
        Some(buffer)
    }
}

struct UiRenderer {
    uniform: wgpu::Buffer,
    uniform_group: wgpu::BindGroup,
    atlas_layout: wgpu::BindGroupLayout,
    atlas_texture: Option<wgpu::Texture>,
    atlas_group: Option<wgpu::BindGroup>,
    rect_pipeline: wgpu::RenderPipeline,
    glyph_pipeline: wgpu::RenderPipeline,
    rects: Stream,
    glyphs: Stream,
    pictures: picture::Pictures,
}

impl UiRenderer {
    fn new(device: &wgpu::Device, queue: &wgpu::Queue, format: wgpu::TextureFormat) -> Self {
        let uniform = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("ui size"),
            size: 16,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let uniform_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("ui size"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            }],
        });
        let uniform_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("ui size"),
            layout: &uniform_layout,
            entries: &[wgpu::BindGroupEntry { binding: 0, resource: uniform.as_entire_binding() }],
        });
        let atlas_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("glyph atlas"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });
        let pipeline = |label, source: &'static str, layouts: &[Option<&wgpu::BindGroupLayout>]| {
            let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some(label),
                source: wgpu::ShaderSource::Wgsl(source.into()),
            });
            let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(label),
                bind_group_layouts: layouts,
                ..Default::default()
            });
            let attributes = wgpu::vertex_attr_array![0 => Float32x4, 1 => Float32x4, 2 => Float32x4, 3 => Float32x4];
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(label),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: Some("vs_main"),
                    compilation_options: Default::default(),
                    buffers: &[Some(wgpu::VertexBufferLayout {
                        array_stride: 64,
                        step_mode: wgpu::VertexStepMode::Instance,
                        attributes: &attributes,
                    })],
                },
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: Some("fs_main"),
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::ColorTargetState {
                        format,
                        blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                }),
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                multiview_mask: None,
                cache: None,
            })
        };
        let pictures = picture::Pictures::new(device, queue, &atlas_layout);
        let rect_pipeline = pipeline(
            "ui rects",
            include_str!("../../zig/src/viewer/gpu/rect.wgsl"),
            &[Some(&uniform_layout), Some(&atlas_layout), Some(&atlas_layout)],
        );
        let glyph_pipeline = pipeline(
            "ui glyphs",
            include_str!("../../zig/src/viewer/gpu/glyph.wgsl"),
            &[Some(&uniform_layout), Some(&atlas_layout)],
        );
        let mut ui = Self {
            uniform,
            uniform_group,
            atlas_layout,
            atlas_texture: None,
            atlas_group: None,
            rect_pipeline,
            glyph_pipeline,
            rects: Stream { buffer: None, label: "ui rects" },
            glyphs: Stream { buffer: None, label: "ui glyphs" },
            pictures,
        };
        // Both pipelines need one, also before there is any text.
        ui.set_atlas(device, queue, 1, 1, &[0]);
        ui
    }

    fn set_atlas(&mut self, device: &wgpu::Device, queue: &wgpu::Queue, width: u32, height: u32, pixels: &[u8]) {
        let size = wgpu::Extent3d { width, height, depth_or_array_layers: 1 };
        let layout = wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(width), rows_per_image: None };
        if let Some(texture) = &self.atlas_texture && texture.size() == size {
            queue.write_texture(texture.as_image_copy(), pixels, layout, size);
            return;
        }
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("glyph atlas"),
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::R8Unorm,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        queue.write_texture(texture.as_image_copy(), pixels, layout, size);
        // Glyphs at rest lie on whole pixels, so this only smooths those that are being scaled.
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            mag_filter: wgpu::FilterMode::Linear, min_filter: wgpu::FilterMode::Linear, ..Default::default()
        });
        self.atlas_group = Some(device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("glyph atlas"),
            layout: &self.atlas_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&texture.create_view(&Default::default())),
                },
                wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(&sampler) },
            ],
        }));
        self.atlas_texture = Some(texture);
    }

    fn draw(&mut self, frame: Frame, size: (u32, u32), ui: Ui, layers: &[Layer]) {
        let Frame { device, queue, encoder, view, .. } = frame;
        queue.write_buffer(&self.uniform, 0, bytemuck::bytes_of(&[size.0 as f32, size.1 as f32, 0., 0.]));
        let rects = self.rects.write(device, queue, bytemuck::cast_slice(ui.rects));
        let glyphs = self.glyphs.write(device, queue, bytemuck::cast_slice(ui.glyphs));
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("ui"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations { load: wgpu::LoadOp::Load, store: wgpu::StoreOp::Store },
            })],
            ..Default::default()
        });
        pass.set_bind_group(0, &self.uniform_group, &[]);
        pass.set_bind_group(1, &self.atlas_group, &[]);
        const STRIDE: u64 = size_of::<Rect>() as u64;
        let (mut r, mut g) = (0, 0);
        for layer in layers {
            // Offset the buffer instead of using a nonzero first instance
            // (unavailable on WebGL2).
            if let Some(buffer) = rects.filter(|_| layer.rects != 0) {
                pass.set_pipeline(&self.rect_pipeline);
                // Each picture needs its own texture, so it splits the run.
                let first = (r / STRIDE) as usize;
                let boxes = &ui.rects[first..first + layer.rects as usize];
                let mut start = 0;
                while start < boxes.len() {
                    let picture = boxes[start].picture();
                    let end = match picture {
                        Some(_) => start + 1,
                        None => boxes[start..].iter().position(|b| b.picture().is_some()).map_or(boxes.len(), |n| start + n),
                    };
                    pass.set_bind_group(2, self.pictures.group(picture), &[]);
                    pass.set_vertex_buffer(0, buffer.slice(r + start as u64 * STRIDE..));
                    pass.draw(0..6, 0..(end - start) as u32);
                    start = end;
                }
                r += u64::from(layer.rects) * STRIDE;
            }
            if let Some(buffer) = glyphs.filter(|_| layer.glyphs != 0) {
                pass.set_pipeline(&self.glyph_pipeline);
                pass.set_vertex_buffer(0, buffer.slice(g..));
                pass.draw(0..6, 0..layer.glyphs);
                g += u64::from(layer.glyphs) * size_of::<Glyph>() as u64;
            }
        }
    }
}
