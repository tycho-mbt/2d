#version 450

layout(push_constant) uniform PassPC {
  vec4 vp;          // (width, height, 1/width, 1/height)
  vec4 clip_rect;   // (x, y, w, h); w < 0 disables analytical ClipRRect
  vec4 clip_radii;  // (tl, tr, br, bl)
  vec4 pad;
} pc;

struct GradientStop {
  vec4 color; // straight RGBA
  vec4 pos;   // x = offset
};

layout(std430, set = 0, binding = 1) readonly buffer GradBuf {
  GradientStop stops[];
};

// Inline color-filter matrices, one 4x5 row-major matrix per prim slot.
// `v_grad_extra.y` carries (slot index + 1); 0 means no filter. Slot 0 is
// reserved so a zero-initialized buffer means "no filter".
layout(std430, set = 0, binding = 2) readonly buffer CFMatBuf {
  vec4 data[];
} cfmat;

layout(set = 0, binding = 3) uniform sampler2D u_glyph_atlas;
layout(set = 0, binding = 4) uniform sampler2D u_color_atlas;
layout(set = 0, binding = 5) uniform sampler2D u_msdf_atlas;

layout(location = 0) in vec2 v_local_pos;
layout(location = 1) flat in vec2 v_half_size;
layout(location = 2) flat in vec4 v_radii;
layout(location = 3) flat in vec4 v_fill;
layout(location = 4) flat in vec4 v_border;
layout(location = 5) in vec2 v_uv;
layout(location = 6) flat in vec4 v_uv_rect;
layout(location = 7) flat in vec4 v_params;
layout(location = 8) in vec4 v_screen_shape; // xy = screen, zw = shape
layout(location = 9) flat in vec4 v_grad_pts;
layout(location = 10) flat in vec4 v_grad_meta;
layout(location = 11) flat in vec4 v_grad_extra;
layout(location = 12) flat in vec4 v_radii_y;
layout(location = 13) flat in vec4 v_clip;
layout(location = 14) flat in vec4 v_grad_pts2; // M4 gp4..gp7
layout(location = 15) flat in vec4 v_grad_pts3; // M4 gp8..gp11

layout(location = 0) out vec4 out_color;

float sdRoundedBox(vec2 p, vec2 b, vec4 r) {
  vec2 rr = (p.x > 0.0) ? vec2(r.y, r.z) : vec2(r.x, r.w);
  float rad = (p.y > 0.0) ? rr.y : rr.x;
  rad = min(rad, min(b.x, b.y));
  vec2 q = abs(p) - b + vec2(rad);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
}

// Rounded box with per-corner elliptical radii. The corner ellipse is evaluated
// with a first-order distance approximation, which is accurate where it matters
// (near the edge) and reduces exactly to sdRoundedBox when rx == ry.
float sdRoundBoxElliptic(vec2 p, vec2 b, vec4 rx, vec4 ry) {
  vec2 rx2 = (p.x > 0.0) ? vec2(rx.y, rx.z) : vec2(rx.x, rx.w);
  vec2 ry2 = (p.y > 0.0) ? vec2(ry.y, ry.z) : vec2(ry.x, ry.w);
  float rxc = (p.y > 0.0) ? rx2.y : rx2.x;
  float ryc = (p.y > 0.0) ? ry2.y : ry2.x;
  vec2 r = min(vec2(rxc, ryc), b);
  vec2 c = b - r;
  vec2 ap = abs(p);
  vec2 q = ap - c;
  if (q.x <= 0.0 && q.y <= 0.0) {
    return max(ap.x - b.x, ap.y - b.y);
  }
  if (q.x <= 0.0) {
    return ap.y - b.y;
  }
  if (q.y <= 0.0) {
    return ap.x - b.x;
  }
  vec2 rr = max(r, vec2(1e-4));
  float f = length(q / rr);
  float g = length(q / (rr * rr));
  return (f - 1.0) * f / max(g, 1e-6);
}

// Per-instance rectangular clip with a 1px analytic edge.
float rectClipCov(vec2 p, vec4 c) {
  if (c.z <= 0.0 || c.w <= 0.0) {
    return 1.0;
  }
  vec2 lo = c.xy;
  vec2 hi = c.xy + c.zw;
  vec2 a = smoothstep(lo - 0.5, lo + 0.5, p);
  vec2 b = vec2(1.0) - smoothstep(hi - 0.5, hi + 0.5, p);
  return a.x * a.y * b.x * b.y;
}

float sdSegment(vec2 p, vec2 a, vec2 b) {
  vec2 pa = p - a;
  vec2 ba = b - a;
  float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
  return length(pa - ba * h);
}

