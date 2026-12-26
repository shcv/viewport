// A dark card with a fine grid, and a line around it that catches the light.
// Number: which metal.
fn effect(p: Pixel) -> vec4f {
  let v = p.at / p.size;
  let close = near(p, 170.0);
  var c = mix(p.color.rgb * 1.35, p.color.rgb * 0.75, v.y);
  let cell = abs(fract(p.at / 24.0) - 0.5) * 24.0;
  let line = 1.0 - smoothstep(0.0, 1.0, 12.0 - max(cell.x, cell.y));
  let metal = tone(p.values[0], 0.55 + 0.4 * close, v.x * 4.0 + p.time * 0.3);
  c += metal * (0.035 * line + 0.13 * close * (0.5 + line) + 0.05 * glint(p, 60.0));
  let rim = 1.0 - smoothstep(1.0, 1.0 + p.pixel, p.edge);
  let corner = pow(0.5 + 0.5 * sin((v.x + v.y) * 3.1 + p.time * 0.4), 3.0);
  c = mix(c, metal, rim * clamp(0.18 + 0.4 * corner + 0.8 * close + 0.2 * p.hover, 0.0, 1.0));
  return vec4f(c, p.color.a);
}
