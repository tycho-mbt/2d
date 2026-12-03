#version 450

// Fast-Path B: GPU curve tessellation (Skia Graphite's TessellationPathRenderer).
//
// One instance is one curve patch: 4 control points plus a weight/kind pair and
// the contour's anchor point. The vertex stream is a *static* template of
// (t, role) pairs, so a zoom only changes the push-constant matrix -- the buffer
// never needs re-uploading or re-tessellating on the CPU.
//
// Each triangle is (anchor, B(t_i), B(t_i+1)). Summing those signed wedges over
// every patch of a contour reproduces the contour's winding exactly, which is
// what the NonZero / EvenOdd stencil compare in `curve_stencil` consumes.

layout(push_constant) uniform PathPC {
  vec4 vp;  // (width, height, 1/width, 1/height)
  vec4 lod; // x = 1/spans for this draw, yzw unused
} pc;

layout(location = 0) in vec2 in_tpl;    // x = sample index, y = role (0 = anchor, 1 = sample)
layout(location = 1) in vec4 in_p01;    // p0.xy, p1.xy
layout(location = 2) in vec4 in_p23;    // p2.xy, p3.xy
layout(location = 3) in vec4 in_meta;   // x = weight, y = kind (0 = cubic, 1 = conic), zw = anchor

void main() {
  vec2 pos;
  if (in_tpl.y < 0.5) {
    pos = in_meta.zw;
  } else {
    // The template stores integer sample indices; the push constant maps them
    // onto [0, 1] for the span count of this draw, so one static stream serves
    // every level of detail.
    float t = clamp(in_tpl.x * pc.lod.x, 0.0, 1.0);
    float mt = 1.0 - t;
    if (in_meta.y > 0.5) {
      // Rational quadratic: weights 1, w, 1.
      float w = max(in_meta.x, 0.0);
      float a = mt * mt;
      float b = 2.0 * w * mt * t;
      float c = t * t;
      pos = (a * in_p01.xy + b * in_p01.zw + c * in_p23.xy) / max(a + b + c, 1e-9);
    } else {
      pos = mt * mt * mt * in_p01.xy
          + 3.0 * mt * mt * t * in_p01.zw
          + 3.0 * mt * t * t * in_p23.xy
          + t * t * t * in_p23.zw;
    }
  }
  vec2 ndc = pos * pc.vp.zw * 2.0 - 1.0;
  gl_Position = vec4(ndc, 0.0, 1.0);
}
