// A thin bar that lights up near the pointer. Number: which metal.
fn effect(p: Pixel) -> vec4f {
  let d = (p.at.y - p.pointer.y) / 120.0;
  let aside = (p.at.x - p.pointer.x) / 160.0;
  let close = exp(-min(d * d + aside * aside, 40.0));
  // A slow pulse runs through it otherwise.
  let pulse = pow(0.5 + 0.5 * sin(p.at.y * 0.025 - p.time * 1.4 + p.values[0] * 1.6), 6.0);
  let light = 0.22 + 0.25 * pulse + 0.75 * close;
  return vec4f(tone(p.values[0], light, p.at.y * 0.02), 0.45 + 0.55 * light);
}
