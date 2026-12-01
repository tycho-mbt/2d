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
    _ => desc
  }
}
