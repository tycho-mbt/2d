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
layout(location = 8) in vec2 v_screen_pos;
layout(location = 9) in vec2 v_shape_pos;
layout(location = 10) flat in vec4 v_grad_pts;
layout(location = 11) flat in vec4 v_grad_meta;
layout(location = 12) flat in vec4 v_grad_extra;
layout(location = 13) flat in vec4 v_radii_y;
layout(location = 14) flat in vec4 v_clip;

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

vec4 evalGradient(vec2 pt) {
  int gtype = int(v_grad_meta.x + 0.5);
  if (gtype == 0) {
    return v_fill;
  }
  if (gtype == 4) {
    // ImagePattern: inv_matrix in v_grad_pts + v_grad_extra.xy, tile_x in v_grad_meta.y, tile_y in v_params.w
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
    vec2 auv = mix(v_uv_rect.xy, v_uv_rect.zw, tuv);
    vec4 tex = texture(u_color_atlas, clamp(auv, v_uv_rect.xy, v_uv_rect.zw));
    return vec4(tex.rgb * v_fill.rgb, tex.a * v_fill.a);
  }
  int tile = int(v_grad_meta.y + 0.5);
  float t = 0.0;
  if (gtype == 1) {
    vec2 a = v_grad_pts.xy;
    vec2 ab = v_grad_pts.zw - a;
    t = dot(pt - a, ab) / max(dot(ab, ab), 1e-6);
  } else if (gtype == 2) {
    float r = max(v_grad_pts.z, 1e-4);
    t = length(pt - v_grad_pts.xy) / r;
  } else {
    vec2 d = pt - v_grad_pts.xy;
    float ang = atan(d.y, d.x);
    if (ang < 0.0) ang += 6.2831853;
    float a0 = v_grad_pts.z;
    float a1 = v_grad_pts.w;
    t = (ang - a0) / max(a1 - a0, 1e-4);
  }
  t = tileParam(t, tile);
  int off = int(v_grad_meta.z + 0.5);
  int cnt = int(v_grad_meta.w + 0.5);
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

// Full per-prim shading; `main` wraps this with the inline color filter so
// every early return still goes through it.
vec4 shade() {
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
