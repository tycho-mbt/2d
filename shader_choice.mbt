// Which shader blob the device gets (ADR-005 D7).
//
// The Vulkan path embeds SPIR-V; a browser takes WGSL. Both ride the same
// `FixedArray[UInt32]` channel, so a pipeline descriptor does not need a second
// set of fields -- but the renderer does hold both forms, because the choice is
// made at runtime by whichever backend the target links.
//
// Two rules keep the failure mode honest:
//   * ask `Device::shader_language()`, never `BackendKind` directly, so a future
//     DXIL backend is a value here instead of a new branch in every renderer;
//   * an empty WGSL source leaves the descriptor alone. The js backend then
//     rejects the SPIR-V by magic number and names the stage, which is a better
//     error than a pipeline built from an empty module.

///|
fn same_spv(a : FixedArray[UInt32], b : FixedArray[UInt32]) -> Bool {
  let n = a.length()
  if n != b.length() || n == 0 {
    return false
  }
  a[0] == b[0] && a[n / 2] == b[n / 2] && a[n - 1] == b[n - 1]
}

///|
fn spv_to_dxil(spv : FixedArray[UInt32]) -> FixedArray[UInt32] {
  if same_spv(spv, spv_prim2d_vert) {
    dxil_prim2d_vert
  } else if same_spv(spv, spv_prim2d_frag) {
    dxil_prim2d_frag
  } else if same_spv(spv, spv_prim2d_bindless_frag) {
    dxil_prim2d_bindless_frag
  } else if same_spv(spv, spv_path_stencil_vert) {
    dxil_path_stencil_vert
  } else if same_spv(spv, spv_path_stencil_frag) {
    dxil_path_stencil_frag
  } else if same_spv(spv, spv_path_cover_vert) {
    dxil_path_cover_vert
  } else if same_spv(spv, spv_path_cover_frag) {
    dxil_path_cover_frag
  } else if same_spv(spv, spv_convex_aa_vert) {
    dxil_convex_aa_vert
  } else if same_spv(spv, spv_convex_aa_frag) {
    dxil_convex_aa_frag
  } else if same_spv(spv, spv_curve_stencil_vert) {
    dxil_curve_stencil_vert
  } else if same_spv(spv, spv_curve_stencil_frag) {
    dxil_curve_stencil_frag
  } else if same_spv(spv, spv_blur_vert) {
    dxil_blur_vert
  } else if same_spv(spv, spv_blur_frag) {
    dxil_blur_frag
  } else if same_spv(spv, spv_filter_pass_vert) {
    dxil_filter_pass_vert
  } else if same_spv(spv, spv_advanced_blend_frag) {
    dxil_advanced_blend_frag
  } else if same_spv(spv, spv_morphology_frag) {
    dxil_morphology_frag
  } else if same_spv(spv, spv_blur_downsample_frag) {
    dxil_blur_downsample_frag
  } else if same_spv(spv, spv_filter_arithmetic_frag) {
    dxil_filter_arithmetic_frag
  } else if same_spv(spv, spv_vertices_vert) {
    dxil_vertices_vert
  } else if same_spv(spv, spv_vertices_frag) {
    dxil_vertices_frag
  } else {
    spv
  }
}

///|
fn spv_to_msl(spv : FixedArray[UInt32]) -> FixedArray[UInt32] {
  if same_spv(spv, spv_prim2d_vert) {
    msl_prim2d_vert
  } else if same_spv(spv, spv_prim2d_frag) {
    msl_prim2d_frag
  } else if same_spv(spv, spv_prim2d_bindless_frag) {
    msl_prim2d_bindless_frag
  } else if same_spv(spv, spv_path_stencil_vert) {
    msl_path_stencil_vert
  } else if same_spv(spv, spv_path_stencil_frag) {
    msl_path_stencil_frag
  } else if same_spv(spv, spv_path_cover_vert) {
    msl_path_cover_vert
  } else if same_spv(spv, spv_path_cover_frag) {
    msl_path_cover_frag
  } else if same_spv(spv, spv_convex_aa_vert) {
    msl_convex_aa_vert
  } else if same_spv(spv, spv_convex_aa_frag) {
    msl_convex_aa_frag
  } else if same_spv(spv, spv_curve_stencil_vert) {
    msl_curve_stencil_vert
  } else if same_spv(spv, spv_curve_stencil_frag) {
    msl_curve_stencil_frag
  } else if same_spv(spv, spv_blur_vert) {
    msl_blur_vert
  } else if same_spv(spv, spv_blur_frag) {
    msl_blur_frag
  } else if same_spv(spv, spv_filter_pass_vert) {
    msl_filter_pass_vert
  } else if same_spv(spv, spv_advanced_blend_frag) {
    msl_advanced_blend_frag
  } else if same_spv(spv, spv_morphology_frag) {
    msl_morphology_frag
  } else if same_spv(spv, spv_blur_downsample_frag) {
    msl_blur_downsample_frag
  } else if same_spv(spv, spv_filter_arithmetic_frag) {
    msl_filter_arithmetic_frag
  } else if same_spv(spv, spv_vertices_vert) {
    msl_vertices_vert
  } else if same_spv(spv, spv_vertices_frag) {
    msl_vertices_frag
  } else {
    spv
  }
}

