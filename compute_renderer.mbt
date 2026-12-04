// M6 Compute-Driven 2D — five-stage dispatch scheduler and presentation bridge.
//
// `RenderMode` selects between the M1-M5 raster pipeline and the compute path
// (Raster / Compute / Auto). The compute path encodes the frame on the CPU
// (`compute_scene.mbt`), then runs Flatten -> Coarse bin -> Backdrop prefix ->
// Path merge -> Fine raster as five compute dispatches over standard storage
// buffers and one RGBA8 storage image — no stencil, no MSAA, no hardware
// extensions, so it runs identically on Vulkan / DX12 / Metal / WebGPU.
//
// Cross-backend binding convention: every resource is a storage buffer bound at
// its raw GLSL binding number (contiguous from 0), which all drivers resolve
// the same way; the single storage image is bound at slot 0 on the reflected
// drivers (Vulkan/DX12/Metal) and at its raw binding on WebGPU. Parameters ride
// in storage buffers too, because the browser compute path has no push
// constants. Overflow (line soup or tile bucket) is read back after submit and
// falls the whole frame back to raster, so correctness never depends on caps.

///|
#derive(Eq, Debug, Show)
pub(all) enum RenderMode {
  Raster
  Compute
  Auto
}

///|
pub(all) struct RendererConfig {
  mode : RenderMode
  compute_path_threshold : Int
  color : ColorConfig
  warmup_pipelines : Bool
  enable_gpu_profiler : Bool
  atlas_max_pages : Int
  path_cache_mb : Int
}

///|
pub fn RendererConfig::new(
  mode? : RenderMode = RenderMode::Raster,
  compute_path_threshold? : Int = 1024,
  color? : ColorConfig = ColorConfig::new(),
  warmup_pipelines? : Bool = false,
  enable_gpu_profiler? : Bool = false,
  atlas_max_pages? : Int = 4,
  path_cache_mb? : Int = 32,
) -> RendererConfig {
  {
    mode,
    compute_path_threshold,
    color,
    warmup_pipelines,
    enable_gpu_profiler,
    atlas_max_pages,
    path_cache_mb,
  }
}

///|
const COMPUTE_TILE : Int = 16
const COMPUTE_BUCKET_CAP : Int = 512
const COMPUTE_LINE_CAP : Int = 2097152
const COMPUTE_FLATTEN_TOL : Float = 0.25
const COMPUTE_PATHS_PER_TILE : Int = 128

///|
priv struct ComputeResources {
  flatten_pipe : @rhi.Pipeline
  coarse_pipe : @rhi.Pipeline
  fine_pipe : @rhi.Pipeline
  mut scene_buf : @rhi.Buffer
  mut brush_buf : @rhi.Buffer
  mut grad_buf : @rhi.Buffer
  line_buf : @rhi.Buffer
  counter_buf : @rhi.Buffer
  mut tile_seg_buf : @rhi.Buffer
  mut tile_cursor_buf : @rhi.Buffer
  mut backdrop_path_buf : @rhi.Buffer
  mut tile_path_buf : @rhi.Buffer
  mut tile_path_count_buf : @rhi.Buffer
  mut path_bounds_buf : @rhi.Buffer
  mut overflow_buf : @rhi.Buffer
  flatten_params : @rhi.Buffer
  coarse_params : @rhi.Buffer
  fine_params : @rhi.Buffer
  mut out_tex : @rhi.Texture
  profiler : GpuProfiler?
  mut scene_cap : Int
  mut brush_cap : Int
  mut grad_cap : Int
  mut path_bounds_cap : Int
  mut out_w : Int
  mut out_h : Int
  mut n_cols : Int
  mut n_rows : Int
}

///|
fn compute_shader_words(
  dev : @rhi.Device,
  spv : FixedArray[UInt32],
  wgsl : FixedArray[UInt32],
  msl : FixedArray[UInt32],
  dxil : FixedArray[UInt32],
) -> FixedArray[UInt32] {
  match dev.shader_language() {
    @rhi.ShaderLanguage::Wgsl => wgsl
    @rhi.ShaderLanguage::Msl => msl
    @rhi.ShaderLanguage::Dxil => dxil
    _ => spv
  }
}

