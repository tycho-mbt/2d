#version 450

// Stencil-only pass: colour writes are disabled by the pipeline, the fragment is
// present because every backend still requires both stages.

layout(location = 0) out vec4 out_color;

void main() {
  out_color = vec4(0.0);
}
