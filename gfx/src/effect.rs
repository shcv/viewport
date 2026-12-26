//! Effects: a function in WGSL, from the app, that colors pixels in place of a
//! plain color. It is checked before the graphics driver sees it, because it may
//! come from an app that nobody trusts: it can only compute a color from its
//! input, in a limited number of steps.
use crate::wgpu;
use bytemuck::{Pod, Zeroable};
use std::{collections::HashMap, future::Future, pin::Pin, task::{Context, Poll, Waker}};
use wgpu::naga::{self, Block, Expression, Statement};

/// Matches `Paint` in `zig/src/viewer/effects.zig`. The first part is what the
/// shader gets, and the second says which instances it is for.
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct Paint {
    pub input: [[f32; 4]; 6],
    pub effect: u32,
    /// Glyphs, not rectangles.
    pub glyphs: u32,
    pub first: u32,
    pub count: u32,
}

/// The most steps for one pixel, and bytes of source.
pub const MAX_STEPS: usize = 4000;
const MAX_SOURCE: usize = 32 * 1024;
/// The largest value it can hold, in bytes.
const MAX_VALUE: u32 = 1024;

const INPUT: &str = include_str!("../../zig/src/viewer/gpu/effect_input.wgsl");
const UNIFORM: &str = include_str!("../../zig/src/viewer/gpu/effect_uniform.wgsl");
const RECT: [&str; 2] = [include_str!("../../zig/src/viewer/gpu/rect.wgsl"), include_str!("../../zig/src/viewer/gpu/effect_rect.wgsl")];
const GLYPH: [&str; 2] = [include_str!("../../zig/src/viewer/gpu/glyph.wgsl"), include_str!("../../zig/src/viewer/gpu/effect_glyph.wgsl")];

fn parse(source: &str) -> Result<naga::Module, String> {
    let module = naga::front::wgsl::parse_str(source).map_err(|e| e.emit_to_string(source))?;
    naga::valid::Validator::new(naga::valid::ValidationFlags::all(), naga::valid::Capabilities::empty())
        .validate(&module)
        .map_err(|e| e.emit_to_string(source))?;
    Ok(module)
}

/// How many steps a block takes at most. Of two branches both count, because
/// graphics hardware often runs both.
fn steps(block: &Block, functions: &[usize]) -> Result<usize, String> {
    let mut n = 0usize;
    for s in block {
        n = n.saturating_add(match s {
            Statement::Emit(range) => range.clone().count(),
            Statement::Block(b) => steps(b, functions)?,
            Statement::If { accept, reject, .. } => steps(accept, functions)?.saturating_add(steps(reject, functions)?),
            Statement::Switch { cases, .. } => {
                let mut all = 0usize;
                for c in cases { all = all.saturating_add(steps(&c.body, functions)?); }
                all
            }
            // Functions come after those that they call.
            Statement::Call { function, .. } => functions[function.index()].saturating_add(1),
            Statement::Store { .. } | Statement::Return { .. } | Statement::Break => 1,
            Statement::Loop { .. } => return Err("an effect cannot have loops".into()),
            Statement::Kill => return Err("an effect cannot discard: return no opacity instead".into()),
            _ => return Err("an effect can only compute a color".into()),
        });
    }
    Ok(n)
}

/// How many steps the effect takes for a pixel, or why it is not allowed.
pub fn check(source: &str) -> Result<usize, String> {
    if source.len() > MAX_SOURCE { return Err("the source of the effect is too long".into()); }
    // With nothing else in it, so that it cannot name what belongs to the viewer.
    let whole = format!("{INPUT}{source}");
    let module = parse(&whole)?;
    let own = naga::front::wgsl::parse_str(INPUT).map_err(|e| e.emit_to_string(INPUT))?;
    if !module.global_variables.is_empty() || !module.entry_points.is_empty() || !module.overrides.is_empty() {
        return Err("an effect has only functions, constants and types".into());
    }
    let names = module.functions.iter().skip(own.functions.len()).map(|(_, f)| &f.name)
        .chain(module.constants.iter().map(|(_, c)| &c.name))
        .chain(module.types.iter().map(|(_, t)| &t.name));
    if names.flatten().any(|n| n.to_lowercase().starts_with("vp_") || n.starts_with("Vp")) {
        return Err("names that begin with vp_ are the viewer's".into());
    }
    if module.types.iter().any(|(_, t)| t.inner.size(module.to_ctx()) > MAX_VALUE) {
        return Err("an effect cannot hold that much".into());
    }
    let mut functions = Vec::with_capacity(module.functions.len());
    let mut most = None;
    for (_, f) in module.functions.iter() {
        if f.expressions.iter().any(|(_, e)| matches!(e, Expression::Derivative { .. })) {
            return Err("an effect cannot compare pixels: use p.pixel".into());
        }
        let n = steps(&f.body, &functions)?;
        functions.push(n);
        if f.name.as_deref() == Some("effect") { most = Some(n); }
    }
    let n = most.ok_or("there is no function `effect`")?;
    if n > MAX_STEPS { return Err(format!("the effect takes {n} steps, and at most {MAX_STEPS} are allowed")); }
    // Whether it fits, and its input and result are right.
    for part in [RECT, GLYPH] { parse(&assemble(source, part))?; }
    Ok(n)
}

