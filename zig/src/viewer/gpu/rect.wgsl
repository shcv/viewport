struct VpUniforms { viewport_size: vec2f, _pad: vec2f };
@group(0) @binding(0) var<uniform> vp_uniforms: VpUniforms;
@group(1) @binding(0) var vp_atlas: texture_2d<f32>;
@group(1) @binding(1) var vp_atlas_sampler: sampler;
@group(2) @binding(0) var vp_picture: texture_2d<f32>;
@group(2) @binding(1) var vp_picture_sampler: sampler;

struct VpOut {
  @builtin(position) pos: vec4f,
  @location(0) color: vec4f,
  @location(1) @interpolate(flat) clip: vec4f,
  @location(2) @interpolate(flat) rect: vec4f,
  @location(3) @interpolate(flat) style: vec4f,
};

@vertex
fn vp_vertex(
  @builtin(vertex_index) vidx: u32,
  @location(0) rect: vec4f,
  @location(1) color: vec4f,
  @location(2) clip: vec4f,
  @location(3) style: vec4f,
) -> VpOut {
  // Two triangles. Not looked up in an array: the Android emulator then draws nothing.
  let corner = vec2f(f32(vidx == 1u || vidx == 3u || vidx == 4u), f32(vidx == 2u || vidx >= 4u));
  var px = rect.xy + corner * rect.zw;
  let axis = style.zw;
  // Part of a shape: `style` is a place in the atlas.
  let part = color.a < 0.0;
  if (!part && vp_is_line(axis)) {
    // Pad for the antialiasing fringe. The clip stays in pixel coordinates.
    let offset = (corner - vec2f(0.5)) * (rect.zw + vec2f(2.0));
    px = rect.xy + rect.zw * 0.5 + axis * offset.x + vec2f(-axis.y, axis.x) * offset.y;
  }
  if (!part && style.y < 0.0) {
    px = px + (corner * 2.0 - vec2f(1.0)) * -style.y;
  }
  let ndc = vec2f(
    (px.x / vp_uniforms.viewport_size.x) * 2.0 - 1.0,
    1.0 - (px.y / vp_uniforms.viewport_size.y) * 2.0,
  );
  var out: VpOut;
  out.pos = vec4f(ndc, 0.0, 1.0);
  out.color = color;
  out.clip = clip;
  out.rect = rect;
  out.style = style;
  return out;
}

// The last two numbers of a style are the direction of a line, or the kinds of
// a box's corners and then a two, which no direction has.
fn vp_is_line(axis: vec2f) -> bool {
  return any(axis != vec2f(0.0)) && axis.y < 1.5;
}

// Signed distance to a box whose corners are not all round. Same
// as raster.zig's `cornered`.
fn vp_cornered_box(p: vec2f, b: vec2f, r: f32, kinds: f32) -> f32 {
  let shift = select(select(6u, 0u, p.y < 0.0), select(4u, 2u, p.y < 0.0), p.x >= 0.0);
  let kind = (u32(kinds) >> shift) & 3u;
  let q = abs(p) - b;
  let flat_side = max(q.x, q.y);
  if (kind == 1u) {
    return max(flat_side, (q.x + q.y + r) * 0.70710678);
  }
  if (kind == 2u) {
    return length(max(q, vec2f(0.0))) + min(flat_side, 0.0);
  }
  return vp_rounded_box(p, b, r);
}