///|
fn prefer_wgsl(
  dev : @rhi.Device,
  desc : @rhi.PipelineDesc,
  vert_wgsl : String,
  frag_wgsl : String,
  layout? : @rhi.BindingLayout,
) -> @rhi.PipelineDesc {
  match dev.shader_language() {
    @rhi.ShaderLanguage::Wgsl => {
      let swapped = desc.with_wgsl(vert_wgsl, frag_wgsl)
      // `layout` only matters when the WGSL actually replaced the SPIR-V: the
      // binding numbers a SPIR-V pipeline uses are the ones its GLSL declares,
      // and `BindingLayout::legacy` already describes those.
      match layout {
        Some(l) => { ..swapped, layout: l }
        None => swapped
      }
    }
    @rhi.ShaderLanguage::Dxil =>
      { ..desc, vert: spv_to_dxil(desc.vert), frag: spv_to_dxil(desc.frag) }
    @rhi.ShaderLanguage::Msl =>
      { ..desc, vert: spv_to_msl(desc.vert), frag: spv_to_msl(desc.frag) }
    _ => desc
  }
}

///|
/// The binding numbers a shader actually declares, as the WGSL generator recorded
/// them (`tools/gen-wgsl-shaders.py`).
///
/// The backend cannot derive these: WGSL has no push constants and no combined
/// sampler, so a converted shader has *more* bindings than the GLSL it came from,
/// and where they land depends on which numbers the GLSL already occupied. Passing
/// the generator's own numbers is what makes `bind_texture`, `bind_storage` and
/// `push_constants_*` agree with the shader instead of agreeing with a formula.
fn pipeline_layout(
  texture_base : Int,
  sampler_base : Int,
  storage_base : Int,
  push : Int,
) -> @rhi.BindingLayout {
  {
    texture_base,
    sampler_base,
    storage_base,
    uniform_base: 0,
    push,
  }
}

///|
/// `prim2d`: storage 0/1 (prim + gradient buffers), atlases 2/3/4, samplers
/// 5/6/7, push block 8.
fn prim2d_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_prim2d_texture_base,
    wgsl_prim2d_sampler_base,
    wgsl_prim2d_storage_base,
    wgsl_prim2d_push_binding,
  )
}

///|
/// `path_stencil`: push constants only (binding 0), and its fragment stage has no
/// resources at all.
fn path_stencil_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_path_stencil_texture_base,
    wgsl_path_stencil_sampler_base,
    wgsl_path_stencil_storage_base,
    wgsl_path_stencil_push_binding,
  )
}

///|
fn path_cover_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_path_cover_texture_base,
    wgsl_path_cover_sampler_base,
    wgsl_path_cover_storage_base,
    wgsl_path_cover_push_binding,
  )
}

///|
/// `convex_aa`: push constants only, same shape as `path_cover`.
fn convex_aa_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_convex_aa_texture_base,
    wgsl_convex_aa_sampler_base,
    wgsl_convex_aa_storage_base,
    wgsl_convex_aa_push_binding,
  )
}

///|
/// `curve_stencil`: the vertex stage has the push block, the fragment stage has
/// no resources at all.
fn curve_stencil_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_curve_stencil_texture_base,
    wgsl_curve_stencil_sampler_base,
    wgsl_curve_stencil_storage_base,
    wgsl_curve_stencil_push_binding,
  )
}

///|
/// `blur`: one texture at 0, its sampler at 2 (the combined declaration used 0),
/// the colour-matrix storage buffer keeps 1, push block 3.
fn blur_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_blur_texture_base,
    wgsl_blur_sampler_base,
    wgsl_blur_storage_base,
    wgsl_blur_push_binding,
  )
}

///|
fn vertices_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_vertices_texture_base,
    wgsl_vertices_sampler_base,
    wgsl_vertices_storage_base,
    wgsl_vertices_push_binding,
  )
}

///|
/// M3 filter passes, all sharing `filter_pass.vert`:
///   * `advanced_blend` / `filter_arithmetic`: tex0 @0, cmat SSBO @1, tex1 @2,
///     samplers 3/4, push 5;
///   * `morphology` / `blur_downsample`: tex0 @0, sampler 2, push 3.
fn advanced_blend_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_advanced_blend_texture_base,
    wgsl_advanced_blend_sampler_base,
    wgsl_advanced_blend_storage_base,
    wgsl_advanced_blend_push_binding,
  )
}

///|
fn filter_arithmetic_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_filter_arithmetic_texture_base,
    wgsl_filter_arithmetic_sampler_base,
    wgsl_filter_arithmetic_storage_base,
    wgsl_filter_arithmetic_push_binding,
  )
}

///|
fn morphology_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_morphology_texture_base,
    wgsl_morphology_sampler_base,
    wgsl_morphology_storage_base,
    wgsl_morphology_push_binding,
  )
}

///|
fn blur_downsample_layout() -> @rhi.BindingLayout {
  pipeline_layout(
    wgsl_blur_downsample_texture_base,
    wgsl_blur_downsample_sampler_base,
    wgsl_blur_downsample_storage_base,
    wgsl_blur_downsample_push_binding,
  )
}
