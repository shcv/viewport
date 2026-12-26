// A coin, engraved with waves inside rings. Numbers: which metal, and how deep
// the engraving is.
fn ring(r: f32, at: f32, width: f32) -> f32 {
  return 1.0 - smoothstep(width * 0.5, width, abs(r - at));
}

// The height of the surface at `d`, where the edge of the coin is at 1.
fn height(d: vec2f) -> f32 {
  let r = length(d);
  let turn = atan2(d.y, d.x + 0.00001);
  var h = ring(r, 0.92, 0.05) + 0.7 * ring(r, 0.61, 0.03);
  // Two waves around the center, crossing each other.
  let wave = 0.045 * sin(turn * 18.0);
  h += 0.6 * max(ring(r, 0.76 + wave, 0.03), ring(r, 0.76 - wave, 0.03));
  // A star in the middle.
  let petal = 0.20 + 0.27 * pow(abs(cos(turn * 4.0)), 3.0);
  h += (1.0 - smoothstep(petal - 0.05, petal, r)) * (1.0 - 0.6 * r);
  return h;
}

fn effect(p: Pixel) -> vec4f {
  let radius = 0.5 * min(p.size.x, p.size.y);
  let d = (p.at - 0.5 * p.size) / radius;
  let r = length(d);
  let step = 1.0 / radius;
  let h = height(d);
  let slope = vec2f(height(d + vec2f(step, 0.0)) - h, height(d + vec2f(0.0, step)) - h) * radius * 0.05 * p.values[1];
  // The light is at the pointer, or circles slowly.
  let away = (p.pointer - 0.5 * p.size) / radius;
  let circle = vec2f(cos(p.time * 0.5 - 2.2), sin(p.time * 0.5 - 2.2)) * 1.4;
  let source = mix(circle, away, exp(-min(dot(away, away) * 0.12, 40.0)));
  let normal = normalize(vec3f(-slope, 1.0));
  let beam = normalize(vec3f(source - d, 1.0));
  let shine = pow(max(dot(normal, normalize(beam + vec3f(0.0, 0.0, 1.0))), 0.0), 16.0);
  // Turned metal: streaks that point at the light.
  let turned = atan2(d.y, d.x + 0.00001) - atan2(source.y, source.x + 0.00001);
  var light = 0.16 + 0.34 * max(dot(normal, beam), 0.0) + 0.42 * shine + 0.10 * cos(turned * 2.0) + 0.05 * sin(r * radius * 1.6);
  // The milled edge.
  let mill = smoothstep(0.955, 0.965, r);
  light = mix(light, 0.35 + 0.3 * sin(atan2(d.y, d.x + 0.00001) * 120.0) + 0.15 * dot(d, normalize(source + 0.001)), mill);
  return vec4f(tone(p.values[0], light, turned + r * 3.0), 1.0 - smoothstep(1.0 - 1.5 * p.pixel / radius, 1.0, r));
}
