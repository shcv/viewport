struct Uniforms { viewport_size: vec2f, _pad: vec2f };
@group(0) @binding(0) var<uniform> uniforms: Uniforms;
@group(1) @binding(0) var atlas_tex: texture_2d<f32>;
@group(1) @binding(1) var atlas_samp: sampler;

struct VOut {
  @builtin(position) pos: vec4f,
  @location(0) uv: vec2f,
  @location(1) color: vec4f,
  @location(2) @interpolate(flat) clip: vec4f,
};

@vertex
fn vs_main(
  @builtin(vertex_index) vidx: u32,
  @location(0) rect: vec4f,
  @location(1) uv: vec4f,
  @location(2) color: vec4f,
  @location(3) clip: vec4f,
) -> VOut {
  // See rect shader's identical comment: must be function-local.
  var corners = array<vec2f, 6>(
    vec2f(0.0, 0.0), vec2f(1.0, 0.0), vec2f(0.0, 1.0),
    vec2f(1.0, 0.0), vec2f(1.0, 1.0), vec2f(0.0, 1.0),
  );
  let corner = corners[vidx];
  let px = rect.xy + corner * rect.zw;
  let ndc = vec2f(
    (px.x / uniforms.viewport_size.x) * 2.0 - 1.0,
    1.0 - (px.y / uniforms.viewport_size.y) * 2.0,
  );
  var out: VOut;
  out.pos = vec4f(ndc, 0.0, 1.0);
  out.uv = mix(uv.xy, uv.zw, corner);
  out.color = color;
  out.clip = clip;
  return out;
}

// Light text looks thinner than dark text with the same coverage, so its edges
// are made stronger. Fitted to what Chromium draws. Same as raster.zig.
fn contrast(covered: f32, color: vec3f) -> f32 {
  let k = 0.08 + 0.3 * dot(color, vec3f(0.3, 0.59, 0.11));
  return covered * (1.0 + k) / (1.0 + covered * k);
}

@fragment
fn fs_main(in: VOut) -> @location(0) vec4f {
  if (in.pos.x < in.clip.x || in.pos.x > in.clip.z || in.pos.y < in.clip.y || in.pos.y > in.clip.w) {
    discard;
  }
  let a = textureSample(atlas_tex, atlas_samp, in.uv).r;
  return vec4f(in.color.rgb, in.color.a * contrast(a, in.color.rgb));
}