float tileParam(float t, int mode) {
  if (mode == 1) {
    return fract(t);
  } else if (mode == 2) {
    float p = mod(t, 2.0);
    return (p <= 1.0) ? p : (2.0 - p);
  }
  return clamp(t, 0.0, 1.0);
}

// ---------------------- Oklab / Oklch interpolation ---------------------- //

vec3 ok_cbrt(vec3 x) {
  // Componentwise cube root, sign-preserving; GLSL `pow` is per-component.
  return sign(x) * pow(abs(x), vec3(1.0 / 3.0));
}

// linear sRGB -> Oklab (Bjorn Ottosson's reference matrices, mirrored by the
// CPU model in color_space.mbt).
vec3 linear_srgb_to_oklab(vec3 rgb) {
  vec3 lms = vec3(
    0.4122214708 * rgb.r + 0.5363325363 * rgb.g + 0.0514459929 * rgb.b,
    0.2119034982 * rgb.r + 0.6806995451 * rgb.g + 0.1073969566 * rgb.b,
    0.0883024619 * rgb.r + 0.2817188376 * rgb.g + 0.6299787005 * rgb.b
  );
  vec3 lmsp = ok_cbrt(lms);
  return vec3(
    0.2104542553 * lmsp.r + 0.7936177850 * lmsp.g - 0.0040720468 * lmsp.b,
    1.9779984951 * lmsp.r - 2.4285922050 * lmsp.g + 0.4505937099 * lmsp.b,
    0.0259040371 * lmsp.r + 0.7827717662 * lmsp.g - 0.8086757660 * lmsp.b
  );
}

vec3 oklab_to_linear_srgb(vec3 lab) {
  vec3 lmsp = vec3(
    lab.r + 0.3963377774 * lab.g + 0.2158037573 * lab.b,
    lab.r - 0.1055613458 * lab.g - 0.0638541728 * lab.b,
    lab.r - 0.0894841775 * lab.g - 1.2914855480 * lab.b
  );
  vec3 lms = lmsp * lmsp * lmsp;
  return vec3(
    4.0767416621 * lms.r - 3.3077115913 * lms.g + 0.2309699292 * lms.b,
    -1.2684380046 * lms.r + 2.6097574011 * lms.g - 0.3413193965 * lms.b,
    -0.0041960865 * lms.r - 0.7034186146 * lms.g + 1.7076147010 * lms.b
  );
}

float srgb_enc(float x) {
  return (x <= 0.0031308) ? x * 12.92 : 1.055 * pow(x, 1.0 / 2.4) - 0.055;
}

float srgb_dec(float x) {
  return (x <= 0.04045) ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4);
}

vec3 decode_srgb(vec3 c) {
  return vec3(srgb_dec(c.r), srgb_dec(c.g), srgb_dec(c.b));
}

vec3 encode_srgb(vec3 c) {
  return vec3(srgb_enc(c.r), srgb_enc(c.g), srgb_enc(c.b));
}

// Gradient stop interpolation in the per-gradient space carried by
// `v_grad_extra.x`: 0 destination/sRGB channel lerp, 1 sRGB, 2 linear sRGB,
// 3 Oklab, 4 Oklch (shortest hue arc, achromatic endpoints inherit the other
// stop's hue). Alpha always lerps linearly.
vec4 grad_mix(vec4 c0, vec4 c1, float f) {
  int space = int(v_grad_extra.x + 0.5);
  if (space <= 1) {
    return mix(c0, c1, f);
  }
  float a = mix(c0.a, c1.a, f);
  vec3 l0 = decode_srgb(c0.rgb);
  vec3 l1 = decode_srgb(c1.rgb);
  if (space == 2) {
    return vec4(encode_srgb(mix(l0, l1, f)), a);
  }
  vec3 lab0 = linear_srgb_to_oklab(l0);
  vec3 lab1 = linear_srgb_to_oklab(l1);
  if (space == 3) {
    vec3 lin = oklab_to_linear_srgb(mix(lab0, lab1, f));
    return vec4(clamp(encode_srgb(lin), 0.0, 1.0), a);
  }
  // Oklch: polar interpolation with shortest-arc hue. Chroma is the length
  // of (a, b) — using the raw `a` component here would push every negative-a
  // colour into the achromatic branch and collapse the sweep.
  float b0 = lab0.z;
  float b1 = lab1.z;
  float ch0 = sqrt(lab0.y * lab0.y + b0 * b0);
  float ch1 = sqrt(lab1.y * lab1.y + b1 * b1);
  float h0 = atan(b0, lab0.y);
  float h1 = atan(b1, lab1.y);
  if (h0 < 0.0) h0 += 6.2831853;
  if (h1 < 0.0) h1 += 6.2831853;
  float eps = 1e-5;
  float hf;
  float cf;
  if (ch0 < eps) {
    hf = h1;
    cf = ch1 * f;
  } else if (ch1 < eps) {
    hf = h0;
    cf = ch0 * (1.0 - f);
  } else {
    float dh = h1 - h0;
    if (dh > 3.14159265) dh -= 6.2831853;
    if (dh < -3.14159265) dh += 6.2831853;
    hf = h0 + dh * f;
    cf = mix(ch0, ch1, f);
  }
  float lf = mix(lab0.x, lab1.x, f);
  vec3 lab = vec3(lf, cf * cos(hf), cf * sin(hf));
  vec3 lin = oklab_to_linear_srgb(lab);
  return vec4(clamp(encode_srgb(lin), 0.0, 1.0), a);
}

