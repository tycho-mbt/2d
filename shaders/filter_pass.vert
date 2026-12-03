#version 450

// Shared vertex stage for the M3 filter passes (advanced blend, morphology,
// downsample, arithmetic / post-process). One 24-float push block serves all
// of them; each fragment shader reinterprets the union fields it needs.

layout(push_constant) uniform FilterPC {
  vec4 dst_rect; // (x, y, w, h) normalized [0..1] in the destination target
  vec4 uv0;      // (u0, v0, u1, v1) source rect of input 0
  vec4 uv1;      // (u0, v0, u1, v1) source rect of input 1
  vec4 params;   // (dst_px_w, dst_px_h, unused, mode)
  vec4 coeffs;   // mode-specific: (k1, k2, k3, k4) or (src_w, src_h, ...)
  vec4 misc;     // (alpha_mult, param_a, param_b, param_c)
} pc;

layout(location = 0) out vec2 v_uv0;
layout(location = 1) out vec2 v_uv1;
layout(location = 2) out vec2 v_px;

const vec2 QUAD[6] = vec2[6](
  vec2(0.0, 0.0),
  vec2(1.0, 0.0),
  vec2(1.0, 1.0),
  vec2(0.0, 0.0),
  vec2(1.0, 1.0),
  vec2(0.0, 1.0)
);

void main() {
  vec2 c = QUAD[gl_VertexIndex];
  vec2 pos = pc.dst_rect.xy + c * pc.dst_rect.zw;
  gl_Position = vec4(pos * 2.0 - 1.0, 0.0, 1.0);
  v_uv0 = mix(pc.uv0.xy, pc.uv0.zw, c);
  v_uv1 = mix(pc.uv1.xy, pc.uv1.zw, c);
  v_px = pos * pc.params.xy;
}
