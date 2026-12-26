@fragment
fn vp_effect_fragment(in: VpOut) -> @location(0) vec4f {
  // What the plain color would cover.
  var solid = in;
  solid.color = vec4f(0.0, 0.0, 0.0, select(1.0, -1.0, in.color.a < 0.0));
  let covered = vp_box(solid).a;
  let half = vp_paint.box.zw * 0.5;
  let radius = min(vp_paint.state.z, min(half.x, half.y));
  let edge = -vp_cornered_box(in.pos.xy - vp_paint.box.xy - half, half, radius, vp_paint.state.w);
  let opacity = vp_paint.more.x;
  let c = vp_effect(in.pos.xy, vec4f(in.color.rgb, abs(in.color.a) / max(opacity, 0.001)), edge);
  return vec4f(c.rgb, c.a * covered * opacity);
}