fn assemble(source: &str, [first, last]: [&str; 2]) -> String {
    format!("{INPUT}{source}\n{UNIFORM}{first}{last}")
}

/// What the browser or driver says about a pipeline, once it does.
type Verdict = Pin<Box<dyn Future<Output = Option<wgpu::Error>>>>;

enum Pipeline { Waiting(wgpu::RenderPipeline, Verdict), Ready(wgpu::RenderPipeline), Bad }

struct Effect {
    revision: u32,
    /// None if it was refused.
    source: Option<String>,
    /// For rectangles, and for glyphs.
    pipelines: [Option<Pipeline>; 2],
}

/// An effect as the app gave it.
pub struct Source<'a> { pub id: u32, pub revision: u32, pub text: &'a str }

pub(crate) struct Effects {
    pub layout: wgpu::BindGroupLayout,
    buffer: Option<(wgpu::Buffer, wgpu::BindGroup)>,
    all: HashMap<u32, Effect>,
    pub problems: Vec<String>,
}

const STRIDE: usize = 256;
const INPUT_SIZE: usize = size_of::<[[f32; 4]; 6]>();

impl Effects {
    pub fn new(device: &wgpu::Device) -> Self {
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("effect"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: true,
                    min_binding_size: wgpu::BufferSize::new(INPUT_SIZE as u64),
                },
                count: None,
            }],
        });
        Self { layout, buffer: None, all: HashMap::new(), problems: Vec::new() }
    }

    /// Check those that are new, and forget those that are gone.
    pub fn update<'a>(&mut self, sources: impl Iterator<Item = Source<'a>> + Clone) {
        if !self.all.is_empty() { self.all.retain(|id, _| sources.clone().any(|s| s.id == *id)); }
        for s in sources {
            if self.all.get(&s.id).is_some_and(|e| e.revision == s.revision) { continue; }
            let source = match check(s.text) {
                Ok(_) => Some(s.text.to_owned()),
                Err(why) => { self.problems.push(format!("effect {}: {why}", s.id)); None }
            };
            self.all.insert(s.id, Effect { revision: s.revision, source, pipelines: [None, None] });
        }
    }

    /// Upload the input, and get ready what it needs. Returns whether some of it
    /// is not ready yet. Until then, those elements have their plain color.
    pub fn prepare(
        &mut self, device: &wgpu::Device, queue: &wgpu::Queue, paints: &[Paint],
        make: impl Fn(&str, bool) -> wgpu::RenderPipeline,
    ) -> bool {
        if paints.is_empty() { return false; }
        let mut bytes = vec![0; paints.len() * STRIDE];
        for (to, p) in bytes.chunks_exact_mut(STRIDE).zip(paints) { to[..INPUT_SIZE].copy_from_slice(bytemuck::bytes_of(&p.input)); }
        if self.buffer.as_ref().is_none_or(|b| b.0.size() < bytes.len() as u64) {
            let buffer = device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("effects"),
                size: bytes.len().next_power_of_two() as u64,
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            let group = device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("effects"),
                layout: &self.layout,
                entries: &[wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding { buffer: &buffer, offset: 0, size: wgpu::BufferSize::new(INPUT_SIZE as u64) }),
                }],
            });
            self.buffer = Some((buffer, group));
        }
        if let Some((buffer, _)) = &self.buffer { queue.write_buffer(buffer, 0, &bytes); }

        let mut waiting = false;
        for p in paints {
            let Some(effect) = self.all.get_mut(&p.effect) else { continue };
            let Some(source) = &effect.source else { continue };
            let glyphs = p.glyphs != 0;
            let slot = &mut effect.pipelines[usize::from(glyphs)];
            let pipeline = slot.take().unwrap_or_else(|| {
                let scope = device.push_error_scope(wgpu::ErrorFilter::Validation);
                let made = make(&assemble(source, if glyphs { GLYPH } else { RECT }), glyphs);
                Pipeline::Waiting(made, Box::pin(scope.pop()))
            });
            *slot = Some(match pipeline {
                Pipeline::Waiting(made, mut verdict) => match verdict.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
                    Poll::Ready(None) => Pipeline::Ready(made),
                    Poll::Ready(Some(why)) => {
                        self.problems.push(format!("effect {}: {why}", p.effect));
                        Pipeline::Bad
                    }
                    Poll::Pending => { waiting = true; Pipeline::Waiting(made, verdict) }
                },
                other => other,
            });
        }
        waiting
    }

    /// What to draw paint number `index` with, if it is ready.
    pub fn bind(&self, pass: &mut wgpu::RenderPass, index: usize, paint: &Paint) -> bool {
        let Some(Pipeline::Ready(pipeline)) = self.all.get(&paint.effect).and_then(|e| e.pipelines[usize::from(paint.glyphs != 0)].as_ref()) else { return false };
        let Some((_, group)) = &self.buffer else { return false };
        pass.set_pipeline(pipeline);
        pass.set_bind_group(3, group, &[(index * STRIDE) as u32]);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_color_in_limited_steps() {
        assert!(check("fn effect(p: Pixel) -> vec4f { return vec4f(p.at / p.size, vp_noise(p.at), p.values[2]); }").unwrap() < 1000);
        // Twice the steps with each function, a thousand times over.
        let mut deep = String::from("fn f0(x: f32) -> f32 { return x * 1.5 + 1.0; }\n");
        for i in 1..12 { deep += &format!("fn f{i}(x: f32) -> f32 {{ return f{0}(x) + f{0}(x + 1.0); }}\n", i - 1); }
        deep += "fn effect(p: Pixel) -> vec4f { return vec4f(f11(p.at.x)); }";
        let brackets = format!("fn effect(p: Pixel) -> vec4f {{ return vec4f({}1.0{}); }}", "(".repeat(5000), ")".repeat(5000));
        for (source, why) in [
            ("fn effect(p: Pixel) -> vec4f { var a = 0.0; while (true) { a += 1.0; } return vec4f(a); }", "loops"),
            ("fn effect(p: Pixel) -> vec4f { var a = 0.0; for (var i = 0; i < 3; i++) { a += 1.0; } return vec4f(a); }", "loops"),
            ("fn effect(p: Pixel) -> vec4f { return effect(p); }", "recursive"),
            ("fn effect(p: Pixel) -> vec4f { return textureLoad(vp_atlas, vec2i(0), 0); }", "vp_atlas"),
            ("fn effect(p: Pixel) -> vec4f { return vp_paint.box; }", "vp_paint"),
            ("@group(1) @binding(0) var t: texture_2d<f32>; fn effect(p: Pixel) -> vec4f { return textureLoad(t, vec2i(0), 0); }", "only functions"),
            ("var<private> last: f32; fn effect(p: Pixel) -> vec4f { last += 1.0; return vec4f(last); }", "only functions"),
            ("fn vp_effect(p: Pixel) -> f32 { return 1.0; } fn effect(p: Pixel) -> vec4f { return vec4f(1.0); }", "viewer's"),
            ("fn effect(p: Pixel) -> vec4f { var a: array<f32, 9999>; return vec4f(a[u32(p.at.x)]); }", "hold"),
            ("fn effect(p: Pixel) -> vec4f { return vec4f(dpdx(p.at.x)); }", "p.pixel"),
            ("fn effect(p: Pixel) -> vec4f { discard; }", ""),
            ("fn effect(p: vec2f) -> vec4f { return vec4f(1.0); }", ""),
            ("fn effect(p: Pixel) -> f32 { return 1.0; }", ""),
            ("fn other() {}", "no function"),
            ("not a shader", ""),
            (&deep, "steps"),
            (&brackets, ""),
        ] {
            let e = check(source).expect_err(source);
            assert!(e.contains(why), "{source}\n{e}");
        }
    }

    #[test]
    fn the_gallery_has_only_allowed_ones() {
        let metal = include_str!("../../examples/gallery/effects/metal.wgsl");
        for (name, source) in [
            ("sheen", include_str!("../../examples/gallery/effects/sheen.wgsl")),
            ("coin", include_str!("../../examples/gallery/effects/coin.wgsl")),
            ("lamp", include_str!("../../examples/gallery/effects/lamp.wgsl")),
            ("card", include_str!("../../examples/gallery/effects/card.wgsl")),
        ] {
            let start = std::time::Instant::now();
            let steps = check(&format!("{metal}{source}")).unwrap_or_else(|e| panic!("{name}: {e}"));
            println!("{name}: {steps} steps, checked in {:?}", start.elapsed());
        }
    }
}