// ---------------------- M4: compositing (BlendShader) ---------------------- //

vec4 to_premul(vec4 c) {
  return vec4(c.rgb * c.a, c.a);
}

// W3C separable / HSL blend functions (shared with advanced_blend.frag).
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
  if (mode == 17) return vec3(b_hard(cs.r, cb.r), b_hard(cs.g, cb.g), b_hard(cs.b, cb.b)); // Overlay = HardLight(Cs, Cb)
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

// Mirror of `BlendMode2D::blend_premul` (blend.mbt): premultiplied operands
// in, premultiplied result out. Porter-Duff / Plus / Modulate use their exact
// premultiplied equations; the 15 separable / HSL modes run the W3C
// unpremul -> blend -> source-over composite.
vec4 blend_premul_sh(int mode, vec4 src, vec4 dst) {
  float sa = src.a;
  float da = dst.a;
  if (mode == 0) return vec4(src.rgb + dst.rgb * (1.0 - sa), sa + da * (1.0 - sa)); // SrcOver
  if (mode == 1) return vec4(src.rgb, sa);                                          // Src
  if (mode == 2) return vec4(dst.rgb, da);                                          // Dst
  if (mode == 3) return vec4(dst.rgb + src.rgb * (1.0 - da), da + sa * (1.0 - da)); // DstOver
  if (mode == 4) return vec4(src.rgb * da, sa * da);                                // SrcIn
  if (mode == 5) return vec4(dst.rgb * sa, sa * da);                                // DstIn
  if (mode == 6) return vec4(src.rgb * (1.0 - da), sa * (1.0 - da));                // SrcOut
  if (mode == 7) return vec4(dst.rgb * (1.0 - sa), da * (1.0 - sa));                // DstOut
  if (mode == 8) return vec4(src.rgb * da + dst.rgb * (1.0 - sa), da);              // SrcAtop
  if (mode == 9) return vec4(dst.rgb * sa + src.rgb * (1.0 - da), sa);              // DstAtop
  if (mode == 10)
    return vec4(
      src.rgb * (1.0 - da) + dst.rgb * (1.0 - sa),
      sa * (1.0 - da) + da * (1.0 - sa)
    );                                                                              // Xor
  if (mode == 11)
    return vec4(min(src.rgb + dst.rgb, vec3(1.0)), min(sa + da, 1.0));              // Plus
  if (mode == 24) return vec4(src.rgb * dst.rgb, sa * da);                          // Modulate
  // Separable / HSL modes (12..28 minus the premul-domain Modulate).
  vec3 cs = (sa > 1e-5) ? src.rgb / sa : vec3(0.0);
  vec3 cb = (da > 1e-5) ? dst.rgb / da : vec3(0.0);
  vec3 b = blend_color(mode, cb, cs);
  float ao = sa + da * (1.0 - sa);
  vec3 co = sa * da * b + sa * (1.0 - da) * cs + (1.0 - sa) * da * cb;
  return vec4(co, ao);
}

// ---------------------- M4: procedural noise (PerlinNoise) ----------------- //

// Integer lattice hash, bit-for-bit identical to the CPU reference
// (`perlin_hash` in shader2d.mbt) so golden tests match the GPU.
uint tycho_hash(uint a, uint b, uint seed) {
  uint h = a * 374761393u + b * 668265263u + seed * 1013904223u;
  h = (h ^ (h >> 13u)) * 1274126177u;
  return h ^ (h >> 16u);
}

vec2 tycho_grad_dir(uint h) {
  int q = int(h >> 27u) & 15;
  float ang = float(q) * 0.3926991; // 2*pi / 16
  return vec2(cos(ang), sin(ang));
}

