#version 450

// Fast-Path A: convex analytic-AA fill.
//
// The mesh carries a 1px band around the shape whose inner ring has coverage 1
// and outer ring coverage 0, so the interpolated alpha resolves the edge without
// stencil, MSAA or a coverage texture. Same push block as `path_cover`, which
// keeps the per-draw state identical no matter which path a fill takes.

layout(push_constant) uniform CoverPC {
  vec4 vp;          // (width, height, 1/width, 1/height)
  vec4 color0;      // straight RGBA
  vec4 color1;      // straight RGBA (gradient end)
  vec4 grad_pts;    // linear: (x0,y0,x1,y1), radial: (cx,cy,r,0)
  vec4 grad_params; // x=grad_type (0=solid,1=linear,2=radial), y=tile_mode
} pc;

layout(location = 0) in vec2 in_pos;
layout(location = 1) in float in_coverage;

layout(location = 0) out vec2 v_pos;
layout(location = 1) out float v_coverage;

void main() {
  vec2 ndc = in_pos * pc.vp.zw * 2.0 - 1.0;
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_pos = in_pos;
  v_coverage = in_coverage;
}
