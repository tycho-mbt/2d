// M6 PSO warm-up and disk pipeline-cache integration.
//
// Impeller-style "zero first-frame jank": the driver still compiles SPIR-V /
// WGSL / MSL / DXIL to GPU machine code on the first `create_pipeline`, so a
// complex UI can drop tens of milliseconds on its first frame. `warmup` pre-
// creates the pipeline set a preset needs (batched by format / blend / clip /
// filter variant) at startup or on an idle frame, and the disk helpers persist
// the driver's `pipeline_cache` blob so a second cold start hits the driver
// cache and collapses warm-up to a couple of milliseconds.

///|
#derive(Eq, Debug)
pub(all) enum WarmupPreset {
  Minimal
  StandardUI
  Full
}

///|
// The 14 Porter-Duff modes the batched Tier-1 path can express in fixed-
// function blending (see `BlendMode2D::is_hardware_blended`).
fn hardware_blend_modes() -> Array[BlendMode2D] {
  [
    BlendMode2D::SrcOver,
    BlendMode2D::Src,
    BlendMode2D::Dst,
    BlendMode2D::DstOver,
    BlendMode2D::SrcIn,
    BlendMode2D::DstIn,
    BlendMode2D::SrcOut,
    BlendMode2D::DstOut,
    BlendMode2D::SrcAtop,
    BlendMode2D::DstAtop,
    BlendMode2D::Xor,
    BlendMode2D::Plus,
    BlendMode2D::Modulate,
    BlendMode2D::Clear,
  ]
}

///|
/// Pre-compile the pipelines a preset needs for `target_format`. The eager
/// RGBA8/X1 set built by `new` is always present; this fills the format-specific
/// blend / clip / filter variants so the first real frame does not compile.
/// `msaa` is accepted for API symmetry — MSAA variants are created on demand by
/// the draw sites and share the driver cache warmed here.
pub fn Renderer2D::warmup(
  self : Renderer2D,
  preset : WarmupPreset,
  target_format? : @rhi.TextureFormat = @rhi.TextureFormat::BGRA8,
  msaa? : @rhi.SampleCount = @rhi.SampleCount::X1,
) -> Unit raise @rhi.RhiError {
  let saved = self.cur_color_format
  self.cur_color_format = target_format
  let modes = match preset {
    WarmupPreset::Minimal => [BlendMode2D::SrcOver]
    _ => hardware_blend_modes()
  }
  for m in modes {
    let _ = self.prim_pipe_for(false, m)
    let _ = self.prim_pipe_for(true, m)
  }
  if preset != WarmupPreset::Minimal {
    let fi = color_format_index(target_format)
    for k = 0; k < 7; k = k + 1 {
      let _ = self.filter_pipe_for(k, fi)
    }
  }
  if preset == WarmupPreset::Full {
    // Warm the driver cache for the compute stages too; the renderer rebuilds
    // its own handles lazily, but the driver PSO cache persists across them.
    let (f, c, r) = make_compute_pipelines(self.dev)
    f.destroy()
    c.destroy()
    r.destroy()
  }
  self.cur_color_format = saved
  ignore(msaa)
}

///|
/// Persist the driver-generated pipeline cache to `path` (via tycho_io). Call
/// at shutdown; feed the bytes back through `DeviceDesc::new(pipeline_cache=...)`
/// on the next launch so the driver skips recompilation.
pub fn Renderer2D::save_pipeline_cache(self : Renderer2D, path : String) -> Bool {
  @io.write_file(path, self.dev.pipeline_cache_data())
}

///|
/// Load a previously saved pipeline cache blob. Returns empty bytes when the
/// file is absent, which `DeviceDesc` treats as "no cache".
pub fn load_pipeline_cache(path : String) -> Bytes {
  @io.read_file(path)
}