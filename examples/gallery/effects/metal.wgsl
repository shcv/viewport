// Polished metal. Numbers: which one (0 copper, 1 silver, 2 gold, 3 platinum),
// how much grain, and how wide the bevel at the edge is.

// From dark at 0 to a highlight at 1.
fn tone(kind: f32, light: f32, along: f32) -> vec3f {
  var dark = vec3f(0.20, 0.07, 0.03);
  var middle = vec3f(0.72, 0.38, 0.22);
  var bright = vec3f(1.0, 0.87, 0.75);
  if (kind > 0.5) { dark = vec3f(0.18, 0.20, 0.23); middle = vec3f(0.62, 0.66, 0.70); bright = vec3f(1.0); }
  if (kind > 1.5) { dark = vec3f(0.24, 0.13, 0.02); middle = vec3f(0.80, 0.58, 0.17); bright = vec3f(1.0, 0.96, 0.76); }
  if (kind > 2.5) {
    // A little of every color, depending on the direction.
    let hue = 0.5 + 0.5 * cos(along + vec3f(0.0, 2.1, 4.2));
    dark = vec3f(0.17, 0.17, 0.25);
    middle = mix(vec3f(0.68, 0.71, 0.78), hue, 0.16);
    bright = mix(vec3f(1.0), hue, 0.08);
  }
  let l = clamp(light, 0.0, 1.0);
  return mix(mix(dark, middle, smoothstep(0.0, 0.5, l)), bright, smoothstep(0.45, 1.0, l));
}

// Near 1 close to the pointer.
fn near(p: Pixel, reach: f32) -> f32 {
  let d = (p.at - p.pointer) / reach;
  return exp(-min(dot(d, d), 40.0));
}

// A narrow highlight that crosses the element now and then.
fn glint(p: Pixel, width: f32) -> f32 {
  let way = p.size.x + p.size.y + 500.0;
  let d = (p.at.x + 0.5 * p.at.y - (fract(p.time * 0.11 + 0.17) * way - 100.0)) / width;
  return exp(-min(d * d, 40.0));
}