///|
fn make_compute_pipelines(
  dev : @rhi.Device,
) -> (@rhi.Pipeline, @rhi.Pipeline, @rhi.Pipeline) raise @rhi.RhiError {
  let f = dev.create_compute_pipeline_auto(
    compute_shader_words(dev, spv_compute_flatten_comp, wgsl_compute_flatten_comp, msl_compute_flatten_comp, dxil_compute_flatten_comp),
  )
  let c = dev.create_compute_pipeline_auto(
    compute_shader_words(dev, spv_compute_coarse_comp, wgsl_compute_coarse_comp, msl_compute_coarse_comp, dxil_compute_coarse_comp),
  )
  let r = dev.create_compute_pipeline_auto(
    compute_shader_words(dev, spv_compute_fine_comp, wgsl_compute_fine_comp, msl_compute_fine_comp, dxil_compute_fine_comp),
  )
  (f, c, r)
}

///|
fn storage_buf(dev : @rhi.Device, bytes : Int) -> @rhi.Buffer raise @rhi.RhiError {
  dev.create_buffer_with(bytes, @rhi.BufferKind::Storage, @rhi.MemoryLocation::CpuToGpu)
}

///|
// Device-local storage for GPU-written tables (line soup, tile buckets,
// backdrop, counters). Uploads stage through a transfer buffer and downloads
// copy back, so these never consume scarce host-visible VRAM.
fn storage_buf_gpu(dev : @rhi.Device, bytes : Int) -> @rhi.Buffer raise @rhi.RhiError {
  dev.create_buffer_with(bytes, @rhi.BufferKind::Storage, @rhi.MemoryLocation::GpuOnly)
}

///|
fn upload_float_array(
  buf : @rhi.Buffer,
  data : Array[Float],
) -> Unit raise @rhi.RhiError {
  if data.length() == 0 {
    return
  }
  buf.upload_floats(FixedArray::from_array(data[:]), 0, data.length())
}

///|
fn zero_u32(buf : @rhi.Buffer, count : Int) -> Unit raise @rhi.RhiError {
  if count <= 0 {
    return
  }
  buf.upload_uint32(FixedArray::make(count, (0 : UInt32)), 0, count)
}

