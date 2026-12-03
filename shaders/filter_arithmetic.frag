#version 450

// Post-process / two-input passes for the M3 filter DAG (design doc 5):
// arithmetic blending, inline color matrices, 1D LUTs, gamma transfer
// functions and matrix-transformed sampling.
//
// tex0 = input 0, tex1 = input 1 (when the mode needs it). Binding 1 hosts
// the shared ColorMatBuf: mode 11 (color matrix) reuses the same 4x5 row
// layout the composite path uploads; mode 14 reads a 2x3 affine (rows 0/1,
// uv = A * px + t) for the MatrixTransform DAG node.
//
// Push-constant union fields (mode in params.w):
//   10 Arithmetic  : coeffs = (k1, k2, k3, k4); misc.z = enforce clamp;
//                    misc.x = alpha multiplier
//   11 ColorMatrix : ColorMatBuf = 4x5; misc.x = alpha multiplier
//   12 LUT         : tex1 = 256x4 RGBA8 (rows R/G/B/A); misc.x = alpha mult
//   13 Gamma       : misc.y = 0 sRGB->linear, 1 linear->sRGB
//   14 Transform   : ColorMatBuf = 3x3; samples tex0 through the matrix

layout(push_constant) uniform FilterPC {
  vec4 dst_rect;
  vec4 uv0;
  vec4 uv1;
  vec4 params; // (dst_px_w, dst_px_h, unused, mode)
  vec4 coeffs; // (k1, k2, k3, k4)
  vec4 misc;   // (alpha_mult, param_a, param_b, param_c)
} pc;

layout(set = 0, binding = 0) uniform sampler2D u_tex0;
layout(set = 0, binding = 2) uniform sampler2D u_tex1;
layout(std430, set = 0, binding = 1) readonly buffer ColorMatBuf {
  vec4 m[5];
} cmat;

layout(location = 0) in vec2 v_uv0;
layout(location = 1) in vec2 v_uv1;
layout(location = 2) in vec2 v_px;
layout(location = 0) out vec4 out_color;

vec3 unpremul(vec4 p) {
  return (p.a > 1e-5) ? p.rgb / p.a : vec3(0.0);
}

float srgb_to_linear_c(float x) {
  return (x <= 0.04045) ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4);
}

float linear_to_srgb_c(float x) {
  return (x <= 0.0031308) ? x * 12.92 : 1.055 * pow(x, 1.0 / 2.4) - 0.055;
}

vec4 apply_color_matrix(vec4 s, float alpha_mult) {
  // Straight-domain 4x5 application, matching blur.frag mode 2 exactly.
  vec3 rgb = unpremul(s);
  vec4 u = vec4(rgb, s.a);
  vec4 r0 = cmat.m[0];
  vec4 r1 = vec4(cmat.m[1].yzw, cmat.m[2].x);
  vec4 r2 = vec4(cmat.m[2].zw, cmat.m[3].xy);
  vec4 r3 = vec4(cmat.m[3].w, cmat.m[4].xyz);
  float r = clamp(dot(r0, u) + cmat.m[1].x, 0.0, 1.0);
  float g = clamp(dot(r1, u) + cmat.m[2].y, 0.0, 1.0);
  float b = clamp(dot(r2, u) + cmat.m[3].z, 0.0, 1.0);
  float a = clamp(dot(r3, u) + cmat.m[4].w, 0.0, 1.0) * alpha_mult;
  return vec4(vec3(r, g, b) * a, a);
}

void main() {
  int mode = int(pc.params.w + 0.5);
  float alpha_mult = pc.misc.x;
  if (mode == 10) {
    // Arithmetic: k1 * i0 * i1 + k2 * i0 + k3 * i1 + k4, straight domain,
    // optionally clamped into [0, 1] (Skia's enforcePMColor semantics).
    vec4 s0 = texture(u_tex0, v_uv0);
    vec4 s1 = texture(u_tex1, v_uv1);
    vec3 c0 = unpremul(s0);
    vec3 c1 = unpremul(s1);
    vec3 r = pc.coeffs.x * c0 * c1 + pc.coeffs.y * c0 + pc.coeffs.z * c1 + vec3(pc.coeffs.w);
    float a = pc.coeffs.x * s0.a * s1.a + pc.coeffs.y * s0.a + pc.coeffs.z * s1.a + pc.coeffs.w;
    a = a * alpha_mult;
    if (pc.misc.z > 0.5) {
      r = clamp(r, 0.0, 1.0);
      a = clamp(a, 0.0, 1.0);
    }
    out_color = vec4(r * a, a);
    return;
  }
  if (mode == 11) {
    out_color = apply_color_matrix(texture(u_tex0, v_uv0), alpha_mult);
    return;
  }
  if (mode == 12) {
    // 1D LUT: tex1 rows 0..3 are the R/G/B/A ramps (256 entries each).
    // Sampling exact texel centres with the linear sampler behaves as nearest.
    vec4 s = texture(u_tex0, v_uv0);
    vec3 rgb = unpremul(s);
    float idx_r = (floor(clamp(rgb.r, 0.0, 1.0) * 255.0 + 0.5)) / 255.0;
    float idx_g = (floor(clamp(rgb.g, 0.0, 1.0) * 255.0 + 0.5)) / 255.0;
    float idx_b = (floor(clamp(rgb.b, 0.0, 1.0) * 255.0 + 0.5)) / 255.0;
    float idx_a = (floor(clamp(s.a, 0.0, 1.0) * 255.0 + 0.5)) / 255.0;
    float r = texture(u_tex1, vec2(idx_r, 0.125)).r;
    float g = texture(u_tex1, vec2(idx_g, 0.375)).r;
    float b = texture(u_tex1, vec2(idx_b, 0.625)).r;
    float a = texture(u_tex1, vec2(idx_a, 0.875)).r;
    a *= alpha_mult;
    out_color = vec4(vec3(r, g, b) * a, a);
    return;
  }
  if (mode == 13) {
    vec4 s = texture(u_tex0, v_uv0);
    vec3 rgb = unpremul(s);
    if (pc.misc.y < 0.5) {
      rgb = vec3(srgb_to_linear_c(rgb.r), srgb_to_linear_c(rgb.g), srgb_to_linear_c(rgb.b));
    } else {
      rgb = vec3(linear_to_srgb_c(rgb.r), linear_to_srgb_c(rgb.g), linear_to_srgb_c(rgb.b));
    }
    float a = s.a * alpha_mult;
    out_color = vec4(rgb * a, a);
    return;
  }
  // mode 14: matrix-transformed sampling (MatrixTransform DAG node).
  // ColorMatBuf rows 0/1 hold the 2x3 affine: uv = A * px + t, mapping
  // destination pixels straight into source texture uv. Affine-only: the
  // CPU decomposes or approximates perspective before pushing the matrix.
  vec2 uv = vec2(
    cmat.m[0].x * v_px.x + cmat.m[0].y * v_px.y + cmat.m[0].z,
    cmat.m[1].x * v_px.x + cmat.m[1].y * v_px.y + cmat.m[1].z
  );
  out_color = texture(u_tex0, uv) * vec4(alpha_mult, alpha_mult, alpha_mult, alpha_mult);
}