float tycho_noise2(vec2 p, uint seed) {
  int xi = int(floor(p.x));
  int yi = int(floor(p.y));
  vec2 f = p - vec2(float(xi), float(yi));
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  float n00 = dot(tycho_grad_dir(tycho_hash(uint(xi), uint(yi), seed)), f);
  float n10 = dot(tycho_grad_dir(tycho_hash(uint(xi + 1), uint(yi), seed)), f - vec2(1.0, 0.0));
  float n01 = dot(tycho_grad_dir(tycho_hash(uint(xi), uint(yi + 1), seed)), f - vec2(0.0, 1.0));
  float n11 = dot(tycho_grad_dir(tycho_hash(uint(xi + 1), uint(yi + 1), seed)), f - vec2(1.0, 1.0));
  return mix(mix(n00, n10, u.x), mix(n01, n11, u.x), u.y);
}

// One fractal-noise field; `ch` offsets the lattice so RGBA carry independent
// fields (only RGB is consumed; alpha comes from the paint colour).
float perlin_field(vec2 pt, vec4 gp, float kind_code, int ch) {
  int oct = int(gp.z + 0.5);
  int sd = int(gp.w) & 0xFFFF;
  uint su0 = uint(sd * 3129871 + ch * 11618478) & 0x7FFFFFFFu;
  vec2 p = pt * gp.xy + vec2(float(ch) * 211.0 * 0.0137, float(ch) * 137.0 * 0.0129);
  int kind = int(kind_code + 0.5);
  float sum = 0.0;
  float norm = 0.0;
  float amp = 1.0;
  for (int i = 0; i < oct; i++) {
    uint seed = su0 | (uint(i) << 24u);
    float n = tycho_noise2(p, seed);
    float v = (kind == 1) ? abs(n) : n;
    sum += v * amp;
    norm += amp;
    amp *= 0.5;
    p *= 2.0;
  }
  float raw = sum / max(norm, 1e-6);
  return (kind == 1) ? raw : raw * 0.5 + 0.5;
}

vec4 perlin_color(vec2 pt, vec4 gp, float kind_code) {
  vec3 n = vec3(
    perlin_field(pt, gp, kind_code, 0),
    perlin_field(pt, gp, kind_code, 1),
    perlin_field(pt, gp, kind_code, 2)
  );
  return vec4(n * v_fill.rgb, v_fill.a);
}

// ---------------------- M4: bicubic image sampling ------------------------- //

float cubic_w(float x, float B, float C) {
  x = abs(x);
  if (x < 1.0) {
    return ((12.0 - 9.0 * B - 6.0 * C) * x * x * x + (-18.0 + 12.0 * B + 6.0 * C) * x * x + (6.0 - 2.0 * B)) / 6.0;
  }
  if (x < 2.0) {
    return ((-B - 6.0 * C) * x * x * x + (6.0 * B + 30.0 * C) * x * x + (-12.0 * B - 48.0 * C) * x + (8.0 * B + 24.0 * C)) / 6.0;
  }
  return 0.0;
}

// One atlas sampling in normalized-image-uv space `q`.
vec4 image_atlas_sample(vec2 q) {
  vec2 auv = mix(v_uv_rect.xy, v_uv_rect.zw, q);
  return texture(u_color_atlas, clamp(auv, v_uv_rect.xy, v_uv_rect.zw));
}

// Fast 4-tap bicubic (Sigg & Hadwiger): adjacent cubic taps merge into two
// bilinear samples per axis. Tap positions that fall outside the image clamp
// to the atlas sub-rect edge.
vec4 image_cubic_sample(vec2 tuv, vec2 size, float B, float C) {
  vec2 t = tuv * size - vec2(0.5);
  vec2 fl = floor(t);
  vec2 fr = t - fl;
  float wx0 = cubic_w(fr.x + 1.0, B, C);
  float wx1 = cubic_w(fr.x, B, C);
  float wx2 = cubic_w(fr.x - 1.0, B, C);
  float wx3 = cubic_w(fr.x - 2.0, B, C);
  float wy0 = cubic_w(fr.y + 1.0, B, C);
  float wy1 = cubic_w(fr.y, B, C);
  float wy2 = cubic_w(fr.y - 1.0, B, C);
  float wy3 = cubic_w(fr.y - 2.0, B, C);
  float swx0 = wx0 + wx1;
  float swx1 = wx2 + wx3;
  float swy0 = wy0 + wy1;
  float swy1 = wy2 + wy3;
  float px0 = ((fl.x - 1.0) * wx0 + fl.x * wx1) / max(swx0, 1e-6);
  float px1 = ((fl.x + 1.0) * wx2 + (fl.x + 2.0) * wx3) / max(swx1, 1e-6);
  float py0 = ((fl.y - 1.0) * wy0 + fl.y * wy1) / max(swy0, 1e-6);
  float py1 = ((fl.y + 1.0) * wy2 + (fl.y + 2.0) * wy3) / max(swy1, 1e-6);
  vec4 s0 = image_atlas_sample(vec2(px0 + 0.5, py0 + 0.5) / size);
  vec4 s1 = image_atlas_sample(vec2(px0 + 0.5, py1 + 0.5) / size);
  vec4 s2 = image_atlas_sample(vec2(px1 + 0.5, py0 + 0.5) / size);
  vec4 s3 = image_atlas_sample(vec2(px1 + 0.5, py1 + 0.5) / size);
  float wsum = (swx0 + swx1) * (swy0 + swy1);
  vec4 acc = s0 * (swx0 * swy0) + s1 * (swx0 * swy1) + s2 * (swx1 * swy0) + s3 * (swx1 * swy1);
  return acc / max(wsum, 1e-6);
}