///|
// (Re)create the compute resources for a target size and scene footprint.
// Buffers grow on demand; the storage image is rebuilt only on resize.
fn ensure_compute_resources(
  self : Renderer2D,
  scene : ComputeScene,
  w : Int,
  h : Int,
) -> ComputeResources raise @rhi.RhiError {
  let dev = self.dev
  let n_cols = (w + COMPUTE_TILE - 1) / COMPUTE_TILE
  let n_rows = (h + COMPUTE_TILE - 1) / COMPUTE_TILE
  let tile_count = n_cols * n_rows
  let scene_bytes = scene.segs.length() * 4
  let brush_bytes = scene.brushes.length() * 4
  let grad_bytes = if scene.grads.length() > 0 { scene.grads.length() * 4 } else { 4 }
  let bounds_bytes = scene.path_bounds.length() * 4
  match self.compute_res {
    Some(res) => {
      let r = res
      if scene_bytes > r.scene_cap {
        r.scene_buf.destroy()
        r.scene_cap = scene_bytes * 2
        r.scene_buf = storage_buf(dev, r.scene_cap)
      }
      if brush_bytes > r.brush_cap {
        r.brush_buf.destroy()
        r.brush_cap = brush_bytes * 2
        r.brush_buf = storage_buf(dev, r.brush_cap)
      }
      if grad_bytes > r.grad_cap {
        r.grad_buf.destroy()
        r.grad_cap = grad_bytes * 2
        r.grad_buf = storage_buf(dev, r.grad_cap)
      }
      if bounds_bytes > r.path_bounds_cap {
        r.path_bounds_buf.destroy()
        r.path_bounds_cap = bounds_bytes * 2
        r.path_bounds_buf = storage_buf(dev, r.path_bounds_cap)
      }
      if w != r.out_w || h != r.out_h {
        r.out_tex.destroy()
        r.out_tex = dev.create_storage_texture(w, h, @rhi.TextureFormat::RGBA8)
        r.tile_seg_buf.destroy()
        r.tile_cursor_buf.destroy()
        r.backdrop_path_buf.destroy()
        r.tile_path_buf.destroy()
        r.tile_path_count_buf.destroy()
        r.overflow_buf.destroy()
        r.tile_seg_buf = storage_buf(dev, tile_count * COMPUTE_BUCKET_CAP * 4)
        r.tile_cursor_buf = storage_buf(dev, tile_count * 4)
        r.backdrop_path_buf = storage_buf(dev, tile_count * COMPUTE_PATHS_PER_TILE * COMPUTE_TILE * 4)
        r.tile_path_buf = storage_buf(dev, tile_count * COMPUTE_PATHS_PER_TILE * 4)
        r.tile_path_count_buf = storage_buf(dev, tile_count * 4)
        r.overflow_buf = storage_buf(dev, (tile_count + 1) * 4)
        r.out_w = w
        r.out_h = h
        r.n_cols = n_cols
        r.n_rows = n_rows
      }
      r
    }
    None => {
      let (f, c, r) = make_compute_pipelines(dev)
      let scene_cap = if scene_bytes > 0 { scene_bytes * 2 } else { 4096 }
      let brush_cap = if brush_bytes > 0 { brush_bytes * 2 } else { 4096 }
      let grad_cap = grad_bytes * 2
      let path_bounds_cap = if bounds_bytes > 0 { bounds_bytes * 2 } else { 4096 }
      let res : ComputeResources = {
        flatten_pipe: f,
        coarse_pipe: c,
        fine_pipe: r,
        scene_buf: storage_buf(dev, scene_cap),
        brush_buf: storage_buf(dev, brush_cap),
        grad_buf: storage_buf(dev, grad_cap),
        line_buf: storage_buf(dev, COMPUTE_LINE_CAP * 32),
        counter_buf: storage_buf(dev, 8),
        tile_seg_buf: storage_buf(dev, tile_count * COMPUTE_BUCKET_CAP * 4),
        tile_cursor_buf: storage_buf(dev, tile_count * 4),
        backdrop_path_buf: storage_buf(dev, tile_count * COMPUTE_PATHS_PER_TILE * COMPUTE_TILE * 4),
        tile_path_buf: storage_buf(dev, tile_count * COMPUTE_PATHS_PER_TILE * 4),
        tile_path_count_buf: storage_buf(dev, tile_count * 4),
        path_bounds_buf: storage_buf(dev, path_bounds_cap),
        overflow_buf: storage_buf(dev, (tile_count + 1) * 4),
        flatten_params: storage_buf(dev, 16),
        coarse_params: storage_buf(dev, 96),
        fine_params: storage_buf(dev, 48),
        out_tex: dev.create_storage_texture(w, h, @rhi.TextureFormat::RGBA8),
        profiler: if self.gpu_profiler_enabled { Some(GpuProfiler::new(dev, 5)) } else { None },
        scene_cap,
        brush_cap,
        grad_cap,
        path_bounds_cap,
        out_w: w,
        out_h: h,
        n_cols,
        n_rows,
      }
      self.compute_res = Some(res)
      res
    }
  }
}

///|
// Bind a storage buffer at its raw binding number (identical on every driver).
fn bind_sb(
  cmd : @rhi.CommandBuffer,
  pipe : @rhi.Pipeline,
  binding : Int,
  buf : @rhi.Buffer,
  bytes : Int,
) -> Unit {
  cmd.bind_storage(pipe, binding, buf, 0, bytes)
}

