struct View { angle: f32, aspect: f32, pad: vec2f }
@group(0) @binding(0) var<uniform> view: View;

struct Out {
  @builtin(position) pos: vec4f,
  @location(0) color: vec3f,
}

@vertex
fn vs(@builtin(vertex_index) i: u32) -> Out {
  var corners = array<vec2f, 6>(
    vec2f(-1.0, -1.0), vec2f(1.0, -1.0), vec2f(-1.0, 1.0),
    vec2f(1.0, -1.0), vec2f(1.0, 1.0), vec2f(-1.0, 1.0),
  );
  let face = i / 6u;
  let side = f32(face % 2u) * 2.0 - 1.0;
  let c = corners[i % 6u];
  var p = vec3f(c, side);
  if (face / 2u == 1u) { p = vec3f(side, c); }
  if (face / 2u == 2u) { p = vec3f(c.y, side, c.x); }
  let s = sin(view.angle);
  let k = cos(view.angle);
  p = vec3f(k * p.x + s * p.z, p.y, k * p.z - s * p.x);
  // Look down a little, from 6 units away.
  p = vec3f(p.x, 0.9 * p.y - 0.43 * p.z, 0.43 * p.y + 0.9 * p.z);
  let z = 6.0 - p.z;
  var out: Out;
  out.pos = vec4f(p.x * 2.2 / max(view.aspect, 1.0), p.y * 2.2 * min(view.aspect, 1.0), (z - 3.0) * 1.5, z);
  out.color = array<vec3f, 3>(vec3f(0.19, 0.33, 0.79), vec3f(0.03, 0.47, 0.40), vec3f(0.93, 0.65, 0.20))[face / 2u];
  return out;
}

@fragment
fn fs(in: Out) -> @location(0) vec4f { return vec4f(in.color, 1.0); }