// ImagePattern sampling plan (grad_pts2.z): 0 linear, 1 nearest texel snap,
// 2 bicubic 4-tap. All operate in normalized image space before the atlas
// sub-rect mapping.
vec4 image_sample(vec2 tuv) {
  vec2 size = v_grad_pts2.xy;
  int code = int(v_grad_pts2.z + 0.5);
  if (code == 1) {
    vec2 q = (floor(tuv * size) + vec2(0.5)) / size;
    return image_atlas_sample(q);
  }
  if (code == 2) {
    return image_cubic_sample(tuv, size, v_grad_pts2.w, v_grad_pts3.x);
  }
  return image_atlas_sample(tuv);
}

// ---------------------- M4: gradient ramp + child shaders ------------------ //

// Stop-ramp lookup shared by every stop-based gradient kind. The interpolation
// space rides `v_grad_extra.x` (0 destination, 1 sRGB, 2 linear, 3 Oklab,
// 4 Oklch).
vec4 ramp_lookup(float t, int off, int cnt) {
  if (cnt <= 1) {
    return (cnt == 1) ? stops[off].color : v_fill;
  }
  if (t <= stops[off].pos.x) return stops[off].color;
  for (int i = 0; i < cnt - 1; i++) {
    GradientStop s0 = stops[off + i];
    GradientStop s1 = stops[off + i + 1];
    if (t <= s1.pos.x) {
      float f = (t - s0.pos.x) / max(s1.pos.x - s0.pos.x, 1e-5);
      return grad_mix(s0.color, s1.color, clamp(f, 0.0, 1.0));
    }
  }
  return stops[off + cnt - 1].color;
}

// Child-shader evaluation for the BlendShader / LocalMatrix wrappers. `gp`
// carries the child's gp0..3, `extra` its space/kind code and `[off, off+cnt)`
// its stop window. gt 0 packs a solid child's colour in gp (BlendShader only).
vec4 child_eval(int gtype, vec2 pt, vec4 gp, float extra, int tile, int off, int cnt) {
  if (gtype == 0) {
    return vec4(gp.rgb, gp.a);
  }
  if (gtype == 6) {
    return perlin_color(pt, gp, extra);
  }
  float t = 0.0;
  if (gtype == 1) {
    vec2 a = gp.xy;
    vec2 ab = gp.zw - a;
    t = dot(pt - a, ab) / max(dot(ab, ab), 1e-6);
  } else if (gtype == 2) {
    float r = max(gp.z, 1e-4);
    t = length(pt - gp.xy) / r;
  } else {
    vec2 d = pt - gp.xy;
    float ang = atan(d.y, d.x);
    if (ang < 0.0) ang += 6.2831853;
    float a0 = gp.z;
    float a1 = gp.w;
    t = (ang - a0) / max(a1 - a0, 1e-4);
  }
  t = tileParam(t, tile);
  return ramp_lookup(t, off, cnt);
}