///|
fn dispatch_compute_frame(
  self : Renderer2D,
  res : ComputeResources,
  cmd : @rhi.CommandBuffer,
  scene : ComputeScene,
  w : Int,
  h : Int,
) -> Unit raise @rhi.RhiError {
  let dev = self.dev
  let n_cols = res.n_cols
  let n_rows = res.n_rows
  let tile_count = n_cols * n_rows
  let seg_count = scene.segs.length() / 12
  let fw = Float::from_int(w)
  let fh = Float::from_int(h)
  // Upload scene tables.
  upload_float_array(res.scene_buf, scene.segs)
  upload_float_array(res.brush_buf, scene.brushes)
  upload_float_array(res.grad_buf, scene.grads)
  upload_float_array(res.path_bounds_buf, scene.path_bounds)
  // Zero the GPU-written accumulators.
  zero_u32(res.counter_buf, 2)
  zero_u32(res.tile_cursor_buf, tile_count)
  zero_u32(res.tile_path_count_buf, tile_count)
  zero_u32(res.backdrop_path_buf, tile_count * COMPUTE_PATHS_PER_TILE * COMPUTE_TILE)
  zero_u32(res.overflow_buf, tile_count + 1)
  // Flatten params: (seg_count, tol, max_lines, 0).
  res.flatten_params.upload_floats([
    Float::from_int(seg_count),
    COMPUTE_FLATTEN_TOL,
    Float::from_int(COMPUTE_LINE_CAP),
    (0.0 : Float),
  ], 0, 4)
  // Coarse params: three 32-byte slots (path bin=3 / seg bin=0 / merge=2),
  // each (mode, n_cols, n_rows, bucket_cap) + (width, height, tile_count, path_count).
  let cp : Array[Float] = []
  let modes = [3, 0, 2]
  for mi = 0; mi < 3; mi = mi + 1 {
    cp.push(Float::from_int(modes[mi]))
    cp.push(Float::from_int(n_cols))
    cp.push(Float::from_int(n_rows))
    cp.push(Float::from_int(COMPUTE_BUCKET_CAP))
    cp.push(fw)
    cp.push(fh)
    cp.push(Float::from_int(tile_count))
    cp.push(Float::from_int(scene.path_count))
  }
  res.coarse_params.upload_floats(FixedArray::from_array(cp[:]), 0, 24)
  // Fine params: (n_cols, n_rows, w, h) + (bucket_cap, path_count, 0, 0) + clear.
  res.fine_params.upload_floats([
    Float::from_int(n_cols),
    Float::from_int(n_rows),
    fw,
    fh,
    Float::from_int(COMPUTE_BUCKET_CAP),
    Float::from_int(scene.path_count),
    (0.0 : Float),
    (0.0 : Float),
    scene.clear.r,
    scene.clear.g,
    scene.clear.b,
    scene.clear.a,
  ], 0, 12)

  let prof = res.profiler
  match prof {
    Some(p) => p.reset(cmd)
    None => ()
  }
  let mut t_flatten = -1
  let mut t_pathbin = -1
  let mut t_bin = -1
  let mut t_merge = -1
  let mut t_fine = -1
  let backdrop_bytes = tile_count * COMPUTE_PATHS_PER_TILE * COMPUTE_TILE * 4
  let tile_path_bytes = tile_count * COMPUTE_PATHS_PER_TILE * 4

  // Stage 1 — flatten.
  cmd.bind_pipeline(res.flatten_pipe)
  bind_sb(cmd, res.flatten_pipe, 0, res.scene_buf, scene.segs.length() * 4)
  bind_sb(cmd, res.flatten_pipe, 1, res.line_buf, COMPUTE_LINE_CAP * 32)
  bind_sb(cmd, res.flatten_pipe, 2, res.counter_buf, 8)
  bind_sb(cmd, res.flatten_pipe, 3, res.flatten_params, 16)
  match prof {
    Some(p) => t_flatten = p.begin_pass(cmd, "ComputeFlatten")
    None => ()
  }
  cmd.dispatch((seg_count + 255) / 256, 1, 1)
  match prof {
    Some(p) => p.end_pass(cmd, t_flatten)
    None => ()
  }
  cmd.barrier()

  // Stage 2a — path bin (register paths into bbox tiles).
  cmd.bind_pipeline(res.coarse_pipe)
  bind_sb(cmd, res.coarse_pipe, 0, res.line_buf, COMPUTE_LINE_CAP * 32)
  bind_sb(cmd, res.coarse_pipe, 1, res.tile_seg_buf, tile_count * COMPUTE_BUCKET_CAP * 4)
  bind_sb(cmd, res.coarse_pipe, 2, res.tile_cursor_buf, tile_count * 4)
  bind_sb(cmd, res.coarse_pipe, 3, res.backdrop_path_buf, backdrop_bytes)
  cmd.bind_storage(res.coarse_pipe, 4, res.coarse_params, 0, 32)
  bind_sb(cmd, res.coarse_pipe, 5, res.overflow_buf, (tile_count + 1) * 4)
  bind_sb(cmd, res.coarse_pipe, 6, res.counter_buf, 8)
  bind_sb(cmd, res.coarse_pipe, 7, res.tile_path_buf, tile_path_bytes)
  bind_sb(cmd, res.coarse_pipe, 8, res.tile_path_count_buf, tile_count * 4)
  bind_sb(cmd, res.coarse_pipe, 9, res.path_bounds_buf, scene.path_bounds.length() * 4)
  match prof {
    Some(p) => t_pathbin = p.begin_pass(cmd, "ComputePathBin")
    None => ()
  }
  cmd.dispatch((scene.path_count + 255) / 256, 1, 1)
  match prof {
    Some(p) => p.end_pass(cmd, t_pathbin)
    None => ()
  }
  cmd.barrier()

  // Stage 2b — segment bin + per-path backdrop propagation.
  cmd.bind_storage(res.coarse_pipe, 4, res.coarse_params, 32, 32)
  match prof {
    Some(p) => t_bin = p.begin_pass(cmd, "ComputeCoarseBin")
    None => ()
  }
  cmd.dispatch((COMPUTE_LINE_CAP + 255) / 256, 1, 1)
  match prof {
    Some(p) => p.end_pass(cmd, t_bin)
    None => ()
  }
  cmd.barrier()

  // Stage 3 — per-tile path merge (bitonic sort by path id).
  cmd.bind_storage(res.coarse_pipe, 4, res.coarse_params, 64, 32)
  match prof {
    Some(p) => t_merge = p.begin_pass(cmd, "ComputePathMerge")
    None => ()
  }
  cmd.dispatch(tile_count, 1, 1)
  match prof {
    Some(p) => p.end_pass(cmd, t_merge)
    None => ()
  }
  cmd.barrier()

  // Stage 4 — fine raster into the storage image.
  cmd.bind_pipeline(res.fine_pipe)
  bind_sb(cmd, res.fine_pipe, 0, res.line_buf, COMPUTE_LINE_CAP * 32)
  bind_sb(cmd, res.fine_pipe, 1, res.tile_seg_buf, tile_count * COMPUTE_BUCKET_CAP * 4)
  bind_sb(cmd, res.fine_pipe, 2, res.tile_cursor_buf, tile_count * 4)
  bind_sb(cmd, res.fine_pipe, 3, res.backdrop_path_buf, backdrop_bytes)
  bind_sb(cmd, res.fine_pipe, 4, res.brush_buf, scene.brushes.length() * 4)
  bind_sb(cmd, res.fine_pipe, 5, res.grad_buf, res.grad_cap)
  bind_sb(cmd, res.fine_pipe, 6, res.fine_params, 48)
  bind_sb(cmd, res.fine_pipe, 7, res.overflow_buf, (tile_count + 1) * 4)
  bind_sb(cmd, res.fine_pipe, 8, res.tile_path_buf, tile_path_bytes)
  bind_sb(cmd, res.fine_pipe, 9, res.tile_path_count_buf, tile_count * 4)
  let img_slot = match dev.shader_language() {
    @rhi.ShaderLanguage::Wgsl => 10
    _ => 0
  }
  cmd.bind_storage_image(res.fine_pipe, img_slot, res.out_tex)
  match prof {
    Some(p) => t_fine = p.begin_pass(cmd, "ComputeFine")
    None => ()
  }
  cmd.dispatch(n_cols, n_rows, 1)
  match prof {
    Some(p) => p.end_pass(cmd, t_fine)
    None => ()
  }
  cmd.barrier()
  cmd.transition_for_sampling(res.out_tex)
}

