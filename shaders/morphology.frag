#version 450

// Separable morphological dilate / erode (max / min filter) for the M3 filter
// DAG. Run twice per radius set (horizontal, then vertical) exactly like the
// gaussian chain, so an r-radius rectangle becomes 2r taps total.
//
// Push-constant union fields:
//   params.w  : 0 = dilate (max), 1 = erode (min)
//   coeffs.xy : source pixel width / height (content rect)
//   misc.y    : 0 = horizontal pass, 1 = vertical pass
//   misc.z    : radius in texels (clamped to MAX_RADIUS)
//   misc.w    : tile mode (0 clamp, 1 repeat, 2 mirror, 3 decal)

layout(push_constant) uniform FilterPC {
  vec4 dst_rect;
  vec4 uv0;
  vec4 uv1;
  vec4 params; // (dst_px_w, dst_px_h, unused, mode)
  vec4 coeffs; // (src_w, src_h, ...)
  vec4 misc;   // (alpha_mult, direction, radius, tile_mode)
} pc;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(location = 0) in vec2 v_uv0;
layout(location = 1) in vec2 v_uv1;
layout(location = 2) in vec2 v_px;
layout(location = 0) out vec4 out_color;

const int MAX_RADIUS = 24;

// Map a param-space coordinate t (relative to the uv0 content rect) through
// the tile mode, then back into texture uv space.
vec2 tile_param(vec2 t, int mode) {
  if (mode == 1) {
    return fract(t);
  }
  if (mode == 2) {
    vec2 q = mod(t, 2.0);
    return mix(2.0 - q, q, vec2(lessThanEqual(q, vec2(1.0))));
  }
  return clamp(t, 0.0, 1.0);
}

void main() {
  int mode = int(pc.params.w + 0.5);
  int dir = int(pc.misc.y + 0.5);
  int radius = int(min(pc.misc.z, float(MAX_RADIUS)));
  int tile = int(pc.misc.w + 0.5);

  vec2 rect_span = pc.uv0.zw - pc.uv0.xy;
  vec2 t = (v_uv0 - pc.uv0.xy) / max(rect_span, vec2(1e-6));
  vec2 step_t = vec2(1.0) / max(pc.coeffs.xy, vec2(1.0));
  if (dir == 1) {
    step_t = vec2(0.0, step_t.y);
  } else {
    step_t = vec2(step_t.x, 0.0);
  }

  vec4 acc = (mode == 0) ? vec4(-1e6) : vec4(1e6);
  for (int i = -radius; i <= radius; i++) {
    vec2 ti = t + step_t * float(i);
    if (tile == 3 && (ti.x < 0.0 || ti.x > 1.0 || ti.y < 0.0 || ti.y > 1.0)) {
      // Decal: outside the source the sample is fully transparent. For max
      // blending transparent pixels cannot beat real content, and for min
      // they must not drag the result down, so skip them.
      continue;
    }
    vec2 tuv = mix(pc.uv0.xy, pc.uv0.zw, tile_param(ti, tile));
    vec4 s = texture(u_tex, tuv);
    acc = (mode == 0) ? max(acc, s) : min(acc, s);
  }
  if (radius < 0) {
    acc = vec4(0.0);
  }
  out_color = acc;
}
