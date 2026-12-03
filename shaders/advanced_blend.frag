#version 450

// Programmable advanced blending (M3, design doc 4.2).
//
// tex0 = source content (premultiplied), tex1 = destination snapshot
// (premultiplied). Both are unpremultiplied, run through the W3C
// Compositing-and-Blending blend function, composited source-over and written
// out premultiplied. The draw pipeline uses the Opaque (Src) blend so the
// composite result replaces the target exactly - the shader already folded
// the destination in.
//
// `params.w` carries the dense BlendMode2D index (0..28); only the 15
// programmable modes route here (12 Multiply .. 28 Luminosity).

layout(push_constant) uniform FilterPC {
  vec4 dst_rect;
  vec4 uv0;
  vec4 uv1;
  vec4 params; // (dst_px_w, dst_px_h, unused, blend_mode)
  vec4 coeffs;
  vec4 misc; // (alpha_mult, ...)
} pc;

layout(set = 0, binding = 0) uniform sampler2D u_src;
layout(set = 0, binding = 2) uniform sampler2D u_dst;

layout(location = 0) in vec2 v_uv0;
layout(location = 1) in vec2 v_uv1;
layout(location = 2) in vec2 v_px;
layout(location = 0) out vec4 out_color;

vec3 unpremul(vec4 p) {
  return (p.a > 1e-5) ? p.rgb / p.a : vec3(0.0);
}

float b_mul(float cb, float cs) { return cs * cb; }
float b_scr(float cb, float cs) { return cs + cb - cs * cb; }
float b_hard(float cb, float cs) {
  return (cs <= 0.5) ? b_mul(cb, cs * 2.0) : b_scr(cb, cs * 2.0 - 1.0);
}
float b_soft_d(float cb) {
  return (cb <= 0.25)
    ? ((16.0 * cb - 12.0) * cb + 4.0) * cb
    : sqrt(cb);
}
float b_soft(float cb, float cs) {
  if (cs <= 0.5) {
    return cb - (1.0 - 2.0 * cs) * cb * (1.0 - cb);
  }
  return cb + (2.0 * cs - 1.0) * (b_soft_d(cb) - cb);
}
float b_dodge(float cb, float cs) {
  if (cb <= 0.0) return 0.0;
  if (cs >= 1.0) return 1.0;
  return min(1.0, cb / (1.0 - cs));
}
float b_burn(float cb, float cs) {
  if (cb >= 1.0) return 1.0;
  if (cs <= 0.0) return 0.0;
  return 1.0 - min(1.0, (1.0 - cb) / cs);
}

float w_lum(vec3 c) { return 0.3 * c.r + 0.59 * c.g + 0.11 * c.b; }

vec3 w_clip(vec3 c) {
  float l = w_lum(c);
  float n = min(c.r, min(c.g, c.b));
  float x = max(c.r, max(c.g, c.b));
  if (n < 0.0) {
    return l + (c - l) * l / max(l - n, 1e-6);
  }
  if (x > 1.0) {
    return l + (c - l) * (1.0 - l) / max(x - l, 1e-6);
  }
  return c;
}

vec3 w_set_lum(vec3 c, float l) {
  return w_clip(c + (l - w_lum(c)));
}

float w_sat(vec3 c) {
  return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
}

vec3 w_set_sat(vec3 c, float s) {
  float mn = min(c.r, min(c.g, c.b));
  float mx = max(c.r, max(c.g, c.b));
  float mid = c.r + c.g + c.b - mn - mx;
  if (mx <= mn) {
    return vec3(0.0);
  }
  float mid2 = (mid - mn) * s / (mx - mn);
  float mx2 = s;
  float mn2 = 0.0;
  return vec3(
    (c.r == mx) ? mx2 : ((c.r == mn) ? mn2 : mid2),
    (c.g == mx) ? mx2 : ((c.g == mn) ? mn2 : mid2),
    (c.b == mx) ? mx2 : ((c.b == mn) ? mn2 : mid2)
  );
}

vec3 blend_color(int mode, vec3 cb, vec3 cs) {
  if (mode == 12) return cs * cb;                       // Multiply
  if (mode == 13) return cs + cb - cs * cb;             // Screen
  if (mode == 14) return min(cs, cb);                   // Darken
  if (mode == 15) return max(cs, cb);                   // Lighten
  if (mode == 17) return vec3(b_hard(cs.r, cb.r), b_hard(cs.g, cb.g), b_hard(cs.b, cb.b)); // Overlay = HardLight(Cs, Cb) per channel
  if (mode == 18) return vec3(b_dodge(cb.r, cs.r), b_dodge(cb.g, cs.g), b_dodge(cb.b, cs.b)); // ColorDodge
  if (mode == 19) return vec3(b_burn(cb.r, cs.r), b_burn(cb.g, cs.g), b_burn(cb.b, cs.b));   // ColorBurn
  if (mode == 20) return vec3(b_hard(cb.r, cs.r), b_hard(cb.g, cs.g), b_hard(cb.b, cs.b));   // HardLight
  if (mode == 21) return vec3(b_soft(cb.r, cs.r), b_soft(cb.g, cs.g), b_soft(cb.b, cs.b));   // SoftLight
  if (mode == 22) return abs(cb - cs);                  // Difference
  if (mode == 23) return cb + cs - 2.0 * cb * cs;       // Exclusion
  if (mode == 24) return cb * cs;                       // Modulate (premul-domain product)
  if (mode == 25) return w_set_lum(w_set_sat(cs, w_sat(cb)), w_lum(cb));  // Hue
  if (mode == 26) return w_set_lum(w_set_sat(cb, w_sat(cs)), w_lum(cb));  // Saturation
  if (mode == 27) return w_set_lum(cs, w_lum(cb));                        // Color
  if (mode == 28) return w_set_lum(cb, w_lum(cs));                        // Luminosity
  return cs;
}

void main() {
  int mode = int(pc.params.w + 0.5);
  vec4 sd = texture(u_src, v_uv0);
  vec4 dd = texture(u_dst, v_uv1);
  // Group alpha rides the premultiplied source.
  sd.rgb *= pc.misc.x;
  sd.a *= pc.misc.x;
  float sa = sd.a;
  float da = dd.a;
  vec3 cs = unpremul(sd);
  vec3 cb = unpremul(dd);
  vec3 b = blend_color(mode, cb, cs);
  // W3C source-over composite of the blended colour.
  float ao = sa + da * (1.0 - sa);
  vec3 co = sa * da * b + sa * (1.0 - da) * cs + (1.0 - sa) * da * cb;
  out_color = vec4(co, ao);
}