///|
/// Attempt the compute path for an offscreen render. Returns false when the
/// list is incompatible, the target format is not RGBA8, the load op is not a
/// plain clear, or a GPU overflow forces a raster fallback — the caller then
/// runs the ordinary raster pipeline. On success the result is already in
/// `target`.
pub fn Renderer2D::try_compute_offscreen(
  self : Renderer2D,
  target : @rhi.Texture,
  dl : DisplayList,
  clear_color : Color,
  load_op : @rhi.LoadOp,
) -> Bool raise @rhi.RhiError {
  if target.format() != @rhi.TextureFormat::RGBA8 {
    return false
  }
  match load_op {
    @rhi.LoadOp::Clear => ()
    _ => return false
  }
  let w = target.width()
  let h = target.height()
  if w <= 0 || h <= 0 {
    return false
  }
  let scene = match encode_compute_scene(dl, w, h) {
    Some(s) => s
    None => return false
  }
  let res = self.ensure_compute_resources(scene, w, h)
  let cmd = self.dev.begin_commands()
  self.dispatch_compute_frame(res, cmd, scene, w, h)
  cmd.blit_texture(res.out_tex, target, @rhi.Filter::Nearest)
  self.dev.end_commands(cmd)
  self.dev.wait_idle()
  // Overflow readback: any line-soup or tile-bucket overflow invalidates the
  // compute result, so fall back to raster (which overwrites the target).
  let counters = res.counter_buf.download()
  let overflow = res.overflow_buf.download()
  let line_overflow = read_u32_le(counters, 4)
  let tile_overflow = read_u32_le(overflow, 0)
  if line_overflow > 0 || tile_overflow > 0 {
    self.last_mode_used = RenderMode::Raster
    return false
  }
  self.last_mode_used = RenderMode::Compute
  self.last_pass_timings = match res.profiler {
    Some(p) => p.resolve()
    None => []
  }
  ignore(clear_color)
  true
}

