fn effect(p: Pixel) -> vec4f {
  let kind = p.values[0];
  let v = p.at.y / p.size.y;
  let along = p.at.x * 0.011 + v * 1.3 - p.time * 0.35;
  // Light from above, the dark line of a horizon, and light from the ground.
  var light = mix(0.86, 0.50, smoothstep(0.0, 0.52, v)) - 0.26 * smoothstep(0.46, 0.58, v) + 0.36 * smoothstep(0.58, 1.0, v);
  light += 0.13 * sin(along * 2.0) + 0.07 * sin(along * 4.3 + 1.0);
  light += p.values[1] * (vp_noise(vec2f(p.at.x * 0.03, p.at.y * 2.0)) - 0.5);
  // A bevel: its upper side catches the light.
  let bevel = 1.0 - smoothstep(0.0, max(p.values[2], 0.01), p.edge);
  light += bevel * mix(0.35, -0.35, v);
  light += 0.45 * near(p, 70.0) + 0.5 * glint(p, 16.0) + 0.12 * p.hover - 0.22 * p.press;
  return vec4f(tone(kind, light, along * 2.0), 1.0);
}