vec4 evalGradient(vec2 pt) {
  int gtype = int(v_grad_meta.x + 0.5);
  if (gtype == 0) {
    return v_fill;
  }
  if (gtype == 4) {
    // ImagePattern: inv_matrix in v_grad_pts + v_grad_extra.xy, tile in
    // v_grad_meta.y, sampling plan in v_grad_pts2 (size/code/cubic B, C).
    vec2 puv = vec2(
      v_grad_pts.x * pt.x + v_grad_pts.y * pt.y + v_grad_pts.z,
      v_grad_pts.w * pt.x + v_grad_extra.x * pt.y + v_grad_extra.y
    );
    int packed_tile = int(v_grad_meta.y + 0.5);
    int tx_mode = packed_tile & 3;
    int ty_mode = (packed_tile >> 2) & 3;
    if ((tx_mode == 3 && (puv.x < 0.0 || puv.x > 1.0)) ||
        (ty_mode == 3 && (puv.y < 0.0 || puv.y > 1.0))) {
      return vec4(0.0);
    }
    vec2 tuv = vec2(tileParam(puv.x, tx_mode), tileParam(puv.y, ty_mode));
    vec4 tex = image_sample(tuv);
    return vec4(tex.rgb * v_fill.rgb, tex.a * v_fill.a);
  }
  int tile = int(v_grad_meta.y + 0.5);
  int off = int(v_grad_meta.z + 0.5);
  int cnt = int(v_grad_meta.w + 0.5);
  if (gtype == 5) {
    // Two-point conical. Radial mode (coincident centers) evaluates
    // t = (|p - c| - r0) / dr directly; the focal case transforms to the
    // unit canonical space (end center at (1, 0)) and solves
    // A t^2 + B t + C = 0 with A = 1 - dr'^2, rejecting roots whose
    // interpolated radius r(t) = r0' + t*dr' is negative.
    int radial = int(v_grad_pts3.x + 0.5);
    float t;
    if (radial == 1) {
      vec2 d = pt - v_grad_pts.xy;
      t = (length(d) - v_grad_pts.z) / v_grad_pts.w;
    } else {
      vec2 p = vec2(
        v_grad_pts.x * pt.x + v_grad_pts.y * pt.y + v_grad_pts.z,
        v_grad_pts2.x * pt.x + v_grad_pts2.y * pt.y + v_grad_pts2.z
      );
      float r0 = v_grad_pts.w;
      float dr = v_grad_pts2.w;
      float A = 1.0 - dr * dr;
      float B = -2.0 * (p.x + r0 * dr);
      float C = p.x * p.x + p.y * p.y - r0 * r0;
      float eps = 1e-5;
      if (abs(dr) < eps) {
        // Strip (equal radii): both roots keep r(t) = r0 >= 0, so take the
        // larger one, t = x + sqrt(r0^2 - y^2) (Skia quadSign = +1); A == 1.
        float disc = B * B - 4.0 * C;
        t = (disc < 0.0) ? -1.0 : (-B + sqrt(disc)) * 0.5;
      } else if (abs(A) < eps) {
        t = (abs(B) < eps) ? -1.0 : -C / B;
      } else {
        float disc = B * B - 4.0 * A * C;
        if (disc < 0.0) {
          t = -1.0;
        } else {
          float sq = sqrt(disc);
          float inv2a = 1.0 / (2.0 * A);
          float t0 = (-B - sq) * inv2a;
          float t1 = (-B + sq) * inv2a;
          bool v0ok = (r0 + t0 * dr) >= -eps;
          bool v1ok = (r0 + t1 * dr) >= -eps;
          if (v0ok && v1ok) {
            t = min(t0, t1);
          } else if (v0ok) {
            t = t0;
          } else if (v1ok) {
            t = t1;
          } else {
            t = -1.0;
          }
        }
      }
    }
    t = tileParam(t, tile);
    return ramp_lookup(t, off, cnt);
  }
  if (gtype == 6) {
    return perlin_color(pt, v_grad_pts, v_grad_extra.x);
  }
  if (gtype == 7) {
    // BlendShader: solid operand rides stops[off], the other child rides the
    // gp channels; its stops start at off + 1. When v_grad_pts2.w flags a
    // nested blend, the child is itself blend(inner solid, leaf): the inner
    // solid rides stops[off + 1], the leaf's stops start at off + 2, and
    // v_grad_pts3.xy carry the inner mode / solid-is-dst flags.
    int mode = int(v_grad_pts2.y + 0.5);
    int solid_is_dst = int(v_grad_pts2.z + 0.5);
    int nested = int(v_grad_pts2.w + 0.5);
    vec4 solid_c = stops[off].color;
    vec4 child_c;
    if (nested == 1) {
      int imode = int(v_grad_pts3.x + 0.5);
      int i_solid_dst = int(v_grad_pts3.y + 0.5);
      vec4 i_solid = stops[off + 1].color;
      vec4 leaf_c = child_eval(
        int(v_grad_pts2.x + 0.5),
        pt,
        v_grad_pts,
        v_grad_extra.x,
        tile,
        off + 2,
        cnt - 2
      );
      vec4 ir = (i_solid_dst == 1)
        ? blend_premul_sh(imode, to_premul(leaf_c), to_premul(i_solid))
        : blend_premul_sh(imode, to_premul(i_solid), to_premul(leaf_c));
      float iia = (ir.a > 1e-5) ? 1.0 / ir.a : 0.0;
      child_c = vec4(ir.rgb * iia, ir.a);
    } else {
      child_c = child_eval(
        int(v_grad_pts2.x + 0.5),
        pt,
        v_grad_pts,
        v_grad_extra.x,
        tile,
        off + 1,
        cnt - 1
      );
    }
    vec4 res;
    if (solid_is_dst == 1) {
      res = blend_premul_sh(mode, to_premul(child_c), to_premul(solid_c));
    } else {
      res = blend_premul_sh(mode, to_premul(solid_c), to_premul(child_c));
    }
    float ia = (res.a > 1e-5) ? 1.0 / res.a : 0.0;
    return vec4(res.rgb * ia, res.a);
  }
  if (gtype == 8) {
    // LocalMatrix: evaluate the child at inv(m) * pt.
    vec2 p2 = vec2(
      v_grad_pts.x * pt.x + v_grad_pts.y * pt.y + v_grad_pts.z,
      v_grad_pts.w * pt.x + v_grad_pts2.x * pt.y + v_grad_pts2.y
    );
    return child_eval(
      int(v_grad_pts2.z + 0.5),
      p2,
      v_grad_pts3,
      v_grad_extra.x,
      tile,
      off,
      cnt
    );
  }
  // gtype 1..3: linear / radial / sweep through the shared child evaluator.
  return child_eval(gtype, pt, v_grad_pts, v_grad_extra.x, tile, off, cnt);
}

