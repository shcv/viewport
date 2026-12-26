// Connects an app's effect to rect.wgsl and glyph.wgsl.
struct VpPaint {
  box: vec4f,
  // Pointer, pixels in a unit, time.
  light: vec4f,
  // Hover, press, corner radius, kinds of the corners.
  state: vec4f,
  a: vec4f,
  b: vec4f,
  // Opacity.
  more: vec4f,
};
@group(3) @binding(0) var<uniform> vp_paint: VpPaint;

fn vp_effect(pos: vec2f, color: vec4f, edge: f32) -> vec4f {
  let unit = vp_paint.light.z;
  let a = vp_paint.a;
  let b = vp_paint.b;
  return clamp(effect(Pixel(
    (pos - vp_paint.box.xy) / unit, vp_paint.box.zw / unit, color, edge / unit,
    (vp_paint.light.xy - vp_paint.box.xy) / unit, vp_paint.light.w, vp_paint.state.x, vp_paint.state.y, 1.0 / unit,
    array<f32, 8>(a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w),
  )), vec4f(0.0), vec4f(1.0));
}
