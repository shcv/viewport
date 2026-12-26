struct VpUniforms { viewport_size: vec2f, _pad: vec2f };
@group(0) @binding(0) var<uniform> vp_uniforms: VpUniforms;
@group(1) @binding(0) var vp_atlas: texture_2d<f32>;
@group(1) @binding(1) var vp_atlas_sampler: sampler;

struct VpOut {
  @builtin(position) pos: vec4f,
  @location(0) uv: vec2f,
  @location(1) color: vec4f,
  @location(2) @interpolate(flat) clip: vec4f,
};

@vertex
fn vp_vertex(
  @builtin(vertex_index) vidx: u32,
  @location(0) rect: vec4f,
  @location(1) uv: vec4f,
  @location(2) color: vec4f,
  @location(3) clip: vec4f,
) -> VpOut {
  // Two triangles. Not looked up in an array: the Android emulator then draws nothing.
  let corner = vec2f(f32(vidx == 1u || vidx == 3u || vidx == 4u), f32(vidx == 2u || vidx >= 4u));
  let px = rect.xy + corner * rect.zw;
  let ndc = vec2f(
    (px.x / vp_uniforms.viewport_size.x) * 2.0 - 1.0,
    1.0 - (px.y / vp_uniforms.viewport_size.y) * 2.0,
  );
  var out: VpOut;
  out.pos = vec4f(ndc, 0.0, 1.0);
  out.uv = mix(uv.xy, uv.zw, corner);
  out.color = color;
  out.clip = clip;
  return out;
}

// Light text looks thinner than dark text with the same coverage, so its edges
// are made stronger. Fitted to what Chromium draws. Same as raster.zig.
fn vp_contrast(covered: f32, color: vec3f) -> f32 {
  let k = 0.08 + 0.3 * dot(color, vec3f(0.3, 0.59, 0.11));
  return covered * (1.0 + k) / (1.0 + covered * k);
}

fn vp_covered(in: VpOut) -> f32 {
  if (in.pos.x < in.clip.x || in.pos.x > in.clip.z || in.pos.y < in.clip.y || in.pos.y > in.clip.w) {
    discard;
  }
  return textureSampleLevel(vp_atlas, vp_atlas_sampler, in.uv, 0.0).r;
}

@fragment
fn vp_fragment(in: VpOut) -> @location(0) vec4f {
  return vec4f(in.color.rgb, in.color.a * vp_contrast(vp_covered(in), in.color.rgb));
}