// Apply the prim's inline color filter (straight-domain 4x5, unpremul in and
// premul out, matching blur.frag mode 2). `slot` is 1-based; 0 = none.
vec4 apply_inline_cf(vec4 c) {
  int slot = int(floor(v_grad_extra.y + 0.5));
  if (slot <= 0) {
    return c;
  }
  int base = (slot - 1) * 5;
  vec3 rgb = (c.a > 1e-5) ? c.rgb / c.a : vec3(0.0);
  vec4 u = vec4(rgb, c.a);
  vec4 r0 = cfmat.data[base + 0];
  vec4 r1 = vec4(cfmat.data[base + 1].yzw, cfmat.data[base + 2].x);
  vec4 r2 = vec4(cfmat.data[base + 2].zw, cfmat.data[base + 3].xy);
  vec4 r3 = vec4(cfmat.data[base + 3].w, cfmat.data[base + 4].xyz);
  float r = clamp(dot(r0, u) + cfmat.data[base + 1].x, 0.0, 1.0);
  float g = clamp(dot(r1, u) + cfmat.data[base + 2].y, 0.0, 1.0);
  float b = clamp(dot(r2, u) + cfmat.data[base + 3].z, 0.0, 1.0);
  float a = clamp(dot(r3, u) + cfmat.data[base + 4].w, 0.0, 1.0);
  return vec4(vec3(r, g, b) * a, a);
}

// Gamma-corrected text coverage (Skia SkMaskGamma idea). Linear coverage blended
// onto an sRGB surface makes dark ink look thin/grey and light ink look heavy.
// Dark foreground (low luma) gets a gamma < 1 that lifts mid coverage (stem
// darkening); light foreground gets gamma > 1 that converges edges, keeping
// stroke weight consistent across themes.
float text_coverage_gamma(float cov, vec3 rgb) {
  float lum = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
  float g = mix(0.9, 1.1, lum);
  return pow(cov, g);
}

// Full per-prim shading; `main` wraps this with the inline color filter so
// every early return still goes through it.
vec4 shade() {
  vec2 v_screen_pos = v_screen_shape.xy;
  vec2 v_shape_pos = v_screen_shape.zw;
#ifdef TYCHO_WGSL
  // WGSL rejects `fwidth` in non-uniform control flow, and this is a *static*
  // rule: the SDF glyph branches below switch on a per-instance value, so the
  // derivative is not reachable there at all. Taking it before the first branch
  // is the only legal placement.
  //
  // Only the WGSL build pays for the unconditional samples -- the Vulkan build
  // never sees this block. The values are the same ones the branches used to
  // compute, so both backends shade identically; `kind 6` reuses `s_glyph`
  // rather than sampling the atlas twice.
  vec2 uv_hoist = clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw);
  float s_glyph = texture(u_glyph_atlas, uv_hoist).r;
  vec3 s_msdf = texture(u_msdf_atlas, uv_hoist).rgb;
  float d_msdf = max(min(s_msdf.r, s_msdf.g), min(max(s_msdf.r, s_msdf.g), s_msdf.b));
  float w_glyph = max(fwidth(s_glyph), 0.0001);
  float w_msdf = max(fwidth(d_msdf), 0.0001);
