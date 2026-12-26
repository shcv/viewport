@fragment
fn vp_effect_fragment(in: VpOut) -> @location(0) vec4f {
  let covered = vp_covered(in);
  let p = in.pos.xy - vp_paint.box.xy;
  let q = min(p, vp_paint.box.zw - p);
  let opacity = vp_paint.more.x;
  let c = vp_effect(in.pos.xy, vec4f(in.color.rgb, in.color.a / max(opacity, 0.001)), min(q.x, q.y));
  return vec4f(c.rgb, c.a * vp_contrast(covered, c.rgb) * opacity);
}
