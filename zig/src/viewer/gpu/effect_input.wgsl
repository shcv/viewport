// What an app's effect can use. An effect is a function that gives the color of
// a pixel, with the opacity separate from the color:
//
//     fn effect(p: Pixel) -> vec4f { return vec4f(p.at / p.size, 0.0, 1.0); }
//
// Lengths are in layout units, from the top left of the element.
struct Pixel {
  at: vec2f,
  size: vec2f,
  // What it would be without the effect.
  color: vec4f,
  // How far inside the box, with its corners. Zero is the edge.
  edge: f32,
  // Far away if there is none.
  pointer: vec2f,
  // In seconds. It stands still for people who prefer less motion.
  time: f32,
  // From 0 to 1, over a moment.
  hover: f32,
  press: f32,
  // The size of a pixel, for smooth edges.
  pixel: f32,
  // The element's own numbers.
  values: array<f32, 8>,
}

fn vp_random(cell: vec2f) -> f32 {
  // Whole numbers, so that every device gets the same.
  let c = vec2u(vec2i(floor(cell)));
  var h = c.x * 0x9e3779b9u + c.y * 0x85ebca6bu;
  h = (h ^ (h >> 15u)) * 0x2c1b3c6du;
  h = (h ^ (h >> 12u)) * 0x297a2d39u;
  return f32((h ^ (h >> 15u)) >> 8u) / 16777216.0;
}

// Smooth and random, from 0 to 1. It changes over a distance of about 1.
fn vp_noise(at: vec2f) -> f32 {
  let i = floor(at);
  let f = fract(at);
  let u = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(vp_random(i), vp_random(i + vec2f(1.0, 0.0)), u.x),
    mix(vp_random(i + vec2f(0.0, 1.0)), vp_random(i + vec2f(1.0, 1.0)), u.x),
    u.y,
  );
}