#endif
  float clip_cov = rectClipCov(v_screen_pos, v_clip);
  if (pc.clip_rect.z > 0.0 && pc.clip_rect.w > 0.0) {
    vec2 chalf = pc.clip_rect.zw * 0.5;
    vec2 ccenter = pc.clip_rect.xy + chalf;
    float dc = sdRoundedBox(v_screen_pos - ccenter, chalf, pc.clip_radii);
    clip_cov = clip_cov * clamp(0.5 - dc, 0.0, 1.0);
    if (clip_cov <= 0.001) {
      return vec4(0.0);
    }
  }

  int kind = int(v_params.z + 0.5);
  if (kind == 5) {
    // Line capsule
    float d = sdSegment(v_shape_pos, v_radii.xy, v_radii.zw) - v_half_size.x;
    float cov = clamp(0.5 - d, 0.0, 1.0) * clip_cov;
    vec4 base = evalGradient(v_shape_pos);
    float a = base.a * cov;
    return vec4(base.rgb * a, a);
  }

  if (kind == 6) {
    // Pre-rasterized CPU coverage bitmap (R8), already antialiased.
#ifdef TYCHO_WGSL
    float ga = s_glyph;
#else
    float ga = texture(u_glyph_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw)).r;
#endif
    ga = text_coverage_gamma(ga, v_fill.rgb);
    float a = v_fill.a * ga * clip_cov;
    return vec4(v_fill.rgb * a, a);
  }

  if (kind == 7) {
    // Color glyph (CBDT emoji) from the RGBA atlas, no SDF edge.
    vec4 tex = texture(u_color_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw));
    float a = v_fill.a * tex.a * clip_cov;
    return vec4(v_fill.rgb * tex.rgb * a, a);
  }

  if (kind == 8) {
    // Signed-distance glyph: d > 0.5 is inside.
#ifdef TYCHO_WGSL
    float d = s_glyph;
    float w = w_glyph;
#else
    float d = texture(u_glyph_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw)).r;
    float w = max(fwidth(d), 0.0001);
#endif
    float a = smoothstep(0.5 - w, 0.5 + w, d) * v_fill.a * clip_cov;
    return vec4(v_fill.rgb * a, a);
  }

  if (kind == 9) {
    // MSDF glyph from the dedicated RGBA atlas; median of RGB keeps corners.
#ifdef TYCHO_WGSL
    float d = d_msdf;
    float w = w_msdf;
#else
    vec3 msd = texture(u_msdf_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw)).rgb;
    float d = max(min(msd.r, msd.g), min(max(msd.r, msd.g), msd.b));
    float w = max(fwidth(d), 0.0001);
#endif
    float a = smoothstep(0.5 - w, 0.5 + w, d) * v_fill.a * clip_cov;
    return vec4(v_fill.rgb * a, a);
  }

  float d = (kind == 4)
    ? (length(v_local_pos) - min(v_half_size.x, v_half_size.y))
    : sdRoundBoxElliptic(v_local_pos, v_half_size, v_radii, v_radii_y);

  if (kind == 1) {
    // Analytical drop shadow
    float soft = max(v_params.y, 1.0);
    float a = (1.0 - smoothstep(-soft * 0.35, soft, d)) * v_fill.a * clip_cov;
    return vec4(v_fill.rgb * a, a);
  }

  float cov = clamp(0.5 - d, 0.0, 1.0) * clip_cov;
  if (kind == 3) {
    // R8 glyph atlas tinted by v_fill
    float ga = texture(u_glyph_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw)).r;
    ga = text_coverage_gamma(ga, v_fill.rgb);
    float a = v_fill.a * ga * cov;
    return vec4(v_fill.rgb * a, a);
  }

  if (kind == 2) {
    // RGBA8 atlas/icon tinted by v_fill, SDF clipped
    vec4 tex = texture(u_color_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw));
    float a = v_fill.a * tex.a * cov;
    return vec4(v_fill.rgb * tex.rgb * a, a);
  }

  // kind == 0 or 4: filled + optional border + optional gradient
  vec4 base = evalGradient(v_shape_pos);
  int gtype_check = int(v_grad_meta.x + 0.5);
  if (gtype_check != 4 && v_uv_rect.z > v_uv_rect.x) {
    base *= texture(u_color_atlas, clamp(v_uv, v_uv_rect.xy, v_uv_rect.zw));
  }
  float bw = v_params.x;
  if (bw > 0.0) {
    if (int(v_params.w + 0.5) == 1) {
      // Stroke-only (transparent interior)
      float outer_cov = clamp(0.5 - d, 0.0, 1.0);
      float inner_cov = clamp(0.5 - (d + bw), 0.0, 1.0);
      float ring = max(outer_cov - inner_cov, 0.0) * clip_cov;
      float a = v_border.a * ring;
      return vec4(v_border.rgb * a, a);
    } else {
      float inner_cov = clamp(0.5 - (d + bw), 0.0, 1.0);
      base = mix(v_border, base, inner_cov);
    }
  }
  float a = base.a * cov;
  return vec4(base.rgb * a, a);
}

void main() {
  out_color = apply_inline_cf(shade());
}