///|
fn read_u32_le(b : Bytes, off : Int) -> Int {
  if off + 4 > b.length() {
    return 0
  }
  let v = b[off].to_int() |
    (b[off + 1].to_int() << 8) |
    (b[off + 2].to_int() << 16) |
    (b[off + 3].to_int() << 24)
  v
}

///|
/// Decide whether the Auto heuristic should route `dl` to the compute path.
pub fn Renderer2D::should_use_compute(self : Renderer2D, dl : DisplayList) -> Bool {
  match self.render_mode {
    RenderMode::Raster => false
    RenderMode::Compute => true
    RenderMode::Auto =>
      compute_complex_path_count(dl) >= self.compute_threshold &&
      compute_compatible(dl, self.color_config)
  }
}

///|
/// Construct a renderer with an explicit M6 configuration. The base pipeline
/// set is always built (so raster fallback is instant); `warmup_pipelines`
/// additionally pre-compiles the StandardUI preset, and the compute pipelines
/// are created lazily on the first compute frame.
pub fn Renderer2D::new_with_config(
  dev : @rhi.Device,
  config : RendererConfig,
) -> Renderer2D raise @rhi.RhiError {
  let r = Renderer2D::new(dev)
  r.render_mode = config.mode
  r.compute_threshold = config.compute_path_threshold
  r.gpu_profiler_enabled = config.enable_gpu_profiler
  r.color_config = config.color
  if config.warmup_pipelines {
    r.warmup(WarmupPreset::StandardUI)
  }
  r
}

///|
pub fn Renderer2D::set_render_mode(self : Renderer2D, mode : RenderMode) -> Unit {
  self.render_mode = mode
}

///|
// Release the lazily-built compute resources (called from `destroy`).
fn Renderer2D::destroy_compute(self : Renderer2D) -> Unit {
  match self.compute_res {
    None => ()
    Some(r) => {
      r.flatten_pipe.destroy()
      r.coarse_pipe.destroy()
      r.fine_pipe.destroy()
      r.scene_buf.destroy()
      r.brush_buf.destroy()
      r.grad_buf.destroy()
      r.line_buf.destroy()
      r.counter_buf.destroy()
      r.tile_seg_buf.destroy()
      r.tile_cursor_buf.destroy()
      r.backdrop_path_buf.destroy()
      r.tile_path_buf.destroy()
      r.tile_path_count_buf.destroy()
      r.path_bounds_buf.destroy()
      r.overflow_buf.destroy()
      r.flatten_params.destroy()
      r.coarse_params.destroy()
      r.fine_params.destroy()
      r.out_tex.destroy()
      match r.profiler {
        Some(p) => p.destroy()
        None => ()
      }
    }
  }
  self.compute_res = None
}

///|
pub fn Renderer2D::render_mode(self : Renderer2D) -> RenderMode {
  self.render_mode
}

///|
/// The render mode actually used for the most recent frame (Auto may fall back
/// to Raster for incompatible lists or GPU overflow).
pub fn Renderer2D::last_render_mode(self : Renderer2D) -> RenderMode {
  self.last_mode_used
}

///|
/// Per-pass GPU/CPU timings captured for the most recent compute frame.
pub fn Renderer2D::last_pass_timings(self : Renderer2D) -> Array[PassTiming] {
  self.last_pass_timings
}

///|
/// Build a `RenderStatsV2` snapshot for the most recent frame.
pub fn Renderer2D::stats_v2(self : Renderer2D) -> RenderStatsV2 {
  RenderStatsV2::from_base(
    self.stats(),
    frame_index=self.frame_idx,
    render_mode_used=self.last_mode_used,
    pass_timings=self.last_pass_timings,
    path_cache_hits=self.path_cache_hits,
    path_cache_misses=self.path_cache_misses,
    rt_pool_bytes=self.rt_pool.bytes_used(),
    atlas_pages_active=self.glyph_cache.atlas.page_count(),
  )
}