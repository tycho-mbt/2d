#version 450

// Tent downsample for the large-sigma blur chain (M3, design doc 5):
// one bilinear-quadruple pass replaces the old 4-tap box, keeping the gaussian
// pyramid free of box-filter banding before the separable 9-tap stage. Tile
// modes are honoured at the content-rect boundary so Repeat / Mirror sources
// stay seamless, and Decal fades to transparent.
//
// Push-constant union fields:
//   params.w  : 8 (tent downsample)
//   coeffs.xy : source pixel width / height (content rect)
//   misc.y    : tile mode

layout(push_constant) uniform FilterPC {
  vec4 dst_rect;
  vec4 uv0;
  vec4 uv1;
  vec4 params; // (dst_px_w, dst_px_h, unused, mode)
  vec4 coeffs; // (src_w, src_h, ...)
  vec4 misc;   // (alpha_mult, tile_mode, ...)
} pc;

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(location = 0) in vec2 v_uv0;
layout(location = 1) in vec2 v_uv1;
layout(location = 2) in vec2 v_px;
layout(location = 0) out vec4 out_color;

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
  int tile = int(pc.misc.y + 0.5);
  vec2 rect_span = pc.uv0.zw - pc.uv0.xy;
  vec2 t = (v_uv0 - pc.uv0.xy) / max(rect_span, vec2(1e-6));
  // Half-texel offsets in param space: a bilinear tap halfway between four
  // source texels is exactly a tent (1-2-1) filter.
  vec2 half_texel = 0.5 / max(pc.coeffs.xy, vec2(1.0));
  vec4 acc = vec4(0.0);
  acc += texture(u_tex, mix(pc.uv0.xy, pc.uv0.zw, tile_param(t + vec2(-half_texel.x, -half_texel.y), tile)));
  acc += texture(u_tex, mix(pc.uv0.xy, pc.uv0.zw, tile_param(t + vec2( half_texel.x, -half_texel.y), tile)));
  acc += texture(u_tex, mix(pc.uv0.xy, pc.uv0.zw, tile_param(t + vec2(-half_texel.x,  half_texel.y), tile)));
  acc += texture(u_tex, mix(pc.uv0.xy, pc.uv0.zw, tile_param(t + vec2( half_texel.x,  half_texel.y), tile)));
  out_color = acc * 0.25;
}