// Inigo Quilez rounded-box SDF: signed distance from point p (rect-
// relative to its center) to a box of half-extents b with corner
// radius r. Matches raster.zig's `fillRoundedRect`/`strokeRoundedRect`
// formula exactly (there in f64, here in f32 per the parity strategy —
// GPU-vs-CPU may differ by <= 1 on AA edge pixels).
fn vp_rounded_box(p: vec2f, b: vec2f, r: f32) -> f32 {
  let q = abs(p) - (b - vec2f(r, r));
  return length(max(q, vec2f(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
}

fn vp_box(in: VpOut) -> vec4f {
  if (in.pos.x < in.clip.x || in.pos.x > in.clip.z || in.pos.y < in.clip.y || in.pos.y > in.clip.w) {
    discard;
  }
  if (in.color.a <= -2.0) {
    let part = in.style.zw - in.style.xy;
    let uv = in.style.xy + part * (in.pos.xy - in.rect.xy) / in.rect.zw;
    // How many of its pixels fall on one here decides which size to read.
    let ratio = part * vec2f(textureDimensions(vp_picture, 0)) / in.rect.zw;
    // Its colors are multiplied by its opacity, so edges do not darken.
    let c = textureSampleLevel(vp_picture, vp_picture_sampler, uv, log2(max(1.0, max(ratio.x, ratio.y))));
    let size = in.rect.zw * 0.5;
    var a = c.a * (-2.0 - in.color.a);
    if (in.color.g > 0.0) {
      let d = vp_cornered_box(in.pos.xy - in.rect.xy - size, size, min(in.color.g, min(size.x, size.y)), in.color.b);
      a = a * clamp(0.5 - d, 0.0, 1.0);
    }
    return vec4f(c.rgb / max(c.a, 0.001), a);
  }
  if (in.color.a < 0.0) {
    var covered = 1.0;
    if (in.style.x >= 0.0) {
      let uv = mix(in.style.xy, in.style.zw, (in.pos.xy - in.rect.xy) / in.rect.zw);
      covered = textureSampleLevel(vp_atlas, vp_atlas_sampler, uv, 0.0).r;
    }
    return vec4f(in.color.rgb, -in.color.a * covered);
  }
  let corner_radius = in.style.x;
  let border_width = in.style.y;
  if (corner_radius <= 0.0 && border_width == 0.0) {
    return vec4f(in.color.rgb, in.color.a);
  }
  let half = in.rect.zw * 0.5;
  let center = in.rect.xy + half;
  var p = in.pos.xy - center;
  let axis = in.style.zw;
  if (vp_is_line(axis)) {
    p = vec2f(dot(p, axis), dot(p, vec2f(-axis.y, axis.x)));
  }
  if (border_width < 0.0) {
    // A shadow. Same as raster.zig's fillShadow.
    let blur = -border_width;
    let corner = min(max(corner_radius, blur * 0.5), min(half.x, half.y));
    var d = vp_rounded_box(p, half, corner);
    if (axis.y > 1.5) {
      d = vp_cornered_box(p, half, corner, axis.x);
    }
    return vec4f(in.color.rgb, in.color.a * smoothstep(0.0, 1.0, (blur - d) / (2.0 * blur)));
  }
  let r = min(abs(corner_radius), min(half.x, half.y));
  if (axis.y > 1.5) {
    let d = vp_cornered_box(p, half, r, axis.x);
    if (corner_radius < 0.0) {
      if (d + border_width >= 0.5) {
        discard;
      }
      return in.color;
    }
    var covered = clamp(0.5 - d, 0.0, 1.0);
    if (border_width > 0.0) {
      covered = covered * clamp(0.5 + d + border_width, 0.0, 1.0);
    }
    if (covered <= 0.0) {
      discard;
    }
    return vec4f(in.color.rgb, in.color.a * covered);
  }
  if (corner_radius < 0.0) {
    // Below a solid border, which smooths this edge.
    let inner = max(half - vec2f(border_width), vec2f(0.0));
    if (vp_rounded_box(p, inner, max(r - border_width, 0.0)) >= 0.5) {
      discard;
    }
    return in.color;
  }
  var coverage = 1.0;
  if (corner_radius > 0.0) {
    let d = vp_rounded_box(p, half, r);
    coverage = clamp(0.5 - d, 0.0, 1.0);
  }
  if (border_width > 0.0) {
    let inner_half = max(half - vec2f(border_width, border_width), vec2f(0.0, 0.0));
    let inner_r = max(r - border_width, 0.0);
    let d_inner = vp_rounded_box(p, inner_half, inner_r);
    let inner_exclusion = clamp(0.5 + d_inner, 0.0, 1.0);
    coverage = coverage * inner_exclusion;
  }
  if (coverage <= 0.0) {
    discard;
  }
  return vec4f(in.color.rgb, in.color.a * coverage);
}

@fragment
fn vp_fragment(in: VpOut) -> @location(0) vec4f {
  return vp_box(in);
}
