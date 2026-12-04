// GPU Renderer2D over laplaceliu/tycho RHI (AOT pipelines, Tier-1 SDF/Atlas batching,
// Tier-2 Stencil-then-Cover + Stroker, Tier-3 SaveLayer / BackdropFilter Gaussian Blur).

// Prim instance: 48 legacy floats + 8 M4 gradient-extension floats (gp4..gp11,
// see `shader2d.mbt` for the per-kind packing).
const PRIM_FLOATS : Int = 56
const PRIM_BYTES : Int = 224
const STOP_FLOATS : Int = 8
const STOP_BYTES : Int = 32
const PATH_VERT_FLOATS : Int = 2
const PATH_VERT_BYTES : Int = 8

// Runtime-effect UBO ring: per frame slot size (uniform blocks <= 1024 B).
const RUNTIME_UBO_SLOT : Int = 16384

// Fast-Path A vertex: pos (2) + coverage (1) + prim slot (1) = 16 B, the layout
// `convex_aa.vert` reads (the prim slot is spare until paths share a prim batch).
const AA_VERT_FLOATS : Int = 4
const AA_VERT_BYTES : Int = 16

// Fast-Path B instance: p0.xy p1.xy / p2.xy p3.xy / weight kind anchor.xy.
const FILL_PATCH_FLOATS : Int = 12
const FILL_PATCH_BYTES : Int = 48
const MAX_FILL_PATCHES : Int = 4096

// Custom vertex mesh: position (2f) + color (4f) + uv (2f).
const VERT_FLOATS : Int = 8
const VERT_BYTES : Int = 32
const MAX_VERTS_PER_FRAME : Int = 16384
const MAX_INDICES_PER_FRAME : Int = 32768

///|
priv struct RenderSaveState {
  transform : Matrix3
  scissor : Rect
  clip_rrect : RRect?
  has_stencil_clip : Bool
  is_layer : Bool
  layer_paint : Paint
  // Screen-space pixel rect backing the layer render target (logical size,
  // not the 64px-bucketed texture size). Empty when the layer has no content.
  layer_rect : Rect
  layer_empty : Bool
  outer_tex : @rhi.Texture?
  outer_ds : @rhi.Texture?
  outer_w : Int
  outer_h : Int
}

///|
priv struct CachedColorGlyph {
  font_id : Int
  cp : Int
  q4 : Int
  uv0 : Float
  uv1 : Float
  uv2 : Float
  uv3 : Float
  width : Int
  height : Int
  bearing_x : Int
  bearing_y : Int
  ppem : Int
  // Page of the color atlas hosting the glyph bitmap (multi-slot routing).
  page : Int
  loc : AtlasLocator?
  mut last_frame : Int
}

///|
// A CPU-rasterized coverage bitmap cached in the shared R8 atlas. UVs are
// invalidated when the atlas generation changes (compaction/reset).
priv struct CachedCoverage {
  aq : Int
  bq : Int
  cq : Int
  dq : Int
  txq : Int
  tyq : Int
  rule : Int
  u0 : Float
  v0 : Float
  u1 : Float
  v1 : Float
  x : Int
  y : Int
  w : Int
  h : Int
  tex_id : Int
  // Plot locator into the hosting atlas (coverage atlas when tex_id >= 0,
  // glyph atlas otherwise); validated per use so plot eviction costs one
  // re-rasterization instead of a full reset.
  loc : AtlasLocator?
  mut last_frame : Int
}

// One cached tessellation of a path for a specific (quantized) transform and
// paint variant. `wq == -1` means fill; otherwise it is the stroke width in
// 1/16 px, paired with cap/join/miter codes.
priv struct CachedPathMesh {
  aq : Int
  bq : Int
  cq : Int
  dq : Int
  wq : Int
  cap : Int
  join : Int
  mq : Int
  verts : Array[Float]
  // Triangle indices; empty for the plain fan/stroke streams, which are drawn
  // as non-indexed triangle lists.
  idx : Array[Int]
  bounds : Rect
  mut last_frame : Int
}

///|
// A large image promoted out of the shared atlas into its own mipmapped
// texture. `tex_id` is its slot in the bindless heap; a non-negative tex_id is
// forwarded to the fragment shader so it samples the dedicated texture (and its
// mip chain) instead of the atlas.
priv struct ImageTexEntry {
  tex : @rhi.Texture
  tex_id : Int
  width : Int
  height : Int
}

///|
// A deferred AA path waiting to be drawn into a shared MSAA pass. Only
// non-overlapping SrcOver paths with no filter and no stencil clip are batched,
// so combining them is pixel-equivalent to drawing each on its own.
priv struct PendingPath {
  path : Path
  paint : Paint
  transform : Matrix3
}

///|
// Per-frame rendering statistics. `draw_calls` counts Tier-1 instanced draws
// (each may contain many prims), `path_passes` counts shared MSAA path passes,
// and `upload_bytes` counts per-frame geometry uploads (prim + path vertices).
pub(all) struct RenderStats {
  draw_calls : Int
  path_passes : Int
  prims : Int
  upload_bytes : Int
  glyph_entries : Int
  image_entries : Int
  atlas_resets : Int
  atlas_overflows : Int
  coverage_draws : Int
  coverage_entries : Int
  sdf_glyphs : Int
  msdf_glyphs : Int
  // M4 plot-LRU atlas counters: granular plot evictions (the healthy path)
  // and full-page resets (the oversize fallback; 0 in steady state).
  plot_evictions : Int
  atlas_full_resets : Int
  // Entity-pass graph counters for the last frame: how many render passes the
  // DisplayList compiled to, how many `save_layer`s were eliminated, how many
  // sub-trees were dropped by an empty clip, and how many entities the
  // painter's-order scheduler moved into an earlier batch.
  pass_nodes : Int
  entities : Int
  elided_layers : Int
  culled_passes : Int
  reordered_entities : Int
}

///|
pub struct Renderer2D {
  priv dev : @rhi.Device
  priv sampler : @rhi.Sampler
  priv glyph_cache : GlyphCache
  priv color_atlas : DynamicAtlas
  priv rt_pool : RenderTargetPool
  priv uploaded_images : Map[Int, (Float, Float, Float, Float)]
  priv uploaded_image_locs : Map[Int, AtlasLocator]
  priv image_tex : Map[Int, ImageTexEntry]
  priv mip_sampler : @rhi.Sampler
  priv msaa_supported : Bool
  // AOT pipelines (depth_format = Depth24Stencil8 for main / layer passes)
  priv prim_pipe : @rhi.Pipeline
  priv prim_clip_pipe : @rhi.Pipeline
  priv bindless_heap : @rhi.BindlessHeap?
  priv prim_bindless_pipe : @rhi.Pipeline?
  priv prim_bindless_clip_pipe : @rhi.Pipeline?
  priv stencil_nz_pipe : @rhi.Pipeline
  priv stencil_eo_pipe : @rhi.Pipeline
  priv stencil_clip_pipe : @rhi.Pipeline
  priv stencil_clear_clip_pipe : @rhi.Pipeline
  priv st_test_clip : @rhi.StencilState
  // Lazily-created Tier-1 pipelines for non-SrcOver blend modes, indexed by
  // (blend_index * 4 + variant), where variant encodes clip/bindless.
  priv blend_prims : Array[@rhi.Pipeline?]
  priv mut cur_blend : BlendMode2D
  // Color format of the active target. Offscreen passes are RGBA8; direct
  // swapchain passes may be BGRA8/sRGB, so prim pipelines are cached per format.
  priv mut cur_color_format : @rhi.TextureFormat
  priv path_cover_pipe : @rhi.Pipeline
  priv path_cover_clip_pipe : @rhi.Pipeline
  priv stroke_pipe : @rhi.Pipeline
  priv stroke_clip_pipe : @rhi.Pipeline
  // Fast-Path A: analytic feather ring, no stencil, no MSAA requirement.
  priv convex_aa_pipe : @rhi.Pipeline
  priv convex_aa_msaa_pipe : @rhi.Pipeline?
  // Fast-Path B: GPU curve patches written into the stencil, then the ordinary
  // cover pass (which already zeroes the stencil on pass).
  priv curve_stencil_nz_pipe : @rhi.Pipeline
  priv curve_stencil_eo_pipe : @rhi.Pipeline
  priv curve_stencil_nz_msaa_pipe : @rhi.Pipeline?
  priv curve_stencil_eo_msaa_pipe : @rhi.Pipeline?
  priv stencil_nz_msaa_pipe : @rhi.Pipeline?
  priv stencil_eo_msaa_pipe : @rhi.Pipeline?
  priv path_cover_msaa_pipe : @rhi.Pipeline?
  priv stroke_msaa_pipe : @rhi.Pipeline?
  priv composite_ds_pipe : @rhi.Pipeline
  priv composite_ds_dstin_pipe : @rhi.Pipeline
  priv composite_ds_srcin_pipe : @rhi.Pipeline
  priv composite_ds_mul_pipe : @rhi.Pipeline
  // Depth-free blur pipeline
  priv blur_pipe : @rhi.Pipeline
  // M3 filter machinery. The five filter pipelines are created lazily per
  // color format through `filter_pipe_for` (kind ids 0..6, see there); the
  // eager RGBA8 builds live in `filter_pipes` under their own keys like any
  // other variant.
  priv filter_pipes : Map[Int, @rhi.Pipeline]
  // M4 runtime effects: pipeline cache keyed by
  // (effect_id, blend, format, stencil-clip) and a double-slotted UBO ring
  // (uniform blocks are <= 1024 B; 16 KiB per frame slot).
  priv runtime_pipes : Map[UInt64, @rhi.Pipeline]
  priv runtime_child_tex : Map[Int, @rhi.Texture]
  priv runtime_ubo : @rhi.Buffer
  priv mut runtime_ubo_cursor : Int
  // Inline color-filter matrices: one 4x5 row-major matrix per slot, 80 B
  // each, two frame slots. Prim instances reference a slot via `extra1`.
  priv cfmat_ssbo : @rhi.Buffer
  priv mut cf_slot_cursor : Int
  priv cf_slot_map : Map[String, Int]
  // 256x4 RGBA8 LUT textures for ColorFilter::Table, keyed by payload hash.
  priv lut_cache : Map[Int, @rhi.Texture]
  // Working-space configuration (working space / offscreen format / linear
  // blending); defaults to plain sRGB. See `paint.mbt::ColorConfig`.
  priv mut color_config : ColorConfig
  priv mut present_sc_pipe : @rhi.Pipeline?
  priv mut present_sc_fmt : @rhi.TextureFormat?
  priv mut present_sc_depth_fmt : @rhi.TextureFormat?
  // Premultiplied variant used when the present pass loads (R-2D1 overlay).
  priv mut present_sc_blend_pipe : @rhi.Pipeline?
  priv mut present_sc_blend_fmt : @rhi.TextureFormat?
  priv mut present_sc_blend_depth_fmt : @rhi.TextureFormat?
  // Double-buffered dynamic buffers
  priv max_prims : Int
  priv max_stops : Int
  priv max_path_verts : Int
  priv prim_ssbo : @rhi.Buffer
  priv overflow_prim_ssbos : Array[@rhi.Buffer]
  priv overflow_last_used : Array[Int]
  priv mut active_prim_ssbo : @rhi.Buffer
  priv mut active_prim_slot_base : Int
  priv mut active_prim_chunk : Int
  priv grad_ssbo : @rhi.Buffer
  priv color_mat_ssbo : @rhi.Buffer
  priv path_vbuf : @rhi.Buffer
  // Analytic-AA vertices (16 B stride) and curve-patch instances (48 B stride).
  priv aa_vbuf : @rhi.Buffer
  priv aa_ibuf : @rhi.Buffer
  priv curve_tpl_vbuf : @rhi.Buffer
  priv curve_inst_vbuf : @rhi.Buffer
  priv aa_scratch : FixedArray[Float]
  priv aa_index_scratch : FixedArray[UInt32]
  priv patch_scratch : FixedArray[Float]
  priv mut aa_cursor : Int
  priv mut aa_index_cursor : Int
  priv mut patch_cursor : Int
  priv prim_scratch : FixedArray[Float]
  // CPU staging for one prim batch; uploaded in a single call at flush time.
  priv prim_batch_scratch : FixedArray[Float]
  priv stop_scratch : FixedArray[Float]
  priv path_scratch : FixedArray[Float]
  priv vert_pipes : Array[@rhi.Pipeline?]
  priv vert_vbuf : @rhi.Buffer
  priv vert_ibuf : @rhi.Buffer
  priv vert_scratch : FixedArray[Float]
  priv vert_index_scratch : FixedArray[UInt32]
  priv mut vert_cursor : Int
  priv mut vert_index_cursor : Int
  priv path_cache : Map[Int, Array[CachedPathMesh]]
  priv mut path_cache_count : Int
  priv coverage_cache : Map[Int, Array[CachedCoverage]]
  priv mut coverage_count : Int
  priv mut coverage_generation : Int
  priv mut coverage_draws : Int
  priv color_glyphs : Map[Int, Array[CachedColorGlyph]]
  priv mut color_glyph_count : Int
  priv mut color_atlas_gen : Int
  priv coverage_atlas : DynamicAtlas
  priv coverage_tex_id : Int
  priv mut coverage_atlas_generation : Int
  // Active atlas pages for the current prim batch. Multi-page atlases flush
  // the batch and rebind page textures when a prim references another page
  // (multi-slot routing); single-page atlases always stay on page 0.
  priv mut cur_glyph_page : Int
  priv mut cur_color_page : Int
  priv mut cur_msdf_page : Int
  // Command buffer of the frame in progress; atlas maintenance called from
  // shader-resolution paths flushes batches through it.
  priv mut frame_cmd : @rhi.CommandBuffer?
  priv mut coverage_enabled : Bool
  // Host-provided PNG decoder for CBDT colour glyphs. Configured per renderer
  // instead of through a process-global hook, so two renderers cannot fight
  // over the decoder and unmounting one cannot break the other.
  priv mut png_decoder : ((Bytes) -> DecodedImage?)?
  priv path_batch : Array[PendingPath]
  priv mut path_batch_bounds : Rect?
  priv mut path_batch_count : Int
  priv mut frame_idx : Int
  priv mut active_slot : Int
  priv mut active_rt_slot : Int
  // Per-frame active batch cursors
  priv mut prim_cursor : Int
  priv mut prim_batch_start : Int
  priv mut prim_draw_count : Int
  priv mut prim_total : Int
  priv mut upload_bytes : Int
  priv mut stop_cursor : Int
  priv mut path_cursor : Int
  // Active traversal state
  priv mut cur_transform : Matrix3
  priv mut cur_scissor : Rect
  priv mut cur_clip_rrect : RRect?
  priv mut has_stencil_clip : Bool
  priv mut active_tex : @rhi.Texture?
  priv mut active_ds : @rhi.Texture?
  priv mut active_w : Int
  priv mut active_h : Int
  priv state_stack : Array[RenderSaveState]
  // Entity-pass graph counters from the most recent frame.
  priv mut graph_passes : Int
  priv mut graph_entities : Int
  priv mut graph_elided : Int
  priv mut graph_culled : Int
  priv mut graph_reordered : Int
  // M6 compute-driven path: render mode selection, lazily-built compute
  // resources, and the profiling / cache counters surfaced by RenderStatsV2.
  priv mut render_mode : RenderMode
  priv mut compute_threshold : Int
  priv mut gpu_profiler_enabled : Bool
  priv mut compute_res : ComputeResources?
  priv mut last_mode_used : RenderMode
  priv mut last_pass_timings : Array[PassTiming]
  priv mut path_cache_hits : Int
  priv mut path_cache_misses : Int
}

///|
fn make_rhi_stencil_pipeline(
  dev : @rhi.Device,
  vert : FixedArray[UInt32],
  frag : FixedArray[UInt32],
  stencil : @rhi.StencilState,
  color_write : Bool,
  blend_mode : @rhi.BlendMode,
  samples? : @rhi.SampleCount = @rhi.SampleCount::X1,
  bindless_heap? : @rhi.BindlessHeap,
  color_format? : @rhi.TextureFormat = @rhi.TextureFormat::RGBA8,
  blend_state? : @rhi.BlendState,
  wgsl_vert? : String = "",
  wgsl_frag? : String = "",
  layout? : @rhi.BindingLayout,
) -> @rhi.Pipeline raise @rhi.RhiError {
  let desc = @rhi.PipelineDesc::from_spirv(
    vert,
    frag,
    blend_mode=blend_mode,
    blend_state?=blend_state,
    color_write~,
    cull_mode=@rhi.CullMode::None,
    samples~,
    color_format=color_format,
    depth_format=@rhi.TextureFormat::Depth24Stencil8,
    stencil=stencil,
    bindless_heap?=heap_id(bindless_heap),
  )
  // The stencil variants (test / invert / clear) all reuse one shader pair, so the
  // WGSL choice is handed down from the caller rather than repeated per variant.
  dev.create_graphics_pipeline(
    prefer_wgsl(dev, desc, wgsl_vert, wgsl_frag, layout?=layout),
  )
}

///|
// Curve-patch stencil pipeline: two vertex streams (the static template and the
// per-patch instances) and no colour writes, so the pass only moves stencil.
fn make_curve_stencil_pipeline(
  dev : @rhi.Device,
  stencil : @rhi.StencilState,
  samples : @rhi.SampleCount,
  tpl : @rhi.VertexBufferLayout,
  inst : @rhi.VertexBufferLayout,
) -> @rhi.Pipeline raise @rhi.RhiError {
  dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
      @rhi.PipelineDesc::from_spirv(
        spv_curve_stencil_vert,
        spv_curve_stencil_frag,
        color_write=false,
        blend_mode=@rhi.BlendMode::Opaque,
        cull_mode=@rhi.CullMode::None,
        samples~,
        color_format=@rhi.TextureFormat::RGBA8,
        depth_format=@rhi.TextureFormat::Depth24Stencil8,
        stencil~,
        vertex_layouts=[tpl, inst],
      ),
      wgsl_curve_stencil_vert,
      wgsl_curve_stencil_frag,
      layout=curve_stencil_layout(),
    ),
  )
}

///|
///|
/// Install the PNG decoder used for CBDT colour glyphs (emoji fonts). The
/// decoder lives on the renderer, so separate renderers can decode differently
/// and disposing one cannot break another.
pub fn Renderer2D::set_png_decoder(
  self : Renderer2D,
  decoder : (Bytes) -> DecodedImage?,
) -> Unit {
  self.png_decoder = Some(decoder)
}

///|
pub fn Renderer2D::new(
  dev : @rhi.Device,
  max_prims_per_frame? : Int = 8192,
  max_stops_per_frame? : Int = 4096,
  max_path_verts_per_frame? : Int = 65536,
) -> Renderer2D raise @rhi.RhiError {
  let sampler = dev.create_sampler_desc(
    @rhi.SamplerDesc::new(
      mag=@rhi.Filter::Linear,
      min=@rhi.Filter::Linear,
      address=@rhi.AddressMode::ClampToEdge,
    ),
  )
  let mip_sampler = dev.create_sampler_desc(
    @rhi.SamplerDesc::new(
      mag=@rhi.Filter::Linear,
      min=@rhi.Filter::Linear,
      mipmap=@rhi.Filter::Linear,
      address=@rhi.AddressMode::ClampToEdge,
    ),
  )
  let glyph_cache = GlyphCache::new(dev)
  let color_atlas = DynamicAtlas::new(
    dev,
    2048,
    2048,
    @rhi.TextureFormat::RGBA8,
  )
  // Dedicated R8 atlas for CPU coverage bitmaps, so large path coverage does
  // not evict glyphs. Sampled through the bindless heap when available;
  // otherwise coverage falls back to the glyph atlas.
  let coverage_atlas = DynamicAtlas::new(
    dev,
    2048,
    2048,
    @rhi.TextureFormat::R8,
  )
  let rt_pool = RenderTargetPool::new(dev)

  let prim_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_prim2d_vert,
            spv_prim2d_frag,
            blend_mode=@rhi.BlendMode::Premultiplied,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_prim2d_vert,
      wgsl_prim2d_frag,
      layout=prim2d_layout(),
    ),
  )
  let st_test_clip = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(compare_op=@rhi.CompareOp::Equal),
    back=@rhi.StencilFaceState::new(compare_op=@rhi.CompareOp::Equal),
    compare_mask=(0x80 : UInt32),
    write_mask=(0 : UInt32),
    reference=(128 : UInt32),
  )
  let prim_clip_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_prim2d_vert,
    spv_prim2d_frag,
    st_test_clip,
    true,
    @rhi.BlendMode::Premultiplied,
    wgsl_vert=wgsl_prim2d_vert,
    wgsl_frag=wgsl_prim2d_frag,
    layout=prim2d_layout(),
  )

  let st_nz = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::IncrementAndWrap,
      compare_op=@rhi.CompareOp::Always,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::DecrementAndWrap,
      compare_op=@rhi.CompareOp::Always,
    ),
    compare_mask=(0x7F : UInt32),
    write_mask=(0x7F : UInt32),
    reference=(0 : UInt32),
  )
  let stencil_nz_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_stencil_vert,
    spv_path_stencil_frag,
    st_nz,
    false,
    @rhi.BlendMode::Opaque,
    wgsl_vert=wgsl_path_stencil_vert,
    wgsl_frag=wgsl_path_stencil_frag,
    layout=path_stencil_layout(),
  )

  let st_eo = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Invert,
      compare_op=@rhi.CompareOp::Always,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Invert,
      compare_op=@rhi.CompareOp::Always,
    ),
    compare_mask=(0x7F : UInt32),
    write_mask=(0x7F : UInt32),
    reference=(0 : UInt32),
  )
  let stencil_eo_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_stencil_vert,
    spv_path_stencil_frag,
    st_eo,
    false,
    @rhi.BlendMode::Opaque,
    wgsl_vert=wgsl_path_stencil_vert,
    wgsl_frag=wgsl_path_stencil_frag,
    layout=path_stencil_layout(),
  )

  let st_clip_wr = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Always,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Always,
    ),
    compare_mask=(0x80 : UInt32),
    write_mask=(0x80 : UInt32),
    reference=(128 : UInt32),
  )
  let stencil_clip_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_stencil_vert,
    spv_path_stencil_frag,
    st_clip_wr,
    false,
    @rhi.BlendMode::Opaque,
    wgsl_vert=wgsl_path_stencil_vert,
    wgsl_frag=wgsl_path_stencil_frag,
    layout=path_stencil_layout(),
  )
  let st_clip_clr = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Always,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Always,
    ),
    compare_mask=(0x80 : UInt32),
    write_mask=(0x80 : UInt32),
    reference=(0 : UInt32),
  )
  let stencil_clear_clip_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_stencil_vert,
    spv_path_stencil_frag,
    st_clip_clr,
    false,
    @rhi.BlendMode::Opaque,
    wgsl_vert=wgsl_path_stencil_vert,
    wgsl_frag=wgsl_path_stencil_frag,
    layout=path_stencil_layout(),
  )

  let st_cover = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Zero,
      fail_op=@rhi.StencilOp::Zero,
      depth_fail_op=@rhi.StencilOp::Zero,
      compare_op=@rhi.CompareOp::NotEqual,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Zero,
      fail_op=@rhi.StencilOp::Zero,
      depth_fail_op=@rhi.StencilOp::Zero,
      compare_op=@rhi.CompareOp::NotEqual,
    ),
    compare_mask=(0x7F : UInt32),
    write_mask=(0x7F : UInt32),
    reference=(0 : UInt32),
  )
  let path_cover_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_cover_vert,
    spv_path_cover_frag,
    st_cover,
    true,
    @rhi.BlendMode::Premultiplied,
    wgsl_vert=wgsl_path_cover_vert,
    wgsl_frag=wgsl_path_cover_frag,
    layout=path_cover_layout(),
  )

  // When bit 0x80 is active, pass where stencil > 128 (meaning bit 0x80 set AND lower 7 bits != 0),
  // and clear lower 7 bits back to 0 via Replace(128) with write_mask = 0x7F.
  let st_cover_clip = @rhi.StencilState::new(
    front=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      fail_op=@rhi.StencilOp::Replace,
      depth_fail_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Less,
    ),
    back=@rhi.StencilFaceState::new(
      pass_op=@rhi.StencilOp::Replace,
      fail_op=@rhi.StencilOp::Replace,
      depth_fail_op=@rhi.StencilOp::Replace,
      compare_op=@rhi.CompareOp::Less,
    ),
    compare_mask=(0xFF : UInt32),
    write_mask=(0x7F : UInt32),
    reference=(128 : UInt32),
  )
  let path_cover_clip_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_cover_vert,
    spv_path_cover_frag,
    st_cover_clip,
    true,
    @rhi.BlendMode::Premultiplied,
    wgsl_vert=wgsl_path_cover_vert,
    wgsl_frag=wgsl_path_cover_frag,
    layout=path_cover_layout(),
  )

  let stroke_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_path_cover_vert,
            spv_path_cover_frag,
            blend_mode=@rhi.BlendMode::Premultiplied,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_path_cover_vert,
      wgsl_path_cover_frag,
      layout=path_cover_layout(),
    ),
  )
  let stroke_clip_pipe = make_rhi_stencil_pipeline(
    dev,
    spv_path_cover_vert,
    spv_path_cover_frag,
    st_test_clip,
    true,
    @rhi.BlendMode::Premultiplied,
    wgsl_vert=wgsl_path_cover_vert,
    wgsl_frag=wgsl_path_cover_frag,
    layout=path_cover_layout(),
  )

  // Fast-Path A. The feather is in the vertex stream, so this is a plain
  // premultiplied draw: no stencil state, no MSAA requirement, one draw call.
  let convex_aa_vlayout = @rhi.VertexBufferLayout::new(
    16,
    [
      @rhi.VertexAttribute::new(0, @rhi.VertexFormat::Float2, 0),
      @rhi.VertexAttribute::new(1, @rhi.VertexFormat::Float1, 8),
    ],
  )
  let convex_aa_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
      @rhi.PipelineDesc::from_spirv(
        spv_convex_aa_vert,
        spv_convex_aa_frag,
        blend_mode=@rhi.BlendMode::Premultiplied,
        cull_mode=@rhi.CullMode::None,
        color_format=@rhi.TextureFormat::RGBA8,
        depth_format=@rhi.TextureFormat::Depth24Stencil8,
        vertex_layouts=[convex_aa_vlayout],
      ),
      wgsl_convex_aa_vert,
      wgsl_convex_aa_frag,
      layout=convex_aa_layout(),
    ),
  )

  // Fast-Path B. Buffer 0 is the static (t, role) template, buffer 1 the patch
  // instances; the vertex shader evaluates B(t) so the CPU never refines a curve.
  let curve_tpl_layout = @rhi.VertexBufferLayout::new(8, [
    @rhi.VertexAttribute::new(0, @rhi.VertexFormat::Float2, 0),
  ])
  let curve_inst_layout = @rhi.VertexBufferLayout::new(
    48,
    [
      @rhi.VertexAttribute::new(1, @rhi.VertexFormat::Float4, 0),
      @rhi.VertexAttribute::new(2, @rhi.VertexFormat::Float4, 16),
      @rhi.VertexAttribute::new(3, @rhi.VertexFormat::Float4, 32),
    ],
    step_mode=@rhi.VertexStepMode::Instance,
  )
  let curve_stencil_nz_pipe = make_curve_stencil_pipeline(
    dev,
    st_nz,
    @rhi.SampleCount::X1,
    curve_tpl_layout,
    curve_inst_layout,
  )
  let curve_stencil_eo_pipe = make_curve_stencil_pipeline(
    dev,
    st_eo,
    @rhi.SampleCount::X1,
    curve_tpl_layout,
    curve_inst_layout,
  )

  let composite_ds_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_blur_vert,
            spv_blur_frag,
            blend_mode=@rhi.BlendMode::Premultiplied,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_blur_vert,
      wgsl_blur_frag,
      layout=blur_layout(),
    ),
  )
  let composite_ds_dstin_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_blur_vert,
            spv_blur_frag,
            blend_mode=@rhi.BlendMode::DstIn,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_blur_vert,
      wgsl_blur_frag,
      layout=blur_layout(),
    ),
  )
  let composite_ds_srcin_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_blur_vert,
            spv_blur_frag,
            blend_mode=@rhi.BlendMode::SrcIn,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_blur_vert,
      wgsl_blur_frag,
      layout=blur_layout(),
    ),
  )
  let composite_ds_mul_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_blur_vert,
            spv_blur_frag,
            blend_mode=@rhi.BlendMode::Multiply,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
          ),
      wgsl_blur_vert,
      wgsl_blur_frag,
      layout=blur_layout(),
    ),
  )
  let blur_pipe = dev.create_graphics_pipeline(
    prefer_wgsl(
      dev,
          @rhi.PipelineDesc::from_spirv(
            spv_blur_vert,
            spv_blur_frag,
            blend_mode=@rhi.BlendMode::Opaque,
            cull_mode=@rhi.CullMode::None,
            color_format=@rhi.TextureFormat::RGBA8,
          ),
      wgsl_blur_vert,
      wgsl_blur_frag,
      layout=blur_layout(),
    ),
  )
  let msaa_supported = dev.capabilities().max_framebuffer_samples >= 4
  let (stencil_nz_msaa_pipe, stencil_eo_msaa_pipe, path_cover_msaa_pipe, stroke_msaa_pipe) = if msaa_supported {
    (
      Some(
        make_rhi_stencil_pipeline(
          dev,
          spv_path_stencil_vert,
          spv_path_stencil_frag,
          st_nz,
          false,
          @rhi.BlendMode::Opaque,
          samples=@rhi.SampleCount::X4,
          wgsl_vert=wgsl_path_stencil_vert,
          wgsl_frag=wgsl_path_stencil_frag,
          layout=path_stencil_layout(),
        ),
      ),
      Some(
        make_rhi_stencil_pipeline(
          dev,
          spv_path_stencil_vert,
          spv_path_stencil_frag,
          st_eo,
          false,
          @rhi.BlendMode::Opaque,
          samples=@rhi.SampleCount::X4,
          wgsl_vert=wgsl_path_stencil_vert,
          wgsl_frag=wgsl_path_stencil_frag,
          layout=path_stencil_layout(),
        ),
      ),
      Some(
        make_rhi_stencil_pipeline(
          dev,
          spv_path_cover_vert,
          spv_path_cover_frag,
          st_cover,
          true,
          @rhi.BlendMode::Premultiplied,
          samples=@rhi.SampleCount::X4,
          wgsl_vert=wgsl_path_cover_vert,
          wgsl_frag=wgsl_path_cover_frag,
          layout=path_cover_layout(),
        ),
      ),
      Some(
        dev.create_graphics_pipeline(
          prefer_wgsl(
            dev,
                      @rhi.PipelineDesc::from_spirv(
                        spv_path_cover_vert,
                        spv_path_cover_frag,
                        blend_mode=@rhi.BlendMode::Premultiplied,
                        cull_mode=@rhi.CullMode::None,
                        samples=@rhi.SampleCount::X4,
                        color_format=@rhi.TextureFormat::RGBA8,
                        depth_format=@rhi.TextureFormat::Depth24Stencil8,
                      ),
            wgsl_path_cover_vert,
            wgsl_path_cover_frag,
            layout=path_cover_layout(),
          ),
        ),
      ),
    )
  } else {
    (None, None, None, None)
  }

  // MSAA variants of the M2 pipelines. A concave path is drawn inside a 4x
  // transient MSAA pass, so its stencil writes and its convex siblings must
  // exist at that sample count too.
  let (convex_aa_msaa_pipe, curve_stencil_nz_msaa_pipe, curve_stencil_eo_msaa_pipe) = if msaa_supported {
    (
      Some(
        dev.create_graphics_pipeline(
          prefer_wgsl(
            dev,
            @rhi.PipelineDesc::from_spirv(
              spv_convex_aa_vert,
              spv_convex_aa_frag,
              blend_mode=@rhi.BlendMode::Premultiplied,
              cull_mode=@rhi.CullMode::None,
              samples=@rhi.SampleCount::X4,
              color_format=@rhi.TextureFormat::RGBA8,
              depth_format=@rhi.TextureFormat::Depth24Stencil8,
              vertex_layouts=[convex_aa_vlayout],
            ),
            wgsl_convex_aa_vert,
            wgsl_convex_aa_frag,
            layout=convex_aa_layout(),
          ),
        ),
      ),
      Some(
        make_curve_stencil_pipeline(
          dev,
          st_nz,
          @rhi.SampleCount::X4,
          curve_tpl_layout,
          curve_inst_layout,
        ),
      ),
      Some(
        make_curve_stencil_pipeline(
          dev,
          st_eo,
          @rhi.SampleCount::X4,
          curve_tpl_layout,
          curve_inst_layout,
        ),
      ),
    )
  } else {
    (None, None, None)
  }

  let (bindless_heap, prim_bindless_pipe, prim_bindless_clip_pipe, coverage_tex_id) = if dev.capabilities().supports_bindless {
    let heap = dev.create_bindless_heap(256)
    let _ = heap.register_texture(glyph_cache.atlas.texture().unwrap(), sampler)
    let _ = heap.register_texture(color_atlas.texture().unwrap(), sampler)
    let _ = heap.register_texture(glyph_cache.msdf_atlas.texture().unwrap(), sampler)
    let cid = heap.register_texture(coverage_atlas.texture().unwrap(), sampler)
    let bp = dev.create_graphics_pipeline(
      prefer_wgsl(
        dev,
        @rhi.PipelineDesc::from_spirv(
          spv_prim2d_vert,
          spv_prim2d_bindless_frag,
          blend_mode=@rhi.BlendMode::Premultiplied,
          cull_mode=@rhi.CullMode::None,
          color_format=@rhi.TextureFormat::RGBA8,
          depth_format=@rhi.TextureFormat::Depth24Stencil8,
          bindless_heap=heap.id(),
        ),
        wgsl_prim2d_bindless_vert,
        wgsl_prim2d_bindless_frag,
        layout=prim2d_layout(),
      ),
    )
    let bcp = make_rhi_stencil_pipeline(
      dev,
      spv_prim2d_vert,
      spv_prim2d_bindless_frag,
      st_test_clip,
      true,
      @rhi.BlendMode::Premultiplied,
      bindless_heap=heap,
      wgsl_vert=wgsl_prim2d_bindless_vert,
      wgsl_frag=wgsl_prim2d_bindless_frag,
      layout=prim2d_layout(),
    )
    (Some(heap), Some(bp), Some(bcp), cid)
  } else {
    (None, None, None, -1)
  }

  let prim_ssbo = dev.create_buffer_with(
    2 * max_prims_per_frame * PRIM_BYTES,
    @rhi.BufferKind::Storage,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let grad_ssbo = dev.create_buffer_with(
    2 * max_stops_per_frame * STOP_BYTES,
    @rhi.BufferKind::Storage,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let color_mat_ssbo = dev.create_buffer_with(
    512,
    @rhi.BufferKind::Storage,
    @rhi.MemoryLocation::CpuToGpu,
  )
  // Inline color-filter matrices: 256 slots x 80 B, double-slotted per frame.
  let cfmat_ssbo = dev.create_buffer_with(
    2 * CFMAT_SLOTS * CFMAT_BYTES,
    @rhi.BufferKind::Storage,
    @rhi.MemoryLocation::CpuToGpu,
  )
  // Runtime-effect uniform ring: two frame slots of RUNTIME_UBO_SLOT bytes.
  let runtime_ubo = dev.create_buffer_with(
    2 * RUNTIME_UBO_SLOT,
    @rhi.BufferKind::Uniform,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let path_vbuf = dev.create_buffer_with(
    2 * max_path_verts_per_frame * PATH_VERT_BYTES,
    @rhi.BufferKind::Vertex,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let vert_vbuf = dev.create_buffer_with(
    2 * MAX_VERTS_PER_FRAME * VERT_BYTES,
    @rhi.BufferKind::Vertex,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let vert_ibuf = dev.create_buffer_with(
    2 * MAX_INDICES_PER_FRAME * 4,
    @rhi.BufferKind::Index,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let aa_vbuf = dev.create_buffer_with(
    2 * max_path_verts_per_frame * AA_VERT_BYTES,
    @rhi.BufferKind::Vertex,
    @rhi.MemoryLocation::CpuToGpu,
  )
  // Fan + fringe ring for a mesh of `max_path_verts` vertices costs at most
  // ~4.5 indices per vertex; 4x keeps headroom without a second sizing knob.
  let aa_ibuf = dev.create_buffer_with(
    2 * max_path_verts_per_frame * 4 * 4,
    @rhi.BufferKind::Index,
    @rhi.MemoryLocation::CpuToGpu,
  )
  // Static: the middle-out template only depends on the span count, so it is
  // uploaded once and every patch instance indexes into it.
  let tpl_spans = fill_patch_max_spans()
  let tpl_floats = fill_patch_template(tpl_spans)
  let tpl_n = tpl_floats.length()
  let curve_tpl_vbuf = dev.create_buffer_with(
    tpl_n * 4,
    @rhi.BufferKind::Vertex,
    @rhi.MemoryLocation::CpuToGpu,
  )
  let tpl_scratch = FixedArray::make(if tpl_n > 0 { tpl_n } else { 1 }, (0.0 : Float))
  for i = 0; i < tpl_n; i = i + 1 {
    tpl_scratch[i] = tpl_floats[i]
  }
  if tpl_n > 0 {
    curve_tpl_vbuf.upload_floats(tpl_scratch, 0, tpl_n)
  }
  let curve_inst_vbuf = dev.create_buffer_with(
    2 * MAX_FILL_PATCHES * FILL_PATCH_BYTES,
    @rhi.BufferKind::Vertex,
    @rhi.MemoryLocation::CpuToGpu,
  )

  {
    dev,
    sampler,
    glyph_cache,
    color_atlas,
    rt_pool,
    uploaded_images: {},
    uploaded_image_locs: {},
    image_tex: {},
    mip_sampler,
    msaa_supported,
    prim_pipe,
    prim_clip_pipe,
    bindless_heap,
    prim_bindless_pipe,
    prim_bindless_clip_pipe,
    stencil_nz_pipe,
    stencil_eo_pipe,
    stencil_clip_pipe,
    stencil_clear_clip_pipe,
    st_test_clip,
    blend_prims: Array::make(4 * BLEND_MODE_COUNT * 4, (None : @rhi.Pipeline?)),
    cur_blend: BlendMode2D::SrcOver,
    cur_color_format: @rhi.TextureFormat::RGBA8,
    path_cover_pipe,
    path_cover_clip_pipe,
    stroke_pipe,
    stroke_clip_pipe,
    convex_aa_pipe,
    convex_aa_msaa_pipe,
    curve_stencil_nz_pipe,
    curve_stencil_eo_pipe,
    curve_stencil_nz_msaa_pipe,
    curve_stencil_eo_msaa_pipe,
    stencil_nz_msaa_pipe,
    stencil_eo_msaa_pipe,
    path_cover_msaa_pipe,
    stroke_msaa_pipe,
    composite_ds_pipe,
    composite_ds_dstin_pipe,
    composite_ds_srcin_pipe,
    composite_ds_mul_pipe,
    blur_pipe,
    filter_pipes: {},
    runtime_ubo_cursor: 0,
    cfmat_ssbo,
    runtime_pipes: {},
    runtime_child_tex: {},
    runtime_ubo,
    cf_slot_cursor: 0,
    cf_slot_map: {},
    lut_cache: {},
    color_config: ColorConfig::new(),
    present_sc_pipe: None,
    present_sc_blend_pipe: None,
    present_sc_blend_fmt: None,
    present_sc_blend_depth_fmt: None,
    present_sc_fmt: None,
    present_sc_depth_fmt: None,
    max_prims: max_prims_per_frame,
    max_stops: max_stops_per_frame,
    max_path_verts: max_path_verts_per_frame,
    prim_ssbo,
    overflow_prim_ssbos: [],
    overflow_last_used: [],
    active_prim_ssbo: prim_ssbo,
    active_prim_slot_base: 0,
    active_prim_chunk: 0,
    grad_ssbo,
    color_mat_ssbo,
    path_vbuf,
    aa_vbuf,
    aa_ibuf,
    curve_tpl_vbuf,
    curve_inst_vbuf,
    aa_scratch: FixedArray::make(max_path_verts_per_frame * AA_VERT_FLOATS, (0.0 : Float)),
    aa_index_scratch: FixedArray::make(max_path_verts_per_frame * 4, (0 : UInt32)),
    patch_scratch: FixedArray::make(MAX_FILL_PATCHES * FILL_PATCH_FLOATS, (0.0 : Float)),
    aa_cursor: 0,
    aa_index_cursor: 0,
    patch_cursor: 0,
    prim_scratch: FixedArray::make(PRIM_FLOATS, (0.0 : Float)),
    prim_batch_scratch: FixedArray::make(max_prims_per_frame * PRIM_FLOATS, (0.0 : Float)),
    stop_scratch: FixedArray::make(STOP_FLOATS, (0.0 : Float)),
    path_scratch: FixedArray::make(max_path_verts_per_frame * PATH_VERT_FLOATS, (0.0 : Float)),
    vert_pipes: Array::make(8, (None : @rhi.Pipeline?)),
    vert_vbuf,
    vert_ibuf,
    vert_scratch: FixedArray::make(MAX_VERTS_PER_FRAME * VERT_FLOATS, (0.0 : Float)),
    vert_index_scratch: FixedArray::make(MAX_INDICES_PER_FRAME, (0 : UInt32)),
    vert_cursor: 0,
    vert_index_cursor: 0,
    path_cache: {},
    path_cache_count: 0,
    coverage_cache: {},
    coverage_count: 0,
    coverage_generation: 0,
    coverage_draws: 0,
    color_glyphs: {},
    color_glyph_count: 0,
    color_atlas_gen: 0,
    coverage_atlas,
    coverage_tex_id,
    coverage_atlas_generation: 0,
    cur_glyph_page: 0,
    cur_color_page: 0,
    cur_msdf_page: 0,
    frame_cmd: None,
    coverage_enabled: true,
    png_decoder: None,
    path_batch: [],
    path_batch_bounds: None,
    path_batch_count: 0,
    frame_idx: 0,
    active_slot: 0,
    active_rt_slot: 0,
    prim_cursor: 0,
    prim_batch_start: 0,
    prim_draw_count: 0,
    prim_total: 0,
    upload_bytes: 0,
    stop_cursor: 0,
    path_cursor: 0,
    cur_transform: Matrix3::identity(),
    cur_scissor: Rect::zero(),
    cur_clip_rrect: None,
    has_stencil_clip: false,
    active_tex: None,
    active_ds: None,
    active_w: 0,
    active_h: 0,
    state_stack: [],
    graph_passes: 0,
    graph_entities: 0,
    graph_elided: 0,
    graph_culled: 0,
    graph_reordered: 0,
    render_mode: RenderMode::Raster,
    compute_threshold: 1024,
    gpu_profiler_enabled: false,
    compute_res: None,
    last_mode_used: RenderMode::Raster,
    last_pass_timings: [],
    path_cache_hits: 0,
    path_cache_misses: 0,
  }
}

///|
pub fn Renderer2D::destroy(self : Renderer2D) -> Unit {
  self.destroy_compute()
  self.prim_pipe.destroy()
  self.prim_clip_pipe.destroy()
  match self.prim_bindless_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.prim_bindless_clip_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  for _, e in self.image_tex {
    match self.bindless_heap {
      Some(h) => h.unregister_texture(e.tex_id)
      None => ()
    }
    e.tex.destroy()
  }
  self.image_tex.clear()
  for _, t in self.runtime_child_tex {
    t.destroy()
  }
  self.runtime_child_tex.clear()
  for _, p in self.runtime_pipes {
    p.destroy()
  }
  self.runtime_pipes.clear()
  self.runtime_ubo.destroy()
  match self.bindless_heap {
    Some(h) => {
      if self.coverage_tex_id >= 0 {
        h.unregister_texture(self.coverage_tex_id)
      }
      h.destroy()
    }
    None => ()
  }
  self.stencil_nz_pipe.destroy()
  self.stencil_eo_pipe.destroy()
  self.stencil_clip_pipe.destroy()
  self.stencil_clear_clip_pipe.destroy()
  for p in self.blend_prims {
    match p {
      Some(pipe) => pipe.destroy()
      None => ()
    }
  }
  for _, pipe in self.filter_pipes {
    pipe.destroy()
  }
  for _, tex in self.lut_cache {
    tex.destroy()
  }
  self.cfmat_ssbo.destroy()
  self.path_cover_pipe.destroy()
  self.path_cover_clip_pipe.destroy()
  self.stroke_pipe.destroy()
  self.stroke_clip_pipe.destroy()
  self.convex_aa_pipe.destroy()
  self.curve_stencil_nz_pipe.destroy()
  self.curve_stencil_eo_pipe.destroy()
  match self.convex_aa_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.curve_stencil_nz_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.curve_stencil_eo_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.stencil_nz_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.stencil_eo_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.path_cover_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.stroke_msaa_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  self.composite_ds_pipe.destroy()
  self.composite_ds_dstin_pipe.destroy()
  self.composite_ds_srcin_pipe.destroy()
  self.composite_ds_mul_pipe.destroy()
  self.blur_pipe.destroy()
  match self.present_sc_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  match self.present_sc_blend_pipe {
    Some(p) => p.destroy()
    None => ()
  }
  self.prim_ssbo.destroy()
  for ob in self.overflow_prim_ssbos {
    ob.destroy()
  }
  self.grad_ssbo.destroy()
  self.color_mat_ssbo.destroy()
  self.path_vbuf.destroy()
  self.aa_vbuf.destroy()
  self.aa_ibuf.destroy()
  self.curve_tpl_vbuf.destroy()
  self.curve_inst_vbuf.destroy()
  self.rt_pool.destroy()
  self.vert_vbuf.destroy()
  self.vert_ibuf.destroy()
  for p in self.vert_pipes {
    match p {
      Some(pipe) => pipe.destroy()
      None => ()
    }
  }
  self.glyph_cache.destroy()
  self.color_atlas.destroy()
  self.coverage_atlas.destroy()
  self.mip_sampler.destroy()
  self.sampler.destroy()
}

///|
fn Renderer2D::slot_prim_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * self.max_prims * PRIM_BYTES
}

///|
fn Renderer2D::slot_stop_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * self.max_stops * STOP_BYTES
}

///|
fn Renderer2D::slot_path_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * self.max_path_verts * PATH_VERT_BYTES
}

///|
fn Renderer2D::slot_aa_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * self.max_path_verts * AA_VERT_BYTES
}

///|
fn Renderer2D::slot_aa_index_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * self.max_path_verts * 4 * 4
}

///|
fn Renderer2D::slot_patch_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * MAX_FILL_PATCHES * FILL_PATCH_BYTES
}

///|
fn Renderer2D::slot_vert_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * MAX_VERTS_PER_FRAME * VERT_BYTES
}

///|
fn Renderer2D::slot_index_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * MAX_INDICES_PER_FRAME * 4
}

///|
fn Renderer2D::slot_cmat_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * 256
}

///|
fn tile_mode_float(m : TileMode) -> Float {
  match m {
    TileMode::Clamp => (0.0 : Float)
    TileMode::Repeat => (1.0 : Float)
    TileMode::Mirror => (2.0 : Float)
    TileMode::Decal => (0.0 : Float)
  }
}

///|
fn Renderer2D::push_gradient_stops(
  self : Renderer2D,
  stops : Array[GradientStop],
) -> (Float, Float) raise @rhi.RhiError {
  if stops.length() == 0 {
    return ((0.0 : Float), (0.0 : Float))
  }
  let avail = self.max_stops - self.stop_cursor
  let cnt = if stops.length() > avail { avail } else { stops.length() }
  if cnt <= 0 {
    return ((0.0 : Float), (0.0 : Float))
  }
  let start_idx = self.stop_cursor
  let base_bytes = self.slot_stop_base() + start_idx * STOP_BYTES
  for i = 0; i < cnt; i = i + 1 {
    let st = stops[i]
    self.stop_scratch[0] = st.color.r
    self.stop_scratch[1] = st.color.g
    self.stop_scratch[2] = st.color.b
    self.stop_scratch[3] = st.color.a
    self.stop_scratch[4] = st.offset
    self.stop_scratch[5] = (0.0 : Float)
    self.stop_scratch[6] = (0.0 : Float)
    self.stop_scratch[7] = (0.0 : Float)
    self.grad_ssbo.upload_floats(
      self.stop_scratch,
      base_bytes + i * STOP_BYTES,
      STOP_FLOATS,
    )
  }
  self.stop_cursor = start_idx + cnt
  (Float::from_int(start_idx), Float::from_int(cnt))
}

///|
priv struct ResolvedShader {
  fill : Color
  grad_type : Float
  tile_mode : Float
  gp0 : Float
  gp1 : Float
  gp2 : Float
  gp3 : Float
  stop_off : Float
  stop_cnt : Float
  extra0 : Float
  extra1 : Float
  u0 : Float
  v0 : Float
  u1 : Float
  v1 : Float
  // M4 gradient-extension channels gp4..gp11 (conical matrix, perlin params,
  // blend/local-matrix children, image sampling options).
  gp_ext : FixedArray[Float]?
}

///|
fn tile_mode_int(t : TileMode) -> Int {
  match t {
    TileMode::Clamp => 0
    TileMode::Repeat => 1
    TileMode::Mirror => 2
    TileMode::Decal => 3
  }
}

///|
/// Resolve a paint's shader AND its inline color filter. When the whole
/// filter chain is affine, the matrix is uploaded once per frame and the
/// 1-based slot rides `extra1` into the prim instance (0 = no filter), so
/// Tier-1 prims apply it in the fragment stage without an offscreen pass.
/// ImagePattern draws keep `extra1` for the inverse matrix and fall back to
/// the layer path.
fn Renderer2D::resolve_paint_shader(
  self : Renderer2D,
  paint : Paint,
) -> ResolvedShader raise @rhi.RhiError {
  let r = self.resolve_shader_base(paint)
  let is_image = r.grad_type == (4.0 : Float)
  if !is_image {
    match paint.color_filter {
      Some(cf) =>
        if cf.is_inline_capable() {
          return { ..r, extra1: self.push_cf_matrix(cf) }
        }
      None => ()
    }
  }
  r
}

///|
fn Renderer2D::resolve_shader_base(
  self : Renderer2D,
  paint : Paint,
) -> ResolvedShader raise @rhi.RhiError {
  fn rs(
    fill : Color,
    grad_type : Float,
    tile_mode : Float,
    gp0 : Float,
    gp1 : Float,
    gp2 : Float,
    gp3 : Float,
    soff : Float,
    scnt : Float,
    extra0 : Float,
    extra1 : Float,
    gp_ext : FixedArray[Float]?,
  ) -> ResolvedShader {
    {
      fill,
      grad_type,
      tile_mode,
      gp0,
      gp1,
      gp2,
      gp3,
      stop_off: soff,
      stop_cnt: scnt,
      extra0,
      extra1,
      u0: (0.0 : Float),
      v0: (0.0 : Float),
      u1: (0.0 : Float),
      v1: (0.0 : Float),
      gp_ext,
    }
  }
  match paint.shader {
    None =>
      rs(
        paint.color,
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    Some(Shader2D::Solid(col)) =>
      rs(
        col,
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    Some(Shader2D::LinearGradient(p0, p1, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (1.0 : Float),
        tile_mode_float(tile),
        p0.x,
        p0.y,
        p1.x,
        p1.y,
        soff,
        scnt,
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::RadialGradient(center, radius, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (2.0 : Float),
        tile_mode_float(tile),
        center.x,
        center.y,
        radius,
        (0.0 : Float),
        soff,
        scnt,
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::SweepGradient(center, a0, a1, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (3.0 : Float),
        tile_mode_float(tile),
        center.x,
        center.y,
        a0,
        a1,
        soff,
        scnt,
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::LinearGradientIn(space, p0, p1, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (1.0 : Float),
        tile_mode_float(tile),
        p0.x,
        p0.y,
        p1.x,
        p1.y,
        soff,
        scnt,
        gradient_space_code(space),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::RadialGradientIn(space, center, radius, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (2.0 : Float),
        tile_mode_float(tile),
        center.x,
        center.y,
        radius,
        (0.0 : Float),
        soff,
        scnt,
        gradient_space_code(space),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::SweepGradientIn(space, center, a0, a1, stops, tile)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let c0 = if stops.length() > 0 { stops[0].color } else { paint.color }
      rs(
        c0,
        (3.0 : Float),
        tile_mode_float(tile),
        center.x,
        center.y,
        a0,
        a1,
        soff,
        scnt,
        gradient_space_code(space),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::TwoPointConicalGradient(c0, r0, c1, r1, stops, tile, space)) => {
      let (soff, scnt) = self.push_gradient_stops(stops)
      let col = if stops.length() > 0 { stops[0].color } else { paint.color }
      let canon = ConicalCanonical::new(c0, r0, c1, r1)
      let ext = FixedArray::make(8, (0.0 : Float))
      let space_code = match space {
        Some(sp) => gradient_space_code(sp)
        None => (0.0 : Float)
      }
      if canon.radial {
        // Radial mode: gp0..3 = (cx, cy, r0, dr); gp8 (ext[4]) = radial flag.
        ext[4] = (1.0 : Float)
        rs(
          col,
          (5.0 : Float),
          tile_mode_float(tile),
          c0.x,
          c0.y,
          r0,
          canon.dr,
          soff,
          scnt,
          space_code,
          (0.0 : Float),
          Some(ext),
        )
      } else {
        // Focal mode: gp0..3 = (ma, mc, mtx, r0'), gp4..6 (ext[0..2]) =
        // (mb, md, mty), gp7 (ext[3]) = dr'. The GPU computes A = 1 - dr'^2.
        ext[0] = canon.mb
        ext[1] = canon.md
        ext[2] = canon.mty
        ext[3] = canon.dr
        rs(
          col,
          (5.0 : Float),
          tile_mode_float(tile),
          canon.ma,
          canon.mc,
          canon.mtx,
          canon.r0,
          soff,
          scnt,
          space_code,
          (0.0 : Float),
          Some(ext),
        )
      }
    }
    Some(Shader2D::PerlinNoise(kind, freq_x, freq_y, octaves, seed)) => {
      // gp0..3 = (freq_x, freq_y, octaves, seed); extra0 = noise-kind code.
      let oct = if octaves < 1 {
        1
      } else if octaves > 8 {
        8
      } else {
        octaves
      }
      rs(
        paint.color,
        (6.0 : Float),
        (0.0 : Float),
        freq_x,
        freq_y,
        Float::from_int(oct),
        seed,
        (0.0 : Float),
        (0.0 : Float),
        Float::from_int(kind.code()),
        (0.0 : Float),
        None,
      )
    }
    Some(Shader2D::BlendShader(mode, dst, src)) => {
      let (_dm, d_child) = Shader2D::unwrap_local_matrix(dst)
      let (_sm, s_child) = Shader2D::unwrap_local_matrix(src)
      match (d_child, s_child) {
        // Both solid: fold through the W3C reference model (straight domain).
        (Solid(cd), Solid(cs)) =>
          rs(
            blend_straight(mode, cs, cd),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            None,
          )
        _ => {
          let solid_is_dst = match d_child {
            Solid(_) => true
            _ => false
          }
          let child = if solid_is_dst {
            s_child
          } else {
            d_child
          }
          let solid_color = match (if solid_is_dst { d_child } else { s_child }) {
            Solid(col) => col
            _ => Color::transparent()
          }
          // Nested composition: the shader operand is itself a blend of a
          // solid and an inline-capable leaf. Both levels ride the gp4..gp11
          // budget: ext[3] = nested flag, ext[4] = inner mode, ext[5] = inner
          // solid-is-dst; the stop window is [outer solid][inner solid][leaf
          // stops...]. Deeper trees still degrade to the dst child.
          match child {
            BlendShader(imode, idst, isrc) => {
              let (_idm, id_child) = Shader2D::unwrap_local_matrix(idst)
              let (_ism, is_child) = Shader2D::unwrap_local_matrix(isrc)
              let i_solid_dst = match id_child {
                Solid(_) => true
                _ => false
              }
              let leaf = if i_solid_dst {
                is_child
              } else {
                id_child
              }
              let i_solid = match (if i_solid_dst { id_child } else { is_child }) {
                Solid(col) => col
                _ => Color::transparent()
              }
              match Shader2D::wrapper_child_channels(leaf) {
                Some((gt, a, b, c, d, ex, tile, stops)) => {
                  let (off_s, _n) = self.push_gradient_stops([
                    GradientStop::new((0.0 : Float), solid_color),
                  ])
                  let (off_i, _ni) = self.push_gradient_stops([
                    GradientStop::new((0.0 : Float), i_solid),
                  ])
                  let (_off_c, cnt_c) = self.push_gradient_stops(stops)
                  let _ = off_i
                  let ext = FixedArray::make(8, (0.0 : Float))
                  ext[0] = Float::from_int(gt)
                  ext[1] = Float::from_int(mode.index())
                  ext[2] = if solid_is_dst { (1.0 : Float) } else { (0.0 : Float) }
                  ext[3] = (1.0 : Float)
                  ext[4] = Float::from_int(imode.index())
                  ext[5] = if i_solid_dst { (1.0 : Float) } else { (0.0 : Float) }
                  let cnt = if stops.length() > 0 {
                    (2.0 : Float) + cnt_c
                  } else {
                    (2.0 : Float)
                  }
                  rs(
                    paint.color,
                    (7.0 : Float),
                    tile_mode_float(tile),
                    a,
                    b,
                    c,
                    d,
                    off_s,
                    cnt,
                    ex,
                    (0.0 : Float),
                    Some(ext),
                  )
                }
                None => self.resolve_shader_base({ ..paint, shader: Some(dst) })
              }
            }
            _ =>
              match Shader2D::wrapper_child_channels(child) {
                Some((gt, a, b, c, d, ex, tile, stops)) => {
                  // Stop window: [solid record][child stops...]; the child ramp
                  // reads stops[off + 1 .. off + cnt - 1].
                  let (off_s, _n) = self.push_gradient_stops([
                    GradientStop::new((0.0 : Float), solid_color),
                  ])
                  let (off_c, cnt_c) = self.push_gradient_stops(stops)
                  let _ = off_c
                  let ext = FixedArray::make(8, (0.0 : Float))
                  ext[0] = Float::from_int(gt)
                  ext[1] = Float::from_int(mode.index())
                  ext[2] = if solid_is_dst { (1.0 : Float) } else { (0.0 : Float) }
                  let cnt = if stops.length() > 0 {
                    (1.0 : Float) + cnt_c
                  } else {
                    (1.0 : Float)
                  }
                  rs(
                    paint.color,
                    (7.0 : Float),
                    tile_mode_float(tile),
                    a,
                    b,
                    c,
                    d,
                    off_s,
                    cnt,
                    ex,
                    (0.0 : Float),
                    Some(ext),
                  )
                }
                // Child exceeds the inline channel budget: degrade to the dst
                // child resolved on its own.
                None => self.resolve_shader_base({ ..paint, shader: Some(dst) })
              }
          }
        }
      }
    }
    Some(Shader2D::LocalMatrix(m, child)) =>
      match (m.invert(), Shader2D::wrapper_child_channels(child)) {
        (Some(inv), Some((gt, a, b, c, d, ex, tile, stops))) => {
          let (soff, scnt) = self.push_gradient_stops(stops)
          let ext = FixedArray::make(8, (0.0 : Float))
          ext[0] = inv.d
          ext[1] = inv.ty
          ext[2] = Float::from_int(gt)
          // gp8..11 = child gp0..3.
          ext[4] = a
          ext[5] = b
          ext[6] = c
          ext[7] = d
          rs(
            paint.color,
            (8.0 : Float),
            tile_mode_float(tile),
            inv.a,
            inv.c,
            inv.tx,
            inv.b,
            soff,
            scnt,
            ex,
            (0.0 : Float),
            Some(ext),
          )
        }
        // Singular matrix or non-inline child: resolve the child as-is.
        _ => self.resolve_shader_base({ ..paint, shader: Some(child) })
      }
    Some(Shader2D::Runtime(_inst)) =>
      // Marker only: Runtime prims bypass the batched prim path and draw
      // through their dedicated pipeline in the replay ops.
      rs(
        paint.color,
        (9.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        None,
      )
    Some(Shader2D::ImagePattern(img, mat, sampling, tx, ty)) => {
      let (au0, av0, au1, av1) = self.ensure_image_uv(img)
      let iw = if img.width > 0 { Float::from_int(img.width) } else { (1.0 : Float) }
      let ih = if img.height > 0 { Float::from_int(img.height) } else { (1.0 : Float) }
      let det = mat.a * mat.d - mat.b * mat.c
      let (ia, ic, itx, ib, id_, ity) = if @tmath.abs_f(det) > (1.0e-6 : Float) {
        (
          mat.d / det,
          -mat.c / det,
          (mat.c * mat.ty - mat.d * mat.tx) / det,
          -mat.b / det,
          mat.a / det,
          (mat.b * mat.tx - mat.a * mat.ty) / det,
        )
      } else {
        ((1.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float), (1.0 : Float), (0.0 : Float))
      }
      let packed = Float::from_int(tile_mode_int(tx) + tile_mode_int(ty) * 4)
      // Mip promotion: a mip-needing image becomes a dedicated bindless
      // texture (uv rect covers the full image); without bindless it degrades
      // to the shared atlas base level.
      let mut tex_id = (-1.0 : Float)
      let mut u0 = au0
      let mut v0 = av0
      let mut u1 = au1
      let mut v1 = av1
      if sampling.wants_mipmap() {
        match self.ensure_image_texture(img) {
          Some((tid, _tw, _th)) => {
            tex_id = Float::from_int(tid)
            u0 = (0.0 : Float)
            v0 = (0.0 : Float)
            u1 = (1.0 : Float)
            v1 = (1.0 : Float)
          }
          None => ()
        }
      }
      // Sampling plan (gp6): 0 linear, 1 nearest texel snap, 2 cubic 4-tap.
      // The dedicated mipmapped path samples with implicit LOD instead.
      let code = if tex_id >= (0.0 : Float) {
        (0.0 : Float)
      } else {
        Float::from_int(sampling.code())
      }
      let (cubic_b, cubic_c) = match sampling {
        SamplingOptions::Cubic(cr) => (cr.b, cr.c)
        _ => ((0.0 : Float), (0.0 : Float))
      }
      let ext = FixedArray::make(8, (0.0 : Float))
      ext[0] = iw
      ext[1] = ih
      ext[2] = code
      ext[3] = cubic_b
      ext[4] = cubic_c
      ext[5] = tex_id
      let r = rs(
        paint.color,
        (4.0 : Float),
        packed,
        ia / iw,
        ic / iw,
        itx / iw,
        ib / ih,
        (0.0 : Float),
        (0.0 : Float),
        id_ / ih,
        ity / ih,
        Some(ext),
      )
      { ..r, u0, v0, u1, v1 }
    }
  }
}

///|
fn Renderer2D::emit_prim(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  rx : Float,
  ry : Float,
  rw : Float,
  rh : Float,
  tl : Float,
  tr : Float,
  br : Float,
  bl : Float,
  fill : Color,
  border : Color,
  u0 : Float,
  v0 : Float,
  u1 : Float,
  v1 : Float,
  bw : Float,
  soft : Float,
  kind : Float,
  stroke_only : Float,
  grad_type : Float,
  tile_mode : Float,
  gp0 : Float,
  gp1 : Float,
  gp2 : Float,
  gp3 : Float,
  stop_off : Float,
  stop_cnt : Float,
  extra0? : Float = (-1.0 : Float),
  extra1? : Float = (0.0 : Float),
  radii_y? : (Float, Float, Float, Float),
  gp_ext? : FixedArray[Float]?,
) -> Unit raise @rhi.RhiError {
  if self.prim_cursor >= self.max_prims {
    self.flush_prims(cmd)
    let ov_idx = self.active_prim_chunk
    self.active_prim_chunk = self.active_prim_chunk + 1
    let buf = if ov_idx < self.overflow_prim_ssbos.length() {
      self.overflow_prim_ssbos[ov_idx]
    } else {
      let nb = self.dev.create_buffer_with(
        2 * self.max_prims * PRIM_BYTES,
        @rhi.BufferKind::Storage,
        @rhi.MemoryLocation::CpuToGpu,
      )
      self.overflow_prim_ssbos.push(nb)
      nb
    }
    while self.overflow_last_used.length() <= ov_idx {
      self.overflow_last_used.push(self.frame_idx)
    }
    self.overflow_last_used[ov_idx] = self.frame_idx
    self.active_prim_ssbo = buf
    self.active_prim_slot_base = self.slot_prim_base()
    self.prim_cursor = 0
    self.prim_batch_start = 0
  }
  let p = self.prim_scratch
  let xf = self.cur_transform
  p[0] = rx
  p[1] = ry
  p[2] = rw
  p[3] = rh
  p[4] = tl
  p[5] = tr
  p[6] = br
  p[7] = bl
  p[8] = fill.r
  p[9] = fill.g
  p[10] = fill.b
  p[11] = fill.a
  p[12] = border.r
  p[13] = border.g
  p[14] = border.b
  p[15] = border.a
  p[16] = u0
  p[17] = v0
  p[18] = u1
  p[19] = v1
  p[20] = bw
  p[21] = soft
  p[22] = kind
  p[23] = stroke_only
  p[24] = xf.a
  p[25] = xf.c
  p[26] = xf.tx
  p[27] = grad_type
  p[28] = xf.b
  p[29] = xf.d
  p[30] = xf.ty
  p[31] = tile_mode
  p[32] = gp0
  p[33] = gp1
  p[34] = gp2
  p[35] = gp3
  p[36] = stop_off
  p[37] = stop_cnt
  p[38] = extra0
  p[39] = extra1
  let (tly, tr_y, bry, bly) = match radii_y {
    Some(v) => v
    None => (tl, tr, br, bl)
  }
  p[40] = tly
  p[41] = tr_y
  p[42] = bry
  p[43] = bly
  // Per-instance rectangular clip in target space. This lets consecutive prims
  // with different rect clips share one draw call instead of flushing.
  p[44] = self.cur_scissor.x
  p[45] = self.cur_scissor.y
  p[46] = self.cur_scissor.width
  p[47] = self.cur_scissor.height
  // M4 gradient-extension channels gp4..gp11. The scratch is reused across
  // prims, so all eight floats are written unconditionally.
  for i = 0; i < 8; i = i + 1 {
    p[48 + i] = (0.0 : Float)
  }
  let ext_arr : FixedArray[Float]? = match gp_ext {
    Some(v) => v
    None => None
  }
  match ext_arr {
    Some(e) =>
      for i = 0; i < 8; i = i + 1 {
        if i < e.length() {
          p[48 + i] = e[i]
        }
      }
    None => ()
  }
  let dst_base = (self.prim_cursor - self.prim_batch_start) * PRIM_FLOATS
  for i = 0; i < PRIM_FLOATS; i = i + 1 {
    self.prim_batch_scratch[dst_base + i] = self.prim_scratch[i]
  }
  self.prim_cursor = self.prim_cursor + 1
  self.prim_total = self.prim_total + 1
}

///|
/// Number of hardware-blendable pipeline variants in `blend_prims`. Advanced
/// blend modes (15 of the 29) never enter the batched pipeline path; they are
/// intercepted at the draw sites and routed through the advanced-blend pass.
const BLEND_MODE_COUNT : Int = 17

///|
fn blend_mode_index(b : BlendMode2D) -> Int {
  b.index()
}

///|
// Resolve (creating lazily) the Tier-1 pipeline for a given blend mode and
// clip/bindless variant. SrcOver reuses the eagerly-created pipelines.
fn color_format_index(f : @rhi.TextureFormat) -> Int {
  match f {
    @rhi.TextureFormat::RGBA8 => 0
    @rhi.TextureFormat::BGRA8 => 1
    @rhi.TextureFormat::RGBA8Srgb => 2
    @rhi.TextureFormat::BGRA8Srgb => 3
    _ => 0
  }
}

///|
fn Renderer2D::prim_pipe_for(
  self : Renderer2D,
  has_clip : Bool,
  blend : BlendMode2D,
) -> @rhi.Pipeline raise @rhi.RhiError {
  let fi = color_format_index(self.cur_color_format)
  // Advanced modes are intercepted at the draw sites; the batched path can
  // only ever see hardware-blendable modes. The clamp keeps a stray advanced
  // index from leaving the cache bounds.
  let blend_idx = if blend.is_hardware_blended() {
    blend_mode_index(blend)
  } else {
    blend_mode_index(BlendMode2D::SrcOver)
  }
  if blend == BlendMode2D::SrcOver && fi == 0 {
    return match (has_clip, self.prim_bindless_clip_pipe, self.prim_bindless_pipe) {
      (true, Some(bcp), _) => bcp
      (false, _, Some(bp)) => bp
      (true, None, _) => self.prim_clip_pipe
      (false, _, None) => self.prim_pipe
    }
  }
  let use_bindless = match (self.bindless_heap, self.prim_bindless_pipe) {
    (Some(_), Some(_)) => true
    _ => false
  }
  let variant = (if has_clip { 1 } else { 0 }) + (if use_bindless { 2 } else { 0 })
  let idx = fi * (BLEND_MODE_COUNT * 4) + blend_idx * 4 + variant
  match self.blend_prims[idx] {
    Some(p) => p
    None => {
      let heap = if use_bindless { self.bindless_heap } else { None }
      let frag = if use_bindless { spv_prim2d_bindless_frag } else { spv_prim2d_frag }
      let wgsl_vert = if use_bindless {
        wgsl_prim2d_bindless_vert
      } else {
        wgsl_prim2d_vert
      }
      let wgsl_frag = if use_bindless {
        wgsl_prim2d_bindless_frag
      } else {
        wgsl_prim2d_frag
      }
      let wgsl_layout = Some(prim2d_layout())
      let pipe = if has_clip {
        make_rhi_stencil_pipeline(
          self.dev,
          spv_prim2d_vert,
          frag,
          self.st_test_clip,
          true,
          blend.to_rhi(),
          bindless_heap?=heap,
          color_format=self.cur_color_format,
          blend_state?=blend.to_blend_state(),
          wgsl_vert~,
          wgsl_frag~,
          layout?=wgsl_layout,
        )
      } else {
        self.dev.create_graphics_pipeline(
          prefer_wgsl(
            self.dev,
            @rhi.PipelineDesc::from_spirv(
              spv_prim2d_vert,
              frag,
              blend_mode=blend.to_rhi(),
              blend_state?=blend.to_blend_state(),
              cull_mode=@rhi.CullMode::None,
              color_format=self.cur_color_format,
              depth_format=@rhi.TextureFormat::Depth24Stencil8,
              bindless_heap?=heap_id(heap),
            ),
            wgsl_vert,
            wgsl_frag,
            layout?=wgsl_layout,
          ),
        )
      }
      self.blend_prims[idx] = Some(pipe)
      pipe
    }
  }
}

///|
fn Renderer2D::set_blend(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  blend : BlendMode2D,
) -> Unit raise @rhi.RhiError {
  if blend != self.cur_blend {
    self.flush_prims(cmd)
    self.cur_blend = blend
  }
}

///|
fn Renderer2D::flush_prims(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
) -> Unit raise @rhi.RhiError {
  let count = self.prim_cursor - self.prim_batch_start
  if count <= 0 || self.active_w <= 0 || self.active_h <= 0 {
    self.prim_batch_start = self.prim_cursor
    return
  }
  let pipe = self.prim_pipe_for(self.has_stencil_clip, self.cur_blend)
  cmd.bind_pipeline(pipe)
  if self.has_stencil_clip {
    cmd.set_stencil_reference(128)
  }
  cmd.bind_storage(
    pipe,
    0,
    self.active_prim_ssbo,
    self.active_prim_slot_base,
    self.max_prims * PRIM_BYTES,
  )
  cmd.bind_storage(
    pipe,
    1,
    self.grad_ssbo,
    self.slot_stop_base(),
    self.max_stops * STOP_BYTES,
  )
  // Inline color-filter matrices (binding 2); prim instances index by slot.
  cmd.bind_storage(
    pipe,
    2,
    self.cfmat_ssbo,
    self.slot_cfmat_base(),
    CFMAT_SLOTS * CFMAT_BYTES,
  )
  // Atlas pages: multi-page atlases rebind the active page texture per batch
  // (multi-slot routing); single-page atlases always bind page 0.
  let bind_atlas = fn(pipe : @rhi.Pipeline, slot : Int, atlas : DynamicAtlas, page : Int) raise @rhi.RhiError {
    match atlas.page_texture_or0(page) {
      Some(tex) => cmd.bind_texture(pipe, slot, tex, self.sampler)
      None => ()
    }
  }
  bind_atlas(pipe, 0, self.glyph_cache.atlas, self.cur_glyph_page)
  bind_atlas(pipe, 1, self.color_atlas, self.cur_color_page)
  bind_atlas(pipe, 2, self.glyph_cache.msdf_atlas, self.cur_msdf_page)
  match self.bindless_heap {
    Some(heap) => cmd.bind_bindless_heap(pipe, heap, 1)
    None => ()
  }
  let fw = Float::from_int(self.active_w)
  let fh = Float::from_int(self.active_h)
  let (cx, cy, cw, ch, rtl, rtr, rbr, rbl) = match self.cur_clip_rrect {
    Some(rr) =>
      (rr.rect.x, rr.rect.y, rr.rect.width, rr.rect.height, rr.tl, rr.tr, rr.br, rr.bl)
    None =>
      (
        (0.0 : Float),
        (0.0 : Float),
        (-1.0 : Float),
        (-1.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
      )
  }
  cmd.push_constants_floats(pipe, [
    fw,
    fh,
    (1.0 : Float) / fw,
    (1.0 : Float) / fh,
    cx,
    cy,
    cw,
    ch,
    rtl,
    rtr,
    rbr,
    rbl,
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
  ], 0)
  // Clipping is applied per instance in the fragment shader, so the hardware
  // scissor stays at the full target and batches survive rect-clip changes.
  // One upload per batch instead of one per primitive.
  self.active_prim_ssbo.upload_floats(
    self.prim_batch_scratch,
    self.active_prim_slot_base + self.prim_batch_start * PRIM_BYTES,
    count * PRIM_FLOATS,
  )
  self.upload_bytes = self.upload_bytes + count * PRIM_BYTES
  cmd.set_scissor(0, 0, self.active_w, self.active_h)
  self.prim_draw_count = self.prim_draw_count + 1
  cmd.draw_instanced(6, count, 0, self.prim_batch_start)
  self.prim_batch_start = self.prim_cursor
}

///|
/// Point the glyph-atlas page binding at `page`, flushing the active prim
/// batch when the page differs. Prims are batched per (page, sampler) tuple
/// so a multi-page glyph atlas costs one extra draw call per page switch.
fn Renderer2D::set_glyph_page(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  page : Int,
) -> Unit raise @rhi.RhiError {
  if page != self.cur_glyph_page {
    self.flush_prims(cmd)
    self.cur_glyph_page = page
  }
}

///|
fn Renderer2D::set_color_page(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  page : Int,
) -> Unit raise @rhi.RhiError {
  if page != self.cur_color_page {
    self.flush_prims(cmd)
    self.cur_color_page = page
  }
}

///|
fn Renderer2D::set_msdf_page(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  page : Int,
) -> Unit raise @rhi.RhiError {
  if page != self.cur_msdf_page {
    self.flush_prims(cmd)
    self.cur_msdf_page = page
  }
}

///|
///|
/// The frame's command buffer; available between `reset_frame_state` and the
/// end of frame submission.
fn Renderer2D::active_cmd(self : Renderer2D) -> @rhi.CommandBuffer {
  match self.frame_cmd {
    Some(c) => c
    None => abort("Renderer2D: no active command buffer")
  }
}

///|
/// Lazily build (and cache) the pipeline for a runtime-effect draw. Keyed by
/// (effect id, blend index, color format, stencil-clip flag); advanced blend
/// modes degrade to SrcOver because they have no fixed-function spelling.
fn Renderer2D::runtime_pipe_for(
  self : Renderer2D,
  inst : RuntimeShaderInstance,
  clip : Bool,
) -> @rhi.Pipeline raise @rhi.RhiError {
  let bundle = inst.effect.bundle()
  let blend = if self.cur_blend.is_hardware_blended() {
    self.cur_blend
  } else {
    BlendMode2D::SrcOver
  }
  let fi = color_format_index(self.cur_color_format)
  let clip_bit : UInt64 = if clip { 1UL } else { 0UL }
  let key = inst.effect.id() * 4096UL + fi.to_uint64() * 128UL + blend.index().to_uint64() * 2UL + clip_bit
  match self.runtime_pipes.get(key) {
    Some(p) => return p
    None => ()
  }
  let desc = if clip {
    @rhi.PipelineDesc::from_spirv(
      spv_filter_pass_vert,
      bundle.spv_frag,
      blend_mode=blend.to_rhi(),
      blend_state?=blend.to_blend_state(),
      cull_mode=@rhi.CullMode::None,
      color_format=self.cur_color_format,
      depth_format=@rhi.TextureFormat::Depth24Stencil8,
      stencil=self.st_test_clip,
    )
  } else {
    @rhi.PipelineDesc::from_spirv(
      spv_filter_pass_vert,
      bundle.spv_frag,
      blend_mode=blend.to_rhi(),
      blend_state?=blend.to_blend_state(),
      cull_mode=@rhi.CullMode::None,
      color_format=self.cur_color_format,
      depth_format=@rhi.TextureFormat::Depth24Stencil8,
    )
  }
  let desc2 = match self.dev.shader_language() {
    @rhi.ShaderLanguage::Wgsl => {
      let swapped = desc.with_wgsl(wgsl_advanced_blend_vert, bundle.wgsl_frag)
      { ..swapped, layout: bundle.binding_layout }
    }
    @rhi.ShaderLanguage::Dxil => { ..desc, vert: dxil_filter_pass_vert, frag: bundle.dxil_frag }
    @rhi.ShaderLanguage::Msl =>
      { ..desc, vert: msl_filter_pass_vert, frag: msl_string_to_words(bundle.msl_frag) }
    _ => desc
  }
  let pipe = self.dev.create_graphics_pipeline(desc2)
  self.runtime_pipes[key] = pipe
  pipe
}

///|
/// Dedicated texture for a runtime-effect child image (separate from the
/// bindless promotion cache: runtime pipelines sample fixed slots).
fn Renderer2D::ensure_runtime_child_texture(
  self : Renderer2D,
  img : Image2D,
) -> @rhi.Texture? raise @rhi.RhiError {
  match img.texture {
    Some(tex) => return Some(tex)
    None => ()
  }
  if img.width <= 0 || img.height <= 0 || img.pixels.length() == 0 {
    return None
  }
  match self.runtime_child_tex.get(img.id) {
    Some(tex) => return Some(tex)
    None => ()
  }
  let fmt = if img.srgb {
    @rhi.TextureFormat::RGBA8Srgb
  } else {
    @rhi.TextureFormat::RGBA8
  }
  let tex = self.dev.create_texture_format(
    img.width,
    img.height,
    fmt,
    image_upload_pixels(img),
  )
  self.runtime_child_tex[img.id] = tex
  Some(tex)
}

///|
/// Draw one runtime-effect quad covering `rect` (prim-local space). The
/// vertex stage is the shared `filter_pass.vert`; the fragment stage comes
/// from the effect's AOT bundle. Uniforms ride a per-frame ring buffer and
/// child textures bind to slots 0..3.
///
/// Restrictions (documented in runtime_effect.mbt): the active transform must
/// be axis-aligned, and rounded corners are not masked (the effect covers the
/// bounding rect). Degenerate cases fall back to a solid fill with the paint
/// colour.
fn Renderer2D::draw_runtime_quad(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  inst : RuntimeShaderInstance,
  rect : Rect,
  paint : Paint,
) -> Unit raise @rhi.RhiError {
  let m = self.cur_transform.concat(inst.local_matrix)
  let inv_ok = match m.invert() {
    Some(_) => true
    None => false
  }
  if !self.cur_transform.is_axis_aligned() ||
    self.cur_transform.has_perspective() ||
    !inv_ok {
      // Solid fallback: emit a plain fill prim.
      let solid = { ..paint, shader: None }
      let sh = self.resolve_shader_base(solid)
      self.emit_prim(
        cmd,
        rect.x,
        rect.y,
        rect.width,
        rect.height,
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        paint.color,
        Color::transparent(),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        sh.grad_type,
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
      )
      return
    }
  self.flush_prims(cmd)
  let clip = self.has_stencil_clip
  let pipe = self.runtime_pipe_for(inst, clip)
  cmd.bind_pipeline(pipe)
  if clip {
    cmd.set_stencil_reference(128)
  }
  // Instance uniforms through the per-frame ring.
  let bundle = inst.effect.bundle()
  let ub = bundle.uniform_bytes
  if ub > 0 {
    let slot = (self.active_slot % 2) * RUNTIME_UBO_SLOT
    let aligned = (ub + 255) / 256 * 256
    if self.runtime_ubo_cursor + aligned > RUNTIME_UBO_SLOT {
      self.runtime_ubo_cursor = 0
    }
    let offset = slot + self.runtime_ubo_cursor
    self.runtime_ubo.upload_floats(inst.uniforms, offset, inst.uniforms.length())
    self.upload_bytes = self.upload_bytes + ub
    self.runtime_ubo_cursor = self.runtime_ubo_cursor + aligned
    cmd.bind_uniform(pipe, 0, self.runtime_ubo, offset, ub)
  }
  // Child textures, slot k -> texture binding k (sampler_base + k).
  for k = 0; k < inst.child_images.length(); k = k + 1 {
    match self.ensure_runtime_child_texture(inst.child_images[k]) {
      Some(tex) => cmd.bind_texture(pipe, k, tex, self.sampler)
      None => ()
    }
  }
  // Push block (filter_pass.vert FilterPC, 24 floats):
  //   dst_rect = axis-aligned screen bbox of the transformed rect (normalized)
  //   uv0      = inv(local_matrix) mapped rect corners -> v_uv0 (frag coord)
  //   params   = (target_w, target_h)
  let fw = Float::from_int(self.active_w)
  let fh = Float::from_int(self.active_h)
  let scr = self.cur_transform.map_rect(rect)
  let lx0 = rect.x
  let ly0 = rect.y
  let lx1 = rect.right()
  let ly1 = rect.bottom()
  let c0 = m.map_point(Point::new(lx0, ly0))
  let c1 = m.map_point(Point::new(lx1, ly1))
  cmd.push_constants_floats(
    pipe,
    [
      scr.x / fw,
      scr.y / fh,
      scr.width / fw,
      scr.height / fh,
      c0.x,
      c0.y,
      c1.x,
      c1.y,
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      fw,
      fh,
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
    ],
    0,
  )
  cmd.set_scissor(
    self.cur_scissor.x.to_int(),
    self.cur_scissor.y.to_int(),
    self.cur_scissor.width.to_int(),
    self.cur_scissor.height.to_int(),
  )
  cmd.draw_instanced(6, 1, 0, 0)
  self.prim_draw_count = self.prim_draw_count + 1
}

///|
/// Replay entry for a Runtime shader on rect-ish prims. Falls back to the
/// ordinary prim path when the paint carries no runtime shader.
fn Renderer2D::maybe_draw_runtime(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  paint : Paint,
  rect : Rect,
) -> Bool raise @rhi.RhiError {
  match paint.shader {
    Some(Shader2D::Runtime(inst)) => {
      self.draw_runtime_quad(cmd, inst, rect, paint)
      true
    }
    _ => false
  }
}

///|
fn Renderer2D::flush_atlas_uploads(self : Renderer2D) -> Unit raise @rhi.RhiError {
  self.glyph_cache.atlas.flush_uploads()
  self.glyph_cache.msdf_atlas.flush_uploads()
  self.color_atlas.flush_uploads()
  self.coverage_atlas.flush_uploads()
}

///|
pub fn Renderer2D::dedicated_image_count(self : Renderer2D) -> Int {
  self.image_tex.length()
}

///|
pub fn Renderer2D::path_batch_count(self : Renderer2D) -> Int {
  self.path_batch_count
}

///|
pub fn Renderer2D::prim_draw_count(self : Renderer2D) -> Int {
  self.prim_draw_count
}

///|
///|
// Enable/disable the CPU coverage path (useful for A/B quality comparisons
// against MSAA).
pub fn Renderer2D::set_coverage_enabled(self : Renderer2D, enabled : Bool) -> Unit {
  self.coverage_enabled = enabled
}

///|
pub fn Renderer2D::stats(self : Renderer2D) -> RenderStats {
  {
    draw_calls: self.prim_draw_count,
    path_passes: self.path_batch_count,
    prims: self.prim_total,
    upload_bytes: self.upload_bytes,
    glyph_entries: self.glyph_cache.entry_count(),
    image_entries: self.uploaded_images.length() + self.image_tex.length(),
    atlas_resets: self.glyph_cache.atlas_reset_count(),
    atlas_overflows: self.glyph_cache.atlas_overflow_count(),
    plot_evictions: self.glyph_cache.plot_eviction_count(),
    atlas_full_resets: self.glyph_cache.full_reset_count(),
    coverage_draws: self.coverage_draws,
    coverage_entries: self.coverage_count,
    sdf_glyphs: self.glyph_cache.sdf_count(),
    msdf_glyphs: self.glyph_cache.msdf_count(),
    pass_nodes: self.graph_passes,
    entities: self.graph_entities,
    elided_layers: self.graph_elided,
    culled_passes: self.graph_culled,
    reordered_entities: self.graph_reordered,
  }
}

///|
// Compact single-line summary suitable for a debug/performance overlay.
pub fn Renderer2D::set_msdf_enabled(self : Renderer2D, enabled : Bool) -> Unit {
  self.glyph_cache.set_msdf_enabled(enabled)
}

///|
pub fn Renderer2D::set_msdf_min_size(self : Renderer2D, size : Float) -> Unit {
  self.glyph_cache.set_msdf_min_size(size)
}

///|
pub fn RenderStats::summary(self : RenderStats) -> String {
  "draws \{self.draw_calls} | passes \{self.path_passes} | prims \{self.prims} | coverage \{self.coverage_draws} | uploads \{self.upload_bytes}B | glyphs \{self.glyph_entries} (sdf \{self.sdf_glyphs}) | atlas resets \{self.atlas_resets}/\{self.atlas_overflows} | entity passes \{self.pass_nodes} (elided \{self.elided_layers}, culled \{self.culled_passes})"
}

///|
pub fn RenderStats::to_json(self : RenderStats) -> String {
  "{\"draws\":\{self.draw_calls},\"path_passes\":\{self.path_passes},\"prims\":\{self.prims},\"uploads\":\{self.upload_bytes},\"glyphs\":\{self.glyph_entries},\"sdf_glyphs\":\{self.sdf_glyphs},\"msdf_glyphs\":\{self.msdf_glyphs},\"atlas_images\":\{self.image_entries},\"atlas_resets\":\{self.atlas_resets},\"atlas_overflows\":\{self.atlas_overflows},\"coverage_draws\":\{self.coverage_draws},\"coverage_entries\":\{self.coverage_entries},\"pass_nodes\":\{self.pass_nodes},\"entities\":\{self.entities},\"elided_layers\":\{self.elided_layers},\"culled_passes\":\{self.culled_passes},\"reordered_entities\":\{self.reordered_entities}}"
}

///|
// The Tier-1 shaders expect straight-alpha texels and premultiply them at
// output (`rgb * a`). Convert premultiplied input back to straight alpha on
// upload so both encodings render identically.
fn unpremultiply_rgba(pixels : Bytes, w : Int, h : Int) -> Bytes {
  let n = w * h * 4
  if n <= 0 || pixels.length() < n {
    return pixels
  }
  let out = Array::make(n, (0 : Byte))
  for i = 0; i < n; i = i + 4 {
    let a = pixels[i + 3].to_int()
    if a == 0 {
      out[i] = (0 : Byte)
      out[i + 1] = (0 : Byte)
      out[i + 2] = (0 : Byte)
    } else {
      let r = pixels[i].to_int() * 255 / a
      let g = pixels[i + 1].to_int() * 255 / a
      let b = pixels[i + 2].to_int() * 255 / a
      out[i] = (if r > 255 { 255 } else { r }).to_byte()
      out[i + 1] = (if g > 255 { 255 } else { g }).to_byte()
      out[i + 2] = (if b > 255 { 255 } else { b }).to_byte()
    }
    out[i + 3] = pixels[i + 3]
  }
  Bytes::from_array(out)
}

///|
fn image_upload_pixels(img : Image2D) -> Bytes {
  if img.premultiplied && img.pixels.length() > 0 {
    unpremultiply_rgba(img.pixels, img.width, img.height)
  } else {
    img.pixels
  }
}

///|
// Promote a large image into its own mipmapped texture so minified draws are
// properly filtered. Only used when the device supports bindless sampling; the
// returned tex_id is forwarded to the shader via extra0. Returns None to fall
// back to the shared atlas (texture-backed images, small images, or no
// bindless).
fn Renderer2D::ensure_image_texture(
  self : Renderer2D,
  img : Image2D,
) -> (Int, Int, Int)? raise @rhi.RhiError {
  match self.bindless_heap {
    None => return None
    Some(_) => ()
  }
  if img.width < 64 || img.height < 64 || img.pixels.length() == 0 {
    return None
  }
  match self.image_tex.get(img.id) {
    Some(e) => return Some((e.tex_id, e.width, e.height))
    None => ()
  }
  // Keep the bindless table bounded; excess images fall back to the atlas.
  if self.image_tex.length() >= 64 {
    return None
  }
  let fmt = if img.srgb {
    @rhi.TextureFormat::RGBA8Srgb
  } else {
    @rhi.TextureFormat::RGBA8
  }
  let tex = self.dev.create_texture_mipmapped(
    img.width,
    img.height,
    fmt,
    image_upload_pixels(img),
  )
  let heap = self.bindless_heap.unwrap()
  let tex_id = heap.register_texture(tex, self.mip_sampler)
  self.image_tex[img.id] = { tex, tex_id, width: img.width, height: img.height }
  Some((tex_id, img.width, img.height))
}

///|
fn Renderer2D::ensure_image_uv(
  self : Renderer2D,
  img : Image2D,
) -> (Float, Float, Float, Float) raise @rhi.RhiError {
  match self.uploaded_images.get(img.id) {
    Some(uv) => {
      // Plot-level eviction check: an evicted plot fails its generation and
      // forces a re-upload instead of sampling stale overlapping pixels.
      match self.uploaded_image_locs.get(img.id) {
        Some(loc) => {
          if self.color_atlas.touch(loc) {
            self.set_color_page(self.active_cmd(), loc.page_index)
            return uv
          }
          let _ = self.uploaded_images.remove(img.id)
          let _ = self.uploaded_image_locs.remove(img.id)
        }
        None => return uv
      }
    }
    None => ()
  }
  let pixels = if img.pixels.length() > 0 {
    image_upload_pixels(img)
  } else {
    match img.texture {
      Some(tex) => {
        let raw = tex.readback()
        Bytes::from_array(raw[:])
      }
      None => b""
    }
  }
  if img.width <= 0 || img.height <= 0 || pixels.length() == 0 {
    return ((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float))
  }
  // An image larger than the atlas page can never fit; skip resetting for it.
  if img.width > self.color_atlas.width || img.height > self.color_atlas.height {
    return ((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float))
  }
  match self.color_atlas.alloc_and_upload_loc(img.width, img.height, pixels) {
    Some((loc, ax, ay, _, _)) => {
      let uv = self.color_atlas.uv_rect(ax, ay, img.width, img.height)
      self.uploaded_images[img.id] = uv
      self.uploaded_image_locs[img.id] = loc
      self.set_color_page(self.active_cmd(), loc.page_index)
      uv
    }
    None => {
      // Nothing fits even after plot eviction: reclaim the whole color atlas
      // once and retry. Every cached image UV becomes invalid, so clear the
      // cache to force re-upload instead of silently sampling stale regions.
      self.color_atlas.reset()
      self.uploaded_images.clear()
      self.uploaded_image_locs.clear()
      match self.color_atlas.alloc_and_upload_loc(img.width, img.height, pixels) {
        Some((loc, ax, ay, _, _)) => {
          let uv = self.color_atlas.uv_rect(ax, ay, img.width, img.height)
          self.uploaded_images[img.id] = uv
          self.uploaded_image_locs[img.id] = loc
          self.set_color_page(self.active_cmd(), loc.page_index)
          uv
        }
        None => ((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float))
      }
    }
  }
}

///|
fn Renderer2D::upload_path_verts(
  self : Renderer2D,
  verts : Array[Float],
) -> (Int, Int) raise @rhi.RhiError {
  let n_verts = verts.length() / 2
  let avail = self.max_path_verts - self.path_cursor
  let use_verts = if n_verts > avail { avail } else { n_verts }
  if use_verts <= 0 {
    return (0, 0)
  }
  let n_floats = use_verts * 2
  for i = 0; i < n_floats; i = i + 1 {
    self.path_scratch[i] = verts[i]
  }
  let start_vert = self.path_cursor
  let byte_off = self.slot_path_base() + start_vert * PATH_VERT_BYTES
  self.path_vbuf.upload_floats(self.path_scratch, byte_off, n_floats)
  self.upload_bytes = self.upload_bytes + n_floats * 4
  self.path_cursor = start_vert + use_verts
  (start_vert, use_verts)
}

///|
// Upload an analytic-AA mesh (4-float vertices + triangle indices) and return
// its vertex and index ranges. The mesh is all-or-nothing: a partial upload
// would draw a truncated shape, so an overflow skips the draw instead.
fn Renderer2D::upload_aa_mesh(
  self : Renderer2D,
  verts : Array[Float],
  indices : Array[Int],
) -> (Int, Int, Int, Int) raise @rhi.RhiError {
  let n_verts = verts.length() / AA_VERT_FLOATS
  if n_verts <= 0 || indices.length() < 3 {
    return (0, 0, 0, 0)
  }
  if n_verts > self.max_path_verts - self.aa_cursor ||
    indices.length() > self.max_path_verts * 4 - self.aa_index_cursor {
    return (0, 0, 0, 0)
  }
  let n_floats = verts.length()
  for i = 0; i < n_floats; i = i + 1 {
    self.aa_scratch[i] = verts[i]
  }
  let start_vert = self.aa_cursor
  self.aa_vbuf.upload_floats(
    self.aa_scratch,
    self.slot_aa_base() + start_vert * AA_VERT_BYTES,
    n_floats,
  )
  self.upload_bytes = self.upload_bytes + n_floats * 4
  self.aa_cursor = start_vert + n_verts
  let n_indices = indices.length()
  for i = 0; i < n_indices; i = i + 1 {
    self.aa_index_scratch[i] = indices[i].to_uint()
  }
  let start_index = self.aa_index_cursor
  self.aa_ibuf.upload_uint32(
    self.aa_index_scratch,
    self.slot_aa_index_base() + start_index * 4,
    n_indices,
  )
  self.upload_bytes = self.upload_bytes + n_indices * 4
  self.aa_index_cursor = start_index + n_indices
  (start_vert, n_verts, start_index, n_indices)
}

///|
// Upload fill-patch instances (12 floats each) and return the instance range.
fn Renderer2D::upload_fill_patches(
  self : Renderer2D,
  patches : Array[FillPatch],
) -> (Int, Int) raise @rhi.RhiError {
  let n = patches.length()
  let avail = MAX_FILL_PATCHES - self.patch_cursor
  let use_patches = if n > avail { avail } else { n }
  if use_patches <= 0 {
    return (0, 0)
  }
  let floats = pack_fill_patch_floats(patches)
  let n_floats = use_patches * FILL_PATCH_FLOATS
  for i = 0; i < n_floats; i = i + 1 {
    self.patch_scratch[i] = floats[i]
  }
  let start = self.patch_cursor
  let byte_off = self.slot_patch_base() + start * FILL_PATCH_BYTES
  self.curve_inst_vbuf.upload_floats(self.patch_scratch, byte_off, n_floats)
  self.upload_bytes = self.upload_bytes + n_floats * 4
  self.patch_cursor = start + use_patches
  (start, use_patches)
}

///|
fn path_cover_pc(
  w : Int,
  h : Int,
  paint : Paint,
) -> FixedArray[Float] {
  let fw = Float::from_int(w)
  let fh = Float::from_int(h)
  let mut c0 = paint.color
  let mut c1 = paint.color
  let mut gtype = (0.0 : Float)
  let mut tile = (0.0 : Float)
  let mut gp0 = (0.0 : Float)
  let mut gp1 = (0.0 : Float)
  let mut gp2 = (0.0 : Float)
  let mut gp3 = (0.0 : Float)
  match paint.shader {
    Some(Shader2D::Solid(col)) => c0 = col
    Some(Shader2D::LinearGradient(p0, p1, stops, t)) => {
      gtype = (1.0 : Float)
      tile = tile_mode_float(t)
      gp0 = p0.x
      gp1 = p0.y
      gp2 = p1.x
      gp3 = p1.y
      if stops.length() > 0 { c0 = stops[0].color }
      if stops.length() > 1 { c1 = stops[stops.length() - 1].color } else { c1 = c0 }
    }
    Some(Shader2D::RadialGradient(center, radius, stops, t)) => {
      gtype = (2.0 : Float)
      tile = tile_mode_float(t)
      gp0 = center.x
      gp1 = center.y
      gp2 = radius
      if stops.length() > 0 { c0 = stops[0].color }
      if stops.length() > 1 { c1 = stops[stops.length() - 1].color } else { c1 = c0 }
    }
    _ => ()
  }
  [
    fw,
    fh,
    (1.0 : Float) / fw,
    (1.0 : Float) / fh,
    c0.r,
    c0.g,
    c0.b,
    c0.a,
    c1.r,
    c1.g,
    c1.b,
    c1.a,
    gp0,
    gp1,
    gp2,
    gp3,
    gtype,
    tile,
    (0.0 : Float),
    (0.0 : Float),
  ]
}

///|
fn stroke_cap_code(c : StrokeCap) -> Int {
  match c {
    StrokeCap::Butt => 0
    StrokeCap::Round => 1
    StrokeCap::Square => 2
  }
}

///|
fn stroke_join_code(j : StrokeJoin) -> Int {
  match j {
    StrokeJoin::Miter => 0
    StrokeJoin::Round => 1
    StrokeJoin::Bevel => 2
  }
}

///|
fn verts_bounds(verts : Array[Float]) -> Rect {
  let n = verts.length()
  if n < 2 {
    return Rect::zero()
  }
  let mut minx = verts[0]
  let mut miny = verts[1]
  let mut maxx = verts[0]
  let mut maxy = verts[1]
  let mut i = 2
  while i + 1 < n {
    let x = verts[i]
    let y = verts[i + 1]
    if x < minx {
      minx = x
    }
    if x > maxx {
      maxx = x
    }
    if y < miny {
      miny = y
    }
    if y > maxy {
      maxy = y
    }
    i = i + 2
  }
  Rect::new(minx, miny, maxx - minx, maxy - miny)
}

///|
fn translate_mesh(
  verts : Array[Float],
  bounds : Rect,
  xf : Matrix3,
) -> (Array[Float], Rect) {
  if xf.tx == (0.0 : Float) && xf.ty == (0.0 : Float) {
    return (verts, bounds)
  }
  let n = verts.length()
  let out = Array::make(n, (0.0 : Float))
  let mut i = 0
  while i + 1 < n {
    out[i] = verts[i] + xf.tx
    out[i + 1] = verts[i + 1] + xf.ty
    i = i + 2
  }
  (out, bounds.offset(xf.tx, xf.ty))
}

///|
// Evict the least-recently-used cached path variant. Only runs on insertion
// once the cache is at capacity, so the O(entries) scan stays off the hot path.
fn Renderer2D::evict_oldest_path(self : Renderer2D) -> Unit {
  let mut oldest_pid = 0
  let mut oldest_idx = -1
  let mut oldest_frame = self.frame_idx + 1
  for pid, arr in self.path_cache {
    for i = 0; i < arr.length(); i = i + 1 {
      if arr[i].last_frame < oldest_frame {
        oldest_frame = arr[i].last_frame
        oldest_pid = pid
        oldest_idx = i
      }
    }
  }
  if oldest_idx < 0 {
    return
  }
  match self.path_cache.get(oldest_pid) {
    Some(arr) => {
      let _ = arr.remove(oldest_idx)
      if arr.length() == 0 {
        let _ = self.path_cache.remove(oldest_pid)
      }
      self.path_cache_count = self.path_cache_count - 1
    }
    None => ()
  }
}

///|
fn Renderer2D::tessellate_fill_cached(
  self : Renderer2D,
  path : Path,
  xf : Matrix3,
) -> (Array[Float], Rect) {
  let pid = path.id().to_int()
  let aq = (xf.a * (16.0 : Float)).to_int()
  let bq = (xf.b * (16.0 : Float)).to_int()
  let cq = (xf.c * (16.0 : Float)).to_int()
  let dq = (xf.d * (16.0 : Float)).to_int()
  let arr = match self.path_cache.get(pid) {
    Some(a) => a
    None => []
  }
  let mut hit : CachedPathMesh? = None
  for e in arr {
    if e.aq == aq && e.bq == bq && e.cq == cq && e.dq == dq && e.wq == -1 {
      e.last_frame = self.frame_idx
      hit = Some(e)
    }
  }
  match hit {
    Some(_) => self.path_cache_hits = self.path_cache_hits + 1
    None => self.path_cache_misses = self.path_cache_misses + 1
  }
  let (base_verts, base_bounds) = match hit {
    Some(e) => (e.verts, e.bounds)
    None => {
      if self.path_cache_count >= 256 {
        self.evict_oldest_path()
      }
      let linear_xf = Matrix3::{
        ..xf,
        tx: (0.0 : Float),
        ty: (0.0 : Float),
      }
      let (verts, bounds) = tessellate_fill_fan(path, linear_xf)
      arr.push({
        aq,
        bq,
        cq,
        dq,
        wq: -1,
        cap: 0,
        join: 0,
        mq: 0,
        verts,
        idx: [],
        bounds,
        last_frame: self.frame_idx,
      })
      self.path_cache[pid] = arr
      self.path_cache_count = self.path_cache_count + 1
      (verts, bounds)
    }
  }
  translate_mesh(base_verts, base_bounds, xf)
}

///|
// Same cache discipline as `tessellate_fill_cached`, but for the 4-float
// analytic-AA stream: geometry is built translation-free and only x/y move.
fn Renderer2D::tessellate_convex_aa_cached(
  self : Renderer2D,
  path : Path,
  xf : Matrix3,
) -> (Array[Float], Array[Int], Rect) {
  let pid = path.id().to_int()
  let aq = (xf.a * (16.0 : Float)).to_int()
  let bq = (xf.b * (16.0 : Float)).to_int()
  let cq = (xf.c * (16.0 : Float)).to_int()
  let dq = (xf.d * (16.0 : Float)).to_int()
  let arr = match self.path_cache.get(pid) {
    Some(a) => a
    None => []
  }
  // `wq == -2` tags an analytic-AA mesh so the fill/stroke entries (whose `wq`
  // is -1 or a quantized width) never collide with it.
  let mut hit : CachedPathMesh? = None
  for e in arr {
    if e.aq == aq && e.bq == bq && e.cq == cq && e.dq == dq && e.wq == -2 {
      e.last_frame = self.frame_idx
      hit = Some(e)
    }
  }
  match hit {
    Some(_) => self.path_cache_hits = self.path_cache_hits + 1
    None => self.path_cache_misses = self.path_cache_misses + 1
  }
  let (base_verts, base_idx, base_bounds) = match hit {
    Some(e) => (e.verts, e.idx, e.bounds)
    None => {
      if self.path_cache_count >= 256 {
        self.evict_oldest_path()
      }
      let linear_xf = Matrix3::{
        ..xf,
        tx: (0.0 : Float),
        ty: (0.0 : Float),
      }
      // The fringe must stay ~0.5 device px wide at any zoom, so the inset is
      // expressed in local units by dividing by the CTM row norms. `min` covers
      // non-uniform scales; the mesh is rebuilt per scale bucket anyway.
      let sx = @tmath.sqrt(xf.a * xf.a + xf.b * xf.b)
      let sy = @tmath.sqrt(xf.c * xf.c + xf.d * xf.d)
      let s = @tmath.min_f(sx, sy)
      let feather = if s > (1.0e-4 : Float) {
        (0.5 : Float) / s
      } else {
        (0.5 : Float)
      }
      let (mesh, mesh_idx, bounds) = match tessellate_convex_aa(
        path,
        linear_xf,
        feather~,
      ) {
        Some(m) => (m.vertices, m.indices, m.bounds)
        None => ([], [], Rect::zero())
      }
      arr.push({
        aq,
        bq,
        cq,
        dq,
        wq: -2,
        cap: 0,
        join: 0,
        mq: 0,
        verts: mesh,
        idx: mesh_idx,
        bounds,
        last_frame: self.frame_idx,
      })
      self.path_cache[pid] = arr
      self.path_cache_count = self.path_cache_count + 1
      (mesh, mesh_idx, bounds)
    }
  }
  if xf.tx == (0.0 : Float) && xf.ty == (0.0 : Float) {
    return (base_verts, base_idx, base_bounds)
  }
  let n = base_verts.length()
  let out = Array::make(n, (0.0 : Float))
  let mut i = 0
  while i + 3 < n {
    out[i] = base_verts[i] + xf.tx
    out[i + 1] = base_verts[i + 1] + xf.ty
    out[i + 2] = base_verts[i + 2]
    out[i + 3] = base_verts[i + 3]
    i = i + 4
  }
  (out, base_idx, Rect::new(
    base_bounds.x + xf.tx,
    base_bounds.y + xf.ty,
    base_bounds.width,
    base_bounds.height,
  ))
}

///|
fn Renderer2D::tessellate_stroke_cached(
  self : Renderer2D,
  path : Path,
  xf : Matrix3,
  paint : Paint,
) -> Array[Float] {
  let pid = path.id().to_int()
  let aq = (xf.a * (16.0 : Float)).to_int()
  let bq = (xf.b * (16.0 : Float)).to_int()
  let cq = (xf.c * (16.0 : Float)).to_int()
  let dq = (xf.d * (16.0 : Float)).to_int()
  let wq = @tmath.max_f(
    (0.0 : Float),
    paint.stroke_width * (16.0 : Float) + (0.5 : Float),
  ).to_int()
  let cap = stroke_cap_code(paint.stroke_cap)
  let join = stroke_join_code(paint.stroke_join)
  let mq = @tmath.max_f(
    (0.0 : Float),
    paint.stroke_miter * (4.0 : Float) + (0.5 : Float),
  ).to_int()
  let arr = match self.path_cache.get(pid) {
    Some(a) => a
    None => []
  }
  let mut hit : CachedPathMesh? = None
  for e in arr {
    if e.aq == aq &&
      e.bq == bq &&
      e.cq == cq &&
      e.dq == dq &&
      e.wq == wq &&
      e.cap == cap &&
      e.join == join &&
      e.mq == mq {
      e.last_frame = self.frame_idx
      hit = Some(e)
    }
  }
  match hit {
    Some(_) => self.path_cache_hits = self.path_cache_hits + 1
    None => self.path_cache_misses = self.path_cache_misses + 1
  }
  let base_verts = match hit {
    Some(e) => e.verts
    None => {
      if self.path_cache_count >= 256 {
        self.evict_oldest_path()
      }
      let linear_xf = Matrix3::{
        ..xf,
        tx: (0.0 : Float),
        ty: (0.0 : Float),
      }
      let verts = tessellate_stroke(
        path,
        linear_xf,
        Float::from_int(wq) * (0.0625 : Float),
        paint.stroke_cap,
        paint.stroke_join,
        Float::from_int(mq) * (0.25 : Float),
      )
      arr.push({
        aq,
        bq,
        cq,
        dq,
        wq,
        cap,
        join,
        mq,
        verts,
        idx: [],
        bounds: verts_bounds(verts),
        last_frame: self.frame_idx,
      })
      self.path_cache[pid] = arr
      self.path_cache_count = self.path_cache_count + 1
      verts
    }
  }
  if xf.tx == (0.0 : Float) && xf.ty == (0.0 : Float) {
    return base_verts
  }
  let n = base_verts.length()
  let out = Array::make(n, (0.0 : Float))
  let mut i = 0
  while i + 1 < n {
    out[i] = base_verts[i] + xf.tx
    out[i + 1] = base_verts[i + 1] + xf.ty
    i = i + 2
  }
  out
}

///|
fn Renderer2D::draw_path_raw(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  path : Path,
  paint : Paint,
  xf : Matrix3,
  target_w : Int,
  target_h : Int,
  use_msaa : Bool,
) -> Unit raise @rhi.RhiError {
  let fw = Float::from_int(target_w)
  let fh = Float::from_int(target_h)
  // Fast-Path A: a single convex NonZero contour has no overlapping fan
  // triangles, so it can be shaded directly without the stencil pass. The mesh
  // carries its own 1px feather ring, so this is one draw call with analytic AA
  // and no MSAA requirement. Skipped when a stencil clip is active (the cover
  // pipeline is what applies the clip there) and for shaders the cover program
  // does not evaluate (sweep/image patterns).
  let convex_direct = paint.style == PaintStyle::Fill &&
    paint.anti_alias &&
    path.fill_rule() == FillRule::NonZero &&
    !self.has_stencil_clip &&
    !xf.has_perspective() &&
    (match paint.shader {
      None => true
      Some(Shader2D::Solid(_)) => true
      Some(Shader2D::LinearGradient(_, _, _, _)) => true
      Some(Shader2D::RadialGradient(_, _, _, _)) => true
      _ => false
    }) &&
    path.is_convex()
  if convex_direct {
    let (verts, idx, _) = self.tessellate_convex_aa_cached(path, xf)
    let (vstart, _, istart, icnt) = self.upload_aa_mesh(verts, idx)
    if icnt >= 3 {
      let pipe = if use_msaa {
        match self.convex_aa_msaa_pipe {
          Some(p) => p
          None => self.convex_aa_pipe
        }
      } else {
        self.convex_aa_pipe
      }
      cmd.bind_pipeline(pipe)
      cmd.bind_vertex(0, self.aa_vbuf, self.slot_aa_base())
      cmd.bind_index(self.aa_ibuf, @rhi.IndexType::Uint32, self.slot_aa_index_base())
      cmd.push_constants_floats(pipe, path_cover_pc(target_w, target_h, paint), 0)
      cmd.draw_indexed_full(icnt, 1, istart, vstart, 0)
    }
    return
  }
  if paint.style == PaintStyle::Fill || paint.style == PaintStyle::StrokeAndFill {
    let (verts, bounds) = self.tessellate_fill_cached(path, xf)
    let (vstart, vcnt) = self.upload_path_verts(verts)
    if vcnt >= 3 {
      let l = bounds.x
      let t = bounds.y
      let r = bounds.right()
      let b = bounds.bottom()
      let (cstart, ccnt) = self.upload_path_verts([l, t, r, t, r, b, l, t, r, b, l, b])
      let st_pipe = if use_msaa {
        match path.fill_rule() {
          FillRule::NonZero => self.stencil_nz_msaa_pipe.unwrap()
          FillRule::EvenOdd => self.stencil_eo_msaa_pipe.unwrap()
        }
      } else {
        match path.fill_rule() {
          FillRule::NonZero => self.stencil_nz_pipe
          FillRule::EvenOdd => self.stencil_eo_pipe
        }
      }
      // Fast-Path B: curved paths write their stencil from GPU patches, so the
      // CPU never refines a curve. Straight-only paths stay on the cached fan,
      // which is already exact and cheaper to upload.
      let mut used_patches = false
      if path.has_curves() {
        let patches = pack_fill_patches(path, xf)
        if patches.length() > 0 && patches.length() <= MAX_FILL_PATCHES {
          let (istart, icnt) = self.upload_fill_patches(patches)
          if icnt > 0 {
            // The patch stencil pass runs on its own pipeline: same stencil
            // ops as the fan, but a curve-evaluating vertex stage with the
            // (template, instance) vertex layout and the wider push block.
            let curve_pipe = if use_msaa {
              match path.fill_rule() {
                FillRule::NonZero =>
                  match self.curve_stencil_nz_msaa_pipe {
                    Some(p) => p
                    None => self.curve_stencil_nz_pipe
                  }
                FillRule::EvenOdd =>
                  match self.curve_stencil_eo_msaa_pipe {
                    Some(p) => p
                    None => self.curve_stencil_eo_pipe
                  }
              }
            } else {
              match path.fill_rule() {
                FillRule::NonZero => self.curve_stencil_nz_pipe
                FillRule::EvenOdd => self.curve_stencil_eo_pipe
              }
            }
            used_patches = true
            let spans = fill_patch_spans(patches)
            let tpl_verts = fill_patch_template_vertices(spans)
            // The template stores integer sample indices; `1/spans` maps the
            // drawn prefix onto exactly t = [0, 1].
            let inv_spans = (1.0 : Float) / Float::from_int(spans)
            cmd.bind_pipeline(curve_pipe)
            cmd.bind_vertex(0, self.curve_tpl_vbuf, 0)
            cmd.bind_vertex(
              1,
              self.curve_inst_vbuf,
              self.slot_patch_base() + istart * FILL_PATCH_BYTES,
            )
            cmd.push_constants_floats(
              curve_pipe,
              [
                fw,
                fh,
                (1.0 : Float) / fw,
                (1.0 : Float) / fh,
                inv_spans,
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
              ],
              0,
            )
            cmd.draw_instanced(tpl_verts, icnt, 0, 0)
          }
        }
      }
      if !used_patches {
        cmd.bind_pipeline(st_pipe)
        cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
        cmd.push_constants_floats(st_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
        cmd.draw_instanced(vcnt, 1, vstart, 0)
      }

      let cov_pipe = if use_msaa {
        self.path_cover_msaa_pipe.unwrap()
      } else if self.has_stencil_clip {
        self.path_cover_clip_pipe
      } else {
        self.path_cover_pipe
      }
      cmd.bind_pipeline(cov_pipe)
      cmd.set_stencil_reference(if !use_msaa && self.has_stencil_clip { 128 } else { 0 })
      cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
      cmd.push_constants_floats(cov_pipe, path_cover_pc(target_w, target_h, paint), 0)
      cmd.draw_instanced(ccnt, 1, cstart, 0)
    }
  }
  if paint.style == PaintStyle::Stroke || paint.style == PaintStyle::StrokeAndFill {
    let verts = self.tessellate_stroke_cached(path, xf, paint)
    let (vstart, vcnt) = self.upload_path_verts(verts)
    if vcnt >= 3 {
      let spipe = if use_msaa {
        self.stroke_msaa_pipe.unwrap()
      } else if self.has_stencil_clip {
        self.stroke_clip_pipe
      } else {
        self.stroke_pipe
      }
      cmd.bind_pipeline(spipe)
      if !use_msaa && self.has_stencil_clip {
        cmd.set_stencil_reference(128)
      }
      cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
      cmd.push_constants_floats(spipe, path_cover_pc(target_w, target_h, paint), 0)
      cmd.draw_instanced(vcnt, 1, vstart, 0)
    }
  }
}

///|
fn Renderer2D::evict_oldest_coverage(self : Renderer2D) -> Unit {
  let mut oldest_pid = 0
  let mut oldest_idx = -1
  let mut oldest_frame = self.frame_idx + 1
  for pid, arr in self.coverage_cache {
    for i = 0; i < arr.length(); i = i + 1 {
      if arr[i].last_frame < oldest_frame {
        oldest_frame = arr[i].last_frame
        oldest_pid = pid
        oldest_idx = i
      }
    }
  }
  if oldest_idx < 0 {
    return
  }
  match self.coverage_cache.get(oldest_pid) {
    Some(arr) => {
      let _ = arr.remove(oldest_idx)
      if arr.length() == 0 {
        let _ = self.coverage_cache.remove(oldest_pid)
      }
      self.coverage_count = self.coverage_count - 1
    }
    None => ()
  }
}

///|
fn Renderer2D::coverage_for(
  self : Renderer2D,
  path : Path,
  xf : Matrix3,
) -> CachedCoverage? raise @rhi.RhiError {
  if self.coverage_tex_id < 0 {
    // Fallback path stores coverage in the glyph atlas, so glyph compaction
    // invalidates coverage UVs too.
    let gen = self.glyph_cache.generation()
    if gen != self.coverage_generation {
      self.coverage_cache.clear()
      self.coverage_count = 0
      self.coverage_generation = gen
    }
  }
  let pid = path.id().to_int()
  let aq = (xf.a * (16.0 : Float)).to_int()
  let bq = (xf.b * (16.0 : Float)).to_int()
  let cq = (xf.c * (16.0 : Float)).to_int()
  let dq = (xf.d * (16.0 : Float)).to_int()
  let txq = (xf.tx * (16.0 : Float)).to_int()
  let tyq = (xf.ty * (16.0 : Float)).to_int()
  let rule = match path.fill_rule() {
    FillRule::NonZero => 0
    FillRule::EvenOdd => 1
  }
  let arr = match self.coverage_cache.get(pid) {
    Some(a) => a
    None => []
  }
  let mut hit : CachedCoverage? = None
  for e in arr {
    if e.aq == aq &&
      e.bq == bq &&
      e.cq == cq &&
      e.dq == dq &&
      e.txq == txq &&
      e.tyq == tyq &&
      e.rule == rule {
      // Validate the hosting plot; an evicted plot forces re-rasterization.
      let mut alive = true
      match e.loc {
        Some(loc) => {
          let atlas = if e.tex_id >= 0 {
            self.coverage_atlas
          } else {
            self.glyph_cache.atlas
          }
          if atlas.touch(loc) == false {
            alive = false
          }
        }
        None => ()
      }
      if alive {
        e.last_frame = self.frame_idx
        hit = Some(e)
      }
    }
  }
  match hit {
    Some(e) => return Some(e)
    None => ()
  }
  let bmp = match rasterize_coverage(path, xf) {
    Some(b) => b
    None => return None
  }
  if self.coverage_count >= 512 {
    self.evict_oldest_coverage()
  }
  let mut cleared = false
  let (u0, v0, u1, v1, tex_id, loc) = if self.coverage_tex_id >= 0 {
    let first = self.coverage_atlas.alloc_and_upload_loc(
      bmp.width,
      bmp.height,
      bmp.pixels,
      padding=1,
    )
    let placed = match first {
      Some(_) => first
      None => {
        // Dedicated atlas full: reset it and drop all cached coverage UVs.
        self.coverage_atlas.reset()
        self.coverage_cache.clear()
        self.coverage_count = 0
        self.coverage_atlas_generation = self.coverage_atlas_generation + 1
        cleared = true
        self.coverage_atlas.alloc_and_upload_loc(
          bmp.width,
          bmp.height,
          bmp.pixels,
          padding=1,
        )
      }
    }
    match placed {
      Some((loc2, ax, ay, _pw, _ph)) => {
        // The coverage quad spans the inner bitmap exactly, so the UV rect
        // must exclude the transparent upload padding (unlike glyph quads,
        // which sample padding for subpixel positioning).
        let (a, b, c, d) = self.coverage_atlas.uv_rect(ax, ay, bmp.width, bmp.height)
        (a, b, c, d, self.coverage_tex_id, Some(loc2))
      }
      None => return None
    }
  } else {
    match self.glyph_cache.alloc_coverage(
      bmp.width,
      bmp.height,
      bmp.pixels,
    ) {
      Some((loc2, a, b, c, d)) => (a, b, c, d, -1, Some(loc2))
      None => return None
    }
  }
  let e : CachedCoverage = {
    aq,
    bq,
    cq,
    dq,
    txq,
    tyq,
    rule,
    u0,
    v0,
    u1,
    v1,
    x: bmp.origin_x,
    y: bmp.origin_y,
    w: bmp.width,
    h: bmp.height,
    tex_id,
    loc,
    last_frame: self.frame_idx,
  }
  if cleared {
    self.coverage_cache[pid] = [e]
    self.coverage_count = 1
  } else {
    arr.push(e)
    self.coverage_cache[pid] = arr
    self.coverage_count = self.coverage_count + 1
  }
  Some(e)
}

///|
fn Renderer2D::evict_oldest_color_glyph(self : Renderer2D) -> Unit {
  let mut oldest_key = 0
  let mut oldest_idx = -1
  let mut oldest_frame = self.frame_idx + 1
  for k, arr in self.color_glyphs {
    for i = 0; i < arr.length(); i = i + 1 {
      if arr[i].last_frame < oldest_frame {
        oldest_frame = arr[i].last_frame
        oldest_key = k
        oldest_idx = i
      }
    }
  }
  if oldest_idx < 0 {
    return
  }
  match self.color_glyphs.get(oldest_key) {
    Some(arr) => {
      let _ = arr.remove(oldest_idx)
      if arr.length() == 0 {
        let _ = self.color_glyphs.remove(oldest_key)
      }
      self.color_glyph_count = self.color_glyph_count - 1
    }
    None => ()
  }
}

///|
// Decode a CBDT color glyph and cache its RGBA bitmap in the color atlas.
fn Renderer2D::color_glyph_for(
  self : Renderer2D,
  font : FontFace,
  cp : Int,
  size : Float,
) -> CachedColorGlyph? raise @rhi.RhiError {
  let q4 = (size * (4.0 : Float) + (0.5 : Float)).to_int()
  let key = font.id()
  let arr = match self.color_glyphs.get(key) {
    Some(a) => a
    None => []
  }
  for e in arr {
    if e.font_id == key && e.cp == cp && e.q4 == q4 {
      // Validate the hosting plot; eviction forces a re-decode below.
      let mut alive = true
      match e.loc {
        Some(loc) => if self.color_atlas.touch(loc) == false {
          alive = false
        }
        None => ()
      }
      if alive {
        e.last_frame = self.frame_idx
        self.set_color_page(self.active_cmd(), e.page)
        return Some(e)
      }
    }
  }
  let (cb, img) = match font.color_glyph(cp, size, decoder?=self.png_decoder) {
    Some(v) => v
    None => return None
  }
  if img.width <= 0 || img.height <= 0 || img.rgba.length() < img.width * img.height * 4 {
    return None
  }
  if self.color_glyph_count >= 256 {
    self.evict_oldest_color_glyph()
  }
  let mut placed = self.color_atlas.alloc_and_upload_loc(
    img.width,
    img.height,
    img.rgba,
    padding=1,
  )
  let mut cleared = false
  match placed {
    Some(_) => ()
    None => {
      self.color_atlas.reset()
      self.color_glyphs.clear()
      self.color_glyph_count = 0
      self.uploaded_images.clear()
      self.uploaded_image_locs.clear()
      self.color_atlas_gen = self.color_atlas.generation()
      cleared = true
      placed = self.color_atlas.alloc_and_upload_loc(
        img.width,
        img.height,
        img.rgba,
        padding=1,
      )
    }
  }
  let (loc, tx, ty) = match placed {
    Some((loc, ax, ay, _, _)) => (loc, ax, ay)
    None => return None
  }
  let (u0, v0, u1, v1) = self.color_atlas.uv_rect(
    tx,
    ty,
    img.width,
    img.height,
  )
  let e : CachedColorGlyph = {
    font_id: key,
    cp,
    q4,
    uv0: u0,
    uv1: v0,
    uv2: u1,
    uv3: v1,
    width: cb.width,
    height: cb.height,
    bearing_x: cb.bearing_x,
    bearing_y: cb.bearing_y,
    ppem: cb.ppem,
    page: loc.page_index,
    loc: Some(loc),
    last_frame: self.frame_idx,
  }
  if cleared {
    self.color_glyphs[key] = [e]
    self.color_glyph_count = 1
  } else {
    arr.push(e)
    self.color_glyphs[key] = arr
    self.color_glyph_count = self.color_glyph_count + 1
  }
  Some(e)
}

///|
// Draw a solid fill through the CPU coverage atlas. Returns false when the
// path is too large or could not be allocated (caller falls back to MSAA).
fn Renderer2D::try_draw_coverage(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  path : Path,
  paint : Paint,
) -> Bool raise @rhi.RhiError {
  if path.is_empty() {
    return false
  }
  let e = match self.coverage_for(path, self.cur_transform) {
    Some(e) => e
    None => return false
  }
  self.coverage_draws = self.coverage_draws + 1
  let saved = self.cur_transform
  self.cur_transform = Matrix3::identity()
  self.set_blend(cmd, paint.blend_mode)
  self.emit_prim(
    cmd,
    Float::from_int(e.x),
    Float::from_int(e.y),
    Float::from_int(e.w),
    Float::from_int(e.h),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    paint.color,
    Color::transparent(),
    e.u0,
    e.v0,
    e.u1,
    e.v1,
    (0.0 : Float),
    (-1.5 : Float),
    (6.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    extra0=Float::from_int(e.tex_id),
  )
  self.cur_transform = saved
  true
}

///|
// Map a Paint color filter onto the layer's color-matrix path. Any affine
// chain (matrix / constant blend / luma / lerp, incl. merged Compose) folds
// into one 4x5 matrix; non-affine leaves (Table, gamma) stay `None` and are
// evaluated by the filter pass instead.
fn color_filter_matrix(cf : ColorFilter) -> FixedArray[Float]? {
  cf.as_matrix()
}

///|
fn Renderer2D::vert_pipe_for(
  self : Renderer2D,
  fi : Int,
  has_clip : Bool,
) -> @rhi.Pipeline raise @rhi.RhiError {
  let idx = fi * 2 + (if has_clip { 1 } else { 0 })
  match self.vert_pipes[idx] {
    Some(p) => p
    None => {
      let fmt = match fi {
        0 => @rhi.TextureFormat::RGBA8
        1 => @rhi.TextureFormat::BGRA8
        2 => @rhi.TextureFormat::RGBA8Srgb
        _ => @rhi.TextureFormat::BGRA8Srgb
      }
      let layout = @rhi.VertexBufferLayout::new(VERT_BYTES, [
        @rhi.VertexAttribute::new(0, @rhi.VertexFormat::Float2, 0),
        @rhi.VertexAttribute::new(1, @rhi.VertexFormat::Float4, 8),
        @rhi.VertexAttribute::new(2, @rhi.VertexFormat::Float2, 24),
      ])
      let pipe = self.dev.create_graphics_pipeline(
        prefer_wgsl(
          self.dev,
          @rhi.PipelineDesc::from_spirv(
            spv_vertices_vert,
            spv_vertices_frag,
            blend_mode=@rhi.BlendMode::Premultiplied,
            cull_mode=@rhi.CullMode::None,
            color_format=fmt,
            depth_format=@rhi.TextureFormat::Depth24Stencil8,
            stencil?=if has_clip { Some(self.st_test_clip) } else { None },
            vertex_layouts=[layout],
          ),
          wgsl_vertices_vert,
          wgsl_vertices_frag,
          layout=vertices_layout(),
        ),
      )
      self.vert_pipes[idx] = Some(pipe)
      pipe
    }
  }
}

///|
fn Renderer2D::draw_vertices_gpu(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  vertices : Array[Vertex2D],
  indices : Array[Int],
  _paint : Paint,
  image : Image2D?,
) -> Unit raise @rhi.RhiError {
  let n_in = vertices.length()
  if n_in < 3 || self.active_w <= 0 || self.active_h <= 0 {
    return
  }
  let avail = MAX_VERTS_PER_FRAME - self.vert_cursor
  if avail < 3 {
    return
  }
  let n = if n_in > avail { avail } else { n_in }
  let mut i = 0
  while i < n {
    let v = vertices[i]
    let p = self.cur_transform.map_point({ x: v.x, y: v.y })
    let o = i * VERT_FLOATS
    self.vert_scratch[o] = p.x
    self.vert_scratch[o + 1] = p.y
    self.vert_scratch[o + 2] = v.color.r
    self.vert_scratch[o + 3] = v.color.g
    self.vert_scratch[o + 4] = v.color.b
    self.vert_scratch[o + 5] = v.color.a
    self.vert_scratch[o + 6] = v.u
    self.vert_scratch[o + 7] = v.v
    i = i + 1
  }
  let vbase = self.slot_vert_base() + self.vert_cursor * VERT_BYTES
  self.vert_vbuf.upload_floats(
    self.vert_scratch,
    vbase,
    n * VERT_FLOATS,
  )
  let idx_avail = MAX_INDICES_PER_FRAME - self.vert_index_cursor
  let idx_want = if indices.length() == 0 { n } else { indices.length() }
  let idx_count = if idx_want > idx_avail { idx_avail } else { idx_want }
  if idx_count < 3 {
    return
  }
  let mut k = 0
  while k < idx_count {
    let src = if indices.length() == 0 { k } else { indices[k] }
    let safe = if src < 0 || src >= n { 0 } else { src }
    self.vert_index_scratch[k] = safe.reinterpret_as_uint()
    k = k + 1
  }
  let ibase = self.slot_index_base() + self.vert_index_cursor * 4
  self.vert_ibuf.upload_uint32(
    self.vert_index_scratch,
    ibase,
    idx_count,
  )
  self.vert_cursor = self.vert_cursor + n
  self.vert_index_cursor = self.vert_index_cursor + idx_count
  let (use_tex, u0, v0, u1, v1) = match image {
    Some(img) => {
      let (a, b, c, d) = self.ensure_image_uv(img)
      if c > a && d > b {
        ((1.0 : Float), a, b, c, d)
      } else {
        ((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float))
      }
    }
    None =>
      ((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float))
  }
  let fi = color_format_index(self.cur_color_format)
  let pipe = self.vert_pipe_for(fi, self.has_stencil_clip)
  cmd.bind_pipeline(pipe)
  if self.has_stencil_clip {
    cmd.set_stencil_reference(128)
  }
  cmd.bind_vertex(0, self.vert_vbuf, vbase)
  cmd.bind_index(self.vert_ibuf, @rhi.IndexType::Uint32, ibase)
  cmd.bind_texture(pipe, 0, self.color_atlas.texture().unwrap(), self.sampler)
  let fw = Float::from_int(self.active_w)
  let fh = Float::from_int(self.active_h)
  cmd.push_constants_floats(pipe, [
    fw,
    fh,
    (1.0 : Float) / fw,
    (1.0 : Float) / fh,
    u0,
    v0,
    u1,
    v1,
    use_tex,
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
  ], 0)
  cmd.draw_indexed(idx_count, 1)
}

///|
fn Renderer2D::draw_path_gpu(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  path : Path,
  paint : Paint,
) -> Unit raise @rhi.RhiError {
  self.flush_prims(cmd)
  let use_msaa = paint.anti_alias && self.msaa_supported
  let has_filter = match paint.image_filter {
    Some(_) => true
    None => false
  }
  if use_msaa || has_filter {
    let raw_bounds = self.cur_transform.map_rect(path.bounds()).inflate(paint.stroke_width + (4.0 : Float))
    let clipped = raw_bounds.intersect(self.cur_scissor)
    if clipped.is_empty() {
      return
    }
    let bx = clipped.x.floor()
    let by = clipped.y.floor()
    let bw = @tmath.max_f((1.0 : Float), (clipped.right().ceil() - bx)).to_int()
    let bh = @tmath.max_f((1.0 : Float), (clipped.bottom().ceil() - by)).to_int()
    let otex = self.active_tex.unwrap()
    let ods = self.active_ds.unwrap()
    let ow = self.active_w
    let oh = self.active_h
    cmd.end_render_pass()

    let local_xf = Matrix3::{
      ..self.cur_transform,
      tx: self.cur_transform.tx - bx,
      ty: self.cur_transform.ty - by,
    }
    let (res_col, res_ds) = self.rt_pool.acquire(
      bw,
      bh,
      with_depth_stencil=!use_msaa,
      slot=self.active_rt_slot,
    )
    if use_msaa {
      let (msaa_col, msaa_ds_opt) = self.rt_pool.acquire(
        bw,
        bh,
        with_depth_stencil=true,
        samples=@rhi.SampleCount::X4,
        slot=self.active_rt_slot,
      )
      let msaa_ds = msaa_ds_opt.unwrap()
      cmd.render_pass(
        [
          @rhi.RenderTargetDesc::new(
            msaa_col.id(),
            load_op=@rhi.LoadOp::Clear,
            store_op=@rhi.StoreOp::DontCare,
            clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
            resolve_texture=res_col.id(),
          ),
        ],
        depth=
          @rhi.DepthTargetDesc::new(
            msaa_ds.id(),
            load_op=@rhi.LoadOp::Clear,
            store_op=@rhi.StoreOp::DontCare,
            stencil_load_op=@rhi.LoadOp::Clear,
            stencil_store_op=@rhi.StoreOp::DontCare,
            clear_stencil=0,
          )
        ,
  fn(pass) raise @rhi.RhiError {
        pass.set_viewport((0.0 : Float), (0.0 : Float), Float::from_int(msaa_col.width()), Float::from_int(msaa_col.height()))
        pass.set_scissor(0, 0, bw, bh)
        self.draw_path_raw(cmd, path, paint, local_xf, msaa_col.width(), msaa_col.height(), true)
      
  },
)
    } else {
      self.begin_target_pass(
        cmd,
        res_col,
        res_ds.unwrap(),
        res_col.width(),
        res_col.height(),
        @rhi.LoadOp::Clear,
        Color::transparent(),
        @rhi.LoadOp::Clear,
      )
      cmd.set_scissor(0, 0, bw, bh)
      self.draw_path_raw(cmd, path, paint, local_xf, res_col.width(), res_col.height(), false)
      cmd.end_render_pass()
    }

    let rw_f = Float::from_int(res_col.width())
    let rh_f = Float::from_int(res_col.height())
    let su1 = Float::from_int(bw) / rw_f
    let sv1 = Float::from_int(bh) / rh_f
    let dst_r = Rect::new(bx, by, Float::from_int(bw), Float::from_int(bh))

    match paint.image_filter {
      Some(ImageFilter::Blur(sx, sy, _, _)) => {
        let (btex, bbw, bbh) = self.run_blur_passes(
          cmd,
          res_col,
          bw,
          bh,
          sx,
          sy,
          src_u0=(0.0 : Float),
          src_v0=(0.0 : Float),
          src_u1=su1,
          src_v1=sv1,
        )
        self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
        let bu1 = Float::from_int(bbw) / Float::from_int(btex.width())
        let bv1 = Float::from_int(bbh) / Float::from_int(btex.height())
        self.composite_texture(cmd, btex, (0.0 : Float), (0.0 : Float), bu1, bv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect)
      }
      Some(ImageFilter::DropShadow(dx, dy, sx, sy, scol, shadow_only, _)) => {
        let (btex, bbw, bbh) = self.run_blur_passes(
          cmd,
          res_col,
          bw,
          bh,
          sx,
          sy,
          src_u0=(0.0 : Float),
          src_v0=(0.0 : Float),
          src_u1=su1,
          src_v1=sv1,
        )
        self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
        let bu1 = Float::from_int(bbw) / Float::from_int(btex.width())
        let bv1 = Float::from_int(bbh) / Float::from_int(btex.height())
        if shadow_only {
          self.composite_texture(cmd, btex, (0.0 : Float), (0.0 : Float), bu1, bv1, dst_r.offset(dx, dy), scol, paint.blend_mode, self.cur_clip_rrect, mode=(3.0 : Float))
        } else {
          self.composite_texture(cmd, btex, (0.0 : Float), (0.0 : Float), bu1, bv1, dst_r.offset(dx, dy), scol, paint.blend_mode, self.cur_clip_rrect, mode=(3.0 : Float))
          self.composite_texture(cmd, res_col, (0.0 : Float), (0.0 : Float), su1, sv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect)
        }
      }
      Some(ImageFilter::ColorFilterNode(cf, _)) =>
        match color_filter_matrix(cf) {
          Some(mat) => {
            self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
            self.composite_texture(cmd, res_col, (0.0 : Float), (0.0 : Float), su1, sv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect, mode=(2.0 : Float), color_matrix=mat)
          }
          None => {
            self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
            self.composite_texture(cmd, res_col, (0.0 : Float), (0.0 : Float), su1, sv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect)
          }
        }
      Some(_) => {
        // Other DAG nodes are evaluated by the layer path; the queue_path
        // fast path only handles the simple direct nodes.
        self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
        self.composite_texture(cmd, res_col, (0.0 : Float), (0.0 : Float), su1, sv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect)
      }
      None => {
        self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
        self.composite_texture(cmd, res_col, (0.0 : Float), (0.0 : Float), su1, sv1, dst_r, Color::white(), paint.blend_mode, self.cur_clip_rrect)
      }
    }
    return
  }
  cmd.set_scissor(
    self.cur_scissor.x.to_int(),
    self.cur_scissor.y.to_int(),
    self.cur_scissor.width.to_int(),
    self.cur_scissor.height.to_int(),
  )
  self.draw_path_raw(cmd, path, paint, self.cur_transform, self.active_w, self.active_h, false)
}

///|
fn Renderer2D::downsample_region(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : @rhi.Texture,
  src_w : Int,
  src_h : Int,
  src_u0 : Float,
  src_v0 : Float,
  src_u1 : Float,
  src_v1 : Float,
  dst_w : Int,
  dst_h : Int,
  tile? : TileMode = TileMode::Clamp,
) -> (@rhi.Texture, Int, Int) raise @rhi.RhiError {
  let (dst, _) = self.rt_pool.acquire(
    dst_w,
    dst_h,
    with_depth_stencil=false,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let dw = Float::from_int(dst.width())
  let dh = Float::from_int(dst.height())
  let fi = color_format_index(self.layer_color_format())
  let pipe = self.filter_pipe_for(FP_DOWNSAMPLE, fi)
  cmd.render_pass([
    @rhi.RenderTargetDesc::new(
      dst.id(),
      load_op=@rhi.LoadOp::Clear,
      store_op=@rhi.StoreOp::Store,
      clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
    ),
  ],
  fn(pass) {
    pass.set_viewport((0.0 : Float), (0.0 : Float), dw, dh)
    pass.set_scissor(0, 0, dst_w, dst_h)
    pass.bind_pipeline(pipe)
    pass.bind_texture(pipe, 0, src, self.sampler)
    pass.push_constants_floats(pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(dst_w) / dw,
      Float::from_int(dst_h) / dh,
      src_u0,
      src_v0,
      src_u1,
      src_v1,
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      Float::from_int(src_w),
      Float::from_int(src_h),
      (0.0 : Float),
      (8.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      Float::from_int(tile_mode_int(tile)),
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  
  },
)
  (dst, dst_w, dst_h)
}

///|
fn Renderer2D::run_blur_passes(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : @rhi.Texture,
  src_w : Int,
  src_h : Int,
  sx : Float,
  sy : Float,
  src_u0? : Float = (0.0 : Float),
  src_v0? : Float = (0.0 : Float),
  src_u1? : Float = (1.0 : Float),
  src_v1? : Float = (1.0 : Float),
  tile? : TileMode = TileMode::Clamp,
) -> (@rhi.Texture, Int, Int) raise @rhi.RhiError {
  // The embedded 9-tap kernel has sigma ~= 1.7 texels. Downsample by 2 until the
  // requested sigma is representable with a step <= 4 texels, so large-radius
  // blurs stay well sampled instead of becoming sparse and banded.
  let mut cur_tex = src
  let mut cur_w = src_w
  let mut cur_h = src_h
  let mut cu0 = src_u0
  let mut cv0 = src_v0
  let mut cu1 = src_u1
  let mut cv1 = src_v1
  let sigma = @tmath.max_f(@tmath.max_f(sx, sy), (0.01 : Float))
  let mut level = 0
  while level < 4 &&
    sigma / Float::from_int(1 << level) > (6.8 : Float) &&
    cur_w > 2 &&
    cur_h > 2 {
    let nw = if cur_w / 2 > 1 { cur_w / 2 } else { 1 }
    let nh = if cur_h / 2 > 1 { cur_h / 2 } else { 1 }
    let (ds, dw, dh) = self.downsample_region(
      cmd,
      cur_tex,
      cur_w,
      cur_h,
      cu0,
      cv0,
      cu1,
      cv1,
      nw,
      nh,
    )
    cur_tex = ds
    cur_w = dw
    cur_h = dh
    cu0 = (0.0 : Float)
    cv0 = (0.0 : Float)
    cu1 = Float::from_int(dw) / Float::from_int(ds.width())
    cv1 = Float::from_int(dh) / Float::from_int(ds.height())
    level = level + 1
  }
  let scale = Float::from_int(1 << level)
  let bw = if cur_w / 2 > 1 { cur_w / 2 } else { 1 }
  let bh = if cur_h / 2 > 1 { cur_h / 2 } else { 1 }
  let (tex_a, _) = self.rt_pool.acquire(bw, bh, with_depth_stencil=false, slot=self.active_rt_slot, color_format=self.layer_color_format())
  let (tex_b, _) = self.rt_pool.acquire(bw, bh, with_depth_stencil=false, slot=self.active_rt_slot, color_format=self.layer_color_format())
  let aw_f = Float::from_int(tex_a.width())
  let ah_f = Float::from_int(tex_a.height())
  let bw_norm = Float::from_int(bw) / aw_f
  let bh_norm = Float::from_int(bh) / ah_f
  let rad_x = @tmath.clamp_f(sx / scale / (1.7 : Float), (0.5 : Float), (4.0 : Float))
  let rad_y = @tmath.clamp_f(sy / scale / (1.7 : Float), (0.5 : Float), (4.0 : Float))
  let tile_code = Float::from_int(tile_mode_int(tile))
  let fi = color_format_index(self.layer_color_format())
  let blur_pipe = self.filter_pipe_for(FP_BLUR, fi)

  // Horizontal pass into tex_a. The tap step is expressed in content-normal
  // t units so the shader's tile remap stays inside the content rect.
  cmd.render_pass([
    @rhi.RenderTargetDesc::new(
      tex_a.id(),
      load_op=@rhi.LoadOp::Clear,
      store_op=@rhi.StoreOp::Store,
      clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
    ),
  ],
  fn(pass) {
    pass.set_viewport(0.0, 0.0, aw_f, ah_f)
    pass.set_scissor(0, 0, bw, bh)
    pass.bind_pipeline(blur_pipe)
    pass.bind_texture(blur_pipe, 0, cur_tex, self.sampler)
    pass.bind_storage(blur_pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(blur_pipe, [
      (0.0 : Float),
      (0.0 : Float),
      bw_norm,
      bh_norm,
      cu0,
      cv0,
      cu1,
      cv1,
      rad_x / Float::from_int(cur_tex.width()),
      (0.0 : Float),
      aw_f,
      (0.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      tile_code,
      (-1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  
  },
)

  // Vertical pass into tex_b
  let btex_w = Float::from_int(tex_b.width())
  let btex_h = Float::from_int(tex_b.height())
  cmd.render_pass([
    @rhi.RenderTargetDesc::new(
      tex_b.id(),
      load_op=@rhi.LoadOp::Clear,
      store_op=@rhi.StoreOp::Store,
      clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
    ),
  ],
  fn(pass) {
    pass.set_viewport(0.0, 0.0, btex_w, btex_h)
    pass.set_scissor(0, 0, bw, bh)
    pass.bind_pipeline(blur_pipe)
    pass.bind_texture(blur_pipe, 0, tex_a, self.sampler)
    pass.bind_storage(blur_pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(blur_pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(bw) / btex_w,
      Float::from_int(bh) / btex_h,
      (0.0 : Float),
      (0.0 : Float),
      bw_norm,
      bh_norm,
      (0.0 : Float),
      rad_y / ah_f,
      btex_w,
      (0.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      tile_code,
      (-1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  
  },
)

  (tex_b, bw, bh)
}

///|
fn Renderer2D::begin_target_pass(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  tex : @rhi.Texture,
  ds : @rhi.Texture,
  logical_w : Int,
  logical_h : Int,
  load_op : @rhi.LoadOp,
  clear_color : Color,
  stencil_load_op : @rhi.LoadOp,
) -> Unit raise @rhi.RhiError {
  cmd.begin_render_pass(
    [
      @rhi.RenderTargetDesc::new(
        tex.id(),
        load_op~,
        store_op=@rhi.StoreOp::Store,
        clear_color=clear_color.to_clear_color(),
      ),
    ],
    @rhi.DepthTargetDesc::new(
        ds.id(),
        load_op=@rhi.LoadOp::DontCare,
        store_op=@rhi.StoreOp::DontCare,
        stencil_load_op~,
        stencil_store_op=@rhi.StoreOp::Store,
        clear_stencil=0,
      )
    ,
  )
  cmd.set_viewport(
    (0.0 : Float),
    (0.0 : Float),
    Float::from_int(tex.width()),
    Float::from_int(tex.height()),
  )
  self.active_tex = Some(tex)
  self.active_ds = Some(ds)
  self.active_w = tex.width()
  self.active_h = tex.height()
  // Pipelines (prims and composites) are cached per target format; a 16F
  // layer pass must switch the active format for the duration of the pass.
  self.cur_color_format = tex.format()
  let _ = (logical_w, logical_h)
}

///|
fn Renderer2D::composite_texture(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : @rhi.Texture,
  src_u0 : Float,
  src_v0 : Float,
  src_u1 : Float,
  src_v1 : Float,
  dst_rect_px : Rect,
  tint : Color,
  blend_mode : BlendMode2D,
  clip_rrect : RRect?,
  mode? : Float = (1.0 : Float),
  color_matrix? : FixedArray[Float],
) -> Unit raise @rhi.RhiError {
  match color_matrix {
    Some(mat) =>
      if mat.length() >= 20 {
        self.color_mat_ssbo.upload_floats(mat, self.slot_cmat_base(), 20)
      }
    None => ()
  }
  // Advanced blend modes cannot ride a fixed-function pipeline. On the plain
  // composite path (the layer composite), suspend the pass, snapshot the
  // destination region and composite through the programmable pass. Rounded
  // clips and the shadow/color-matrix internals keep their hardware paths.
  if !blend_mode.is_hardware_blended() &&
    mode == (1.0 : Float) &&
    clip_rrect is None &&
    self.active_tex is Some(_) {
    self.composite_advanced(
      cmd,
      src,
      src_u0,
      src_v0,
      src_u1,
      src_v1,
      dst_rect_px,
      blend_mode,
      tint.a,
    )
    return
  }
  let fi = color_format_index(self.cur_color_format)
  let pipe = match blend_mode {
    BlendMode2D::DstIn => self.composite_ds_dstin_pipe
    BlendMode2D::SrcIn => self.composite_ds_srcin_pipe
    BlendMode2D::Multiply => self.composite_ds_mul_pipe
    BlendMode2D::Src => self.filter_pipe_for(FP_COMPOSITE_SRC, fi)
    _ => self.filter_pipe_for(FP_COMPOSITE, fi)
  }
  let aw_f = Float::from_int(self.active_w)
  let ah_f = Float::from_int(self.active_h)
  let (cx, cy, cw, ch, rtl, rtr, rbr, rbl) = match clip_rrect {
    Some(rr) =>
      (rr.rect.x, rr.rect.y, rr.rect.width, rr.rect.height, rr.tl, rr.tr, rr.br, rr.bl)
    None =>
      (
        (0.0 : Float),
        (0.0 : Float),
        (-1.0 : Float),
        (-1.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
        (0.0 : Float),
      )
  }
  cmd.set_scissor(
    self.cur_scissor.x.to_int(),
    self.cur_scissor.y.to_int(),
    self.cur_scissor.width.to_int(),
    self.cur_scissor.height.to_int(),
  )
  cmd.bind_pipeline(pipe)
  cmd.bind_texture(pipe, 0, src, self.sampler)
  cmd.bind_storage(pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
  cmd.push_constants_floats(pipe, [
    dst_rect_px.x / aw_f,
    dst_rect_px.y / ah_f,
    dst_rect_px.width / aw_f,
    dst_rect_px.height / ah_f,
    src_u0,
    src_v0,
    src_u1,
    src_v1,
    (0.0 : Float),
    (0.0 : Float),
    aw_f,
    mode,
    tint.r,
    tint.g,
    tint.b,
    tint.a,
    cx,
    cy,
    cw,
    ch,
    rtl,
    rtr,
    rbr,
    rbl,
  ], 0)
  cmd.draw(6, 1)
}

///|
// Queue an anti-aliased path for the shared MSAA batch, or draw it immediately
// when batching is not pixel-equivalent (filters, non-SrcOver, stencil clips).
fn Renderer2D::queue_path(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  path : Path,
  paint : Paint,
) -> Unit raise @rhi.RhiError {
  // Canvas bakes effects at record time, but a hand-built DisplayList can carry
  // the effect on the paint itself; resolve it here so both paths agree.
  let (path, paint) = match paint.path_effect {
    Some(effect) => (effect.apply(path), { ..paint, path_effect: None })
    None => (path, paint)
  }
  // Solid antialiased fills go through the CPU coverage atlas first; MSAA
  // remains the fallback for large paths, gradients, and filters.
  let solid_fill = paint.style == PaintStyle::Fill &&
    (match paint.shader {
      None => true
      _ => false
    })
  if self.coverage_enabled && solid_fill && paint.anti_alias {
    self.flush_path_batch(cmd)
    if self.try_draw_coverage(cmd, path, paint) {
      return
    }
  }
  let no_filter = match paint.image_filter {
    None => true
    Some(_) => false
  }
  let batchable = self.msaa_supported &&
    paint.anti_alias &&
    no_filter &&
    paint.blend_mode == BlendMode2D::SrcOver &&
    !self.has_stencil_clip
  if !batchable {
    self.flush_path_batch(cmd)
    self.draw_path_gpu(cmd, path, paint)
    return
  }
  let raw = self.cur_transform.map_rect(path.bounds()).inflate(paint.stroke_width + (2.0 : Float))
  let b = raw.intersect(self.cur_scissor)
  if b.is_empty() {
    return
  }
  if self.path_batch.length() >= 32 {
    self.flush_path_batch(cmd)
  }
  let mut union = b
  match self.path_batch_bounds {
    Some(prev) => {
      let merged = prev.union(b)
      let target_area = Float::from_int(self.active_w * self.active_h)
      let too_big = merged.width * merged.height > target_area * (0.5 : Float)
      if !prev.intersect(b).is_empty() || too_big {
        self.flush_path_batch(cmd)
      } else {
        union = merged
      }
    }
    None => ()
  }
  self.path_batch.push({ path, paint, transform: self.cur_transform })
  let next = match self.path_batch_bounds {
    Some(p) => p.union(b)
    None => union
  }
  self.path_batch_bounds = Some(next)
}

///|
fn Renderer2D::flush_path_batch(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
) -> Unit raise @rhi.RhiError {
  if self.path_batch.length() == 0 {
    self.path_batch_bounds = None
    return
  }
  let bounds = match self.path_batch_bounds {
    Some(b) => b
    None => {
      self.path_batch.clear()
      return
    }
  }
  self.path_batch_bounds = None
  let clipped = bounds.intersect(self.cur_scissor)
  let has_target = match (self.active_tex, self.active_ds) {
    (Some(_), Some(_)) => true
    _ => false
  }
  if clipped.is_empty() || !has_target {
    self.path_batch.clear()
    return
  }
  self.flush_prims(cmd)
  let bx = clipped.x.floor()
  let by = clipped.y.floor()
  let bw = @tmath.max_f((1.0 : Float), clipped.right().ceil() - bx).to_int()
  let bh = @tmath.max_f((1.0 : Float), clipped.bottom().ceil() - by).to_int()
  let otex = self.active_tex.unwrap()
  let ods = self.active_ds.unwrap()
  let ow = self.active_w
  let oh = self.active_h
  cmd.end_render_pass()
  let (res_col, _) = self.rt_pool.acquire(
    bw,
    bh,
    with_depth_stencil=false,
    slot=self.active_rt_slot,
  )
  let (msaa_col, msaa_ds_opt) = self.rt_pool.acquire(
    bw,
    bh,
    with_depth_stencil=true,
    samples=@rhi.SampleCount::X4,
    slot=self.active_rt_slot,
  )
  let msaa_ds = msaa_ds_opt.unwrap()
  self.path_batch_count = self.path_batch_count + 1
  cmd.render_pass(
    [
      @rhi.RenderTargetDesc::new(
        msaa_col.id(),
        load_op=@rhi.LoadOp::Clear,
        store_op=@rhi.StoreOp::DontCare,
        clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
        resolve_texture=res_col.id(),
      ),
    ],
    depth=
      @rhi.DepthTargetDesc::new(
        msaa_ds.id(),
        load_op=@rhi.LoadOp::Clear,
        store_op=@rhi.StoreOp::DontCare,
        stencil_load_op=@rhi.LoadOp::Clear,
        stencil_store_op=@rhi.StoreOp::DontCare,
        clear_stencil=0,
      )
    ,
  fn(pass) raise @rhi.RhiError {
    pass.set_viewport(
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(msaa_col.width()),
      Float::from_int(msaa_col.height()),
    )
    pass.set_scissor(0, 0, bw, bh)
    let count = self.path_batch.length()
    for i = 0; i < count; i = i + 1 {
      let pp = self.path_batch[i]
      let xf = pp.transform
      let local_xf = Matrix3::{
        ..xf,
        tx: xf.tx - bx,
        ty: xf.ty - by,
      }
      self.draw_path_raw(
        cmd,
        pp.path,
        pp.paint,
        local_xf,
        msaa_col.width(),
        msaa_col.height(),
        true,
      )
    }
    self.path_batch.clear()
  
  },
)
  self.begin_target_pass(
    cmd,
    otex,
    ods,
    ow,
    oh,
    @rhi.LoadOp::Load,
    Color::transparent(),
    @rhi.LoadOp::Load,
  )
  let rw = Float::from_int(res_col.width())
  let rh = Float::from_int(res_col.height())
  let su1 = Float::from_int(bw) / rw
  let sv1 = Float::from_int(bh) / rh
  let dst = Rect::new(bx, by, Float::from_int(bw), Float::from_int(bh))
  self.composite_texture(
    cmd,
    res_col,
    (0.0 : Float),
    (0.0 : Float),
    su1,
    sv1,
    dst,
    Color::white(),
    BlendMode2D::SrcOver,
    self.cur_clip_rrect,
  )
}

///|
// Rotate an A8 glyph bitmap around its center for text-on-path.
fn rotate_coverage(
  w : Int,
  h : Int,
  pixels : Bytes,
  angle : Float,
) -> (Int, Int, Bytes) {
  if w <= 0 || h <= 0 {
    return (0, 0, b"")
  }
  let c = @tmath.cos(angle)
  let s = @tmath.sin(angle)
  if @tmath.abs_f(s) < (0.001 : Float) && c > (0.0 : Float) {
    return (w, h, pixels)
  }
  let fw = Float::from_int(w)
  let fh = Float::from_int(h)
  let nw = @tmath.max_f(
    (1.0 : Float),
    (@tmath.abs_f(fw * c) + @tmath.abs_f(fh * s)).ceil(),
  ).to_int()
  let nh = @tmath.max_f(
    (1.0 : Float),
    (@tmath.abs_f(fw * s) + @tmath.abs_f(fh * c)).ceil(),
  ).to_int()
  let out = Array::make(nw * nh, (0 : Byte))
  let cx = fw * (0.5 : Float)
  let cy = fh * (0.5 : Float)
  let ox = Float::from_int(nw) * (0.5 : Float)
  let oy = Float::from_int(nh) * (0.5 : Float)
  for y = 0; y < nh; y = y + 1 {
    for x = 0; x < nw; x = x + 1 {
      let dx = Float::from_int(x) + (0.5 : Float) - ox
      let dy = Float::from_int(y) + (0.5 : Float) - oy
      let sx = dx * c + dy * s + cx
      let sy = -dx * s + dy * c + cy
      let ix = sx.floor().to_int()
      let iy = sy.floor().to_int()
      if ix >= 0 && ix < w && iy >= 0 && iy < h {
        out[y * nw + x] = pixels[iy * w + ix]
      }
    }
  }
  (nw, nh, Bytes::from_array(out))
}

///|
fn Renderer2D::replay_ops(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  dl : DisplayList,
) -> Unit raise @rhi.RhiError {
  for i = 0; i < dl.op_count(); i = i + 1 {
    self.replay_op(cmd, dl.op_at(i))
  }
}

///|
// Execute one op. Anti-aliased paths are queued into the shared MSAA batch;
// every other op first drains that batch so submission order is preserved.
fn Renderer2D::replay_op(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  op : DrawOp,
) -> Unit raise @rhi.RhiError {
  // Programmable blend modes never ride the fixed-function pipeline: the draw
  // renders into a tight offscreen and composites over a destination snapshot
  // (M3, design doc 4.2). Runs before the path branch so paths take the same
  // route.
  if op_blend_is_advanced(op) {
    self.replay_advanced_blend_op(cmd, op)
    return
  }
  match op {
    DrawOp::DrawPath(path, paint) => {
      self.queue_path(cmd, path, paint)
      return
    }
    _ => self.flush_path_batch(cmd)
  }
  match op {
      DrawOp::Clear(col) => {
        self.set_blend(cmd, BlendMode2D::SrcOver)
        let prev_xf = self.cur_transform
        self.cur_transform = Matrix3::identity()
        self.emit_prim(
          cmd,
          (0.0 : Float),
          (0.0 : Float),
          Float::from_int(self.active_w),
          Float::from_int(self.active_h),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          col,
          col,
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
        )
        self.cur_transform = prev_xf
        self.flush_prims(cmd)
      }
      DrawOp::Save =>
        self.state_stack.push({
          transform: self.cur_transform,
          scissor: self.cur_scissor,
          clip_rrect: self.cur_clip_rrect,
          has_stencil_clip: self.has_stencil_clip,
          is_layer: false,
          layer_paint: Paint::new(),
          layer_rect: Rect::zero(),
          layer_empty: false,
          outer_tex: None,
          outer_ds: None,
          outer_w: 0,
          outer_h: 0,
        })
      DrawOp::SaveLayer(bounds_opt, paint) => {
        self.flush_prims(cmd)
        let otex = self.active_tex
        let ods = self.active_ds
        let ow = self.active_w
        let oh = self.active_h
        let parent_xf = self.cur_transform
        let parent_scissor = self.cur_scissor
        // The layer only needs to cover the caller-provided bounds (when given)
        // intersected with the active scissor, instead of the whole scissor.
        let mapped = match bounds_opt {
          Some(b) => parent_xf.map_rect(b)
          None => parent_scissor
        }
        let clipped = mapped.intersect(parent_scissor)
        let empty = clipped.is_empty()
        let (lx, ly, lw, lh) = if empty {
          ((0.0 : Float), (0.0 : Float), (1.0 : Float), (1.0 : Float))
        } else {
          let x = clipped.x.floor()
          let y = clipped.y.floor()
          let w = @tmath.max_f((1.0 : Float), clipped.right().ceil() - x)
          let h = @tmath.max_f((1.0 : Float), clipped.bottom().ceil() - y)
          (x, y, w, h)
        }
        let layer_rect = if empty {
          Rect::zero()
        } else {
          Rect::new(lx, ly, lw, lh)
        }
        // Paint-level filters are independent of ImageFilter; map them onto
        // the layer filter path (Blend color filters remain unsupported).
        let effective_filter = match paint.image_filter {
          Some(f) => Some(f)
          None =>
            match paint.mask_filter {
              Some(MaskFilter::Blur(sx, sy, _)) =>
                Some(ImageFilter::Blur(sx, sy, TileMode::Clamp, None))
              None =>
                match paint.color_filter {
                  Some(cf) =>
                    match color_filter_matrix(cf) {
                      Some(m) => Some(ImageFilter::color_matrix(m))
                      // Non-affine chains (Table / gamma / blend-with-shader)
                      // evaluate through the filter DAG.
                      None => Some(ImageFilter::ColorFilterNode(cf, None))
                    }
                  None => None
                }
            }
        }
        let layer_paint = { ..paint, image_filter: effective_filter }
        self.state_stack.push({
          transform: parent_xf,
          scissor: parent_scissor,
          clip_rrect: self.cur_clip_rrect,
          has_stencil_clip: self.has_stencil_clip,
          is_layer: true,
          layer_paint,
          layer_rect,
          layer_empty: empty,
          outer_tex: otex,
          outer_ds: ods,
          outer_w: ow,
          outer_h: oh,
        })
        cmd.end_render_pass()
        let (ltex, lds_opt) = self.rt_pool.acquire(
          lw.to_int(),
          lh.to_int(),
          with_depth_stencil=true,
          slot=self.active_rt_slot,
          color_format=self.layer_color_format(),
        )
        let lds = lds_opt.unwrap()
        self.begin_target_pass(
          cmd,
          ltex,
          lds,
          ltex.width(),
          ltex.height(),
          @rhi.LoadOp::Clear,
          Color::transparent(),
          @rhi.LoadOp::Clear,
        )
        // Render layer content in layer-local coordinates so the bucket-padded
        // region stays empty and compositing only reads [0, lw] x [0, lh].
        self.cur_transform = parent_xf.concat(Matrix3::translate(-lx, -ly))
        self.cur_scissor = Rect::new((0.0 : Float), (0.0 : Float), lw, lh)
        self.has_stencil_clip = false
      }
      DrawOp::SaveBackdropLayer(bounds, filter) => {
        self.flush_prims(cmd)
        self.state_stack.push({
          transform: self.cur_transform,
          scissor: self.cur_scissor,
          clip_rrect: self.cur_clip_rrect,
          has_stencil_clip: self.has_stencil_clip,
          is_layer: false,
          layer_paint: Paint::new(),
          layer_rect: Rect::zero(),
          layer_empty: false,
          outer_tex: None,
          outer_ds: None,
          outer_w: 0,
          outer_h: 0,
        })
        let otex = self.active_tex.unwrap()
        let ods = self.active_ds.unwrap()
        let screen_r = self.cur_transform
          .map_rect(bounds)
          .intersect(self.cur_scissor)
        if !screen_r.is_empty() {
          cmd.end_render_pass()
          // Snapshot the backdrop region, then run the filter DAG over it.
          // The FilterInput::Backdrop root reads the snapshot as its source
          // graphic; the result replaces the region (Opaque blend) so filters
          // that shrink or hollow the backdrop stay correct.
          let (snap, sw, sh) = self.snapshot_region(cmd, otex, screen_r)
          let backdrop_src : FilterSource = {
            tex: snap,
            content: Rect::new((0.0 : Float), (0.0 : Float), screen_r.width, screen_r.height),
            u0: (0.0 : Float),
            v0: (0.0 : Float),
            u1: Float::from_int(sw) / Float::from_int(snap.width()),
            v1: Float::from_int(sh) / Float::from_int(snap.height()),
          }
          let out = self.eval_filter(cmd, filter, backdrop_src)
          self.begin_target_pass(
            cmd,
            otex,
            ods,
            otex.width(),
            otex.height(),
            @rhi.LoadOp::Load,
            Color::transparent(),
            @rhi.LoadOp::Load,
          )
          if !out.is_empty() {
            // The filtered backdrop lands at (out.content) in snapshot-local
            // space, i.e. offset by the snapshot's screen origin.
            let dst = out.content.offset(screen_r.x, screen_r.y)
            let clip = self.cur_clip_rrect
            self.composite_texture(
              cmd,
              out.tex,
              out.u0,
              out.v0,
              out.u1,
              out.v1,
              dst,
              Color::white(),
              BlendMode2D::Src,
              clip,
            )
          }
        }
      }
      DrawOp::Restore =>
        match self.state_stack.pop() {
          Some(st) => {
            if st.is_layer {
              self.flush_prims(cmd)
              let ltex = self.active_tex.unwrap()
              cmd.end_render_pass()
              let tex_w = Float::from_int(ltex.width())
              let tex_h = Float::from_int(ltex.height())
              let layer_w = st.layer_rect.width
              let layer_h = st.layer_rect.height
              let base_u1 = if tex_w > (0.0 : Float) { layer_w / tex_w } else { (0.0 : Float) }
              let base_v1 = if tex_h > (0.0 : Float) { layer_h / tex_h } else { (0.0 : Float) }
              let mut draw_tex = ltex
              let mut src_u1 = base_u1
              let mut src_v1 = base_v1
              let mut shadow_tex : @rhi.Texture? = None
              let mut shadow_u1 = (1.0 : Float)
              let mut shadow_v1 = (1.0 : Float)
              let mut dag_out_rect = Rect::new((0.0 : Float), (0.0 : Float), layer_w, layer_h)
              let mut dag_done = false
              if !st.layer_empty {
                // Complex DAG nodes (morphology, blends, arithmetic, crops,
                // transforms, compose chains) evaluate here, between passes.
                let is_simple = match st.layer_paint.image_filter {
                  Some(ImageFilter::Blur(_, _, _, _)) | Some(ImageFilter::DropShadow(_, _, _, _, _, _, _)) => true
                  Some(ImageFilter::ColorFilterNode(cf, _)) => color_filter_matrix(cf) is Some(_)
                  _ => false
                }
                if !is_simple {
                  match st.layer_paint.image_filter {
                    Some(f) => {
                      let s : FilterSource = {
                        tex: ltex,
                        content: Rect::new((0.0 : Float), (0.0 : Float), layer_w, layer_h),
                        u0: (0.0 : Float),
                        v0: (0.0 : Float),
                        u1: base_u1,
                        v1: base_v1,
                      }
                      let out = self.eval_filter(cmd, f, s)
                      draw_tex = out.tex
                      src_u1 = out.u1
                      src_v1 = out.v1
                      dag_out_rect = out.content
                      dag_done = true
                    }
                    None => ()
                  }
                }
              }
              if !st.layer_empty && !dag_done {
                match st.layer_paint.image_filter {
                  Some(ImageFilter::Blur(sx, sy, _, _)) => {
                    let (btex, bw, bh) = self.run_blur_passes(
                      cmd,
                      ltex,
                      layer_w.to_int(),
                      layer_h.to_int(),
                      sx,
                      sy,
                      src_u0=(0.0 : Float),
                      src_v0=(0.0 : Float),
                      src_u1=base_u1,
                      src_v1=base_v1,
                    )
                    draw_tex = btex
                    src_u1 = Float::from_int(bw) / Float::from_int(btex.width())
                    src_v1 = Float::from_int(bh) / Float::from_int(btex.height())
                  }
                  Some(ImageFilter::DropShadow(_, _, sx, sy, _, _, _)) => {
                    let (btex, bw, bh) = self.run_blur_passes(
                      cmd,
                      ltex,
                      layer_w.to_int(),
                      layer_h.to_int(),
                      sx,
                      sy,
                      src_u0=(0.0 : Float),
                      src_v0=(0.0 : Float),
                      src_u1=base_u1,
                      src_v1=base_v1,
                    )
                    shadow_tex = Some(btex)
                    shadow_u1 = Float::from_int(bw) / Float::from_int(btex.width())
                    shadow_v1 = Float::from_int(bh) / Float::from_int(btex.height())
                  }
                  _ => ()
                }
              }
              let otex = st.outer_tex.unwrap()
              let ods = st.outer_ds.unwrap()
              self.begin_target_pass(
                cmd,
                otex,
                ods,
                st.outer_w,
                st.outer_h,
                @rhi.LoadOp::Load,
                Color::transparent(),
                @rhi.LoadOp::Load,
              )
              self.cur_transform = st.transform
              self.cur_scissor = st.scissor
              self.cur_clip_rrect = st.clip_rrect
              self.has_stencil_clip = st.has_stencil_clip
              if !st.layer_empty {
                match (st.layer_paint.image_filter, shadow_tex) {
                  (Some(ImageFilter::DropShadow(dx, dy, _, _, scol, _, _)), Some(stex)) =>
                    self.composite_texture(
                      cmd,
                      stex,
                      (0.0 : Float),
                      (0.0 : Float),
                      shadow_u1,
                      shadow_v1,
                      st.layer_rect.offset(dx, dy),
                      scol,
                      st.layer_paint.blend_mode,
                      None,
                      mode=(3.0 : Float),
                    )
                  _ => ()
                }
                let dst = dag_out_rect.offset(st.layer_rect.x, st.layer_rect.y)
                match st.layer_paint.image_filter {
                  Some(ImageFilter::ColorFilterNode(cf, _)) =>
                    match color_filter_matrix(cf) {
                      Some(mat) =>
                        self.composite_texture(
                          cmd,
                          draw_tex,
                          (0.0 : Float),
                          (0.0 : Float),
                          src_u1,
                          src_v1,
                          dst,
                          st.layer_paint.color,
                          st.layer_paint.blend_mode,
                          None,
                          mode=(2.0 : Float),
                          color_matrix=mat,
                        )
                      None =>
                        self.composite_texture(
                          cmd,
                          draw_tex,
                          (0.0 : Float),
                          (0.0 : Float),
                          src_u1,
                          src_v1,
                          dst,
                          st.layer_paint.color,
                          st.layer_paint.blend_mode,
                          None,
                        )
                    }
                  _ =>
                    self.composite_texture(
                      cmd,
                      draw_tex,
                      (0.0 : Float),
                      (0.0 : Float),
                      src_u1,
                      src_v1,
                      dst,
                      st.layer_paint.color,
                      st.layer_paint.blend_mode,
                      None,
                    )
                }
              }
            } else {
              let had_stencil = self.has_stencil_clip
              let clip_changed = self.cur_clip_rrect != st.clip_rrect
              // Rect clips are per-instance and transforms are baked into the
              // prim, so a plain save/restore does not need to split the batch.
              // Only an analytic ClipRRect change or leaving a stencil clip does.
              if clip_changed || (had_stencil && !st.has_stencil_clip) {
                self.flush_prims(cmd)
              }
              self.cur_transform = st.transform
              self.cur_scissor = st.scissor
              self.cur_clip_rrect = st.clip_rrect
              self.has_stencil_clip = st.has_stencil_clip
              if had_stencil && !st.has_stencil_clip {
                // Re-clear stencil bit 0x80 via fast fullscreen quad
                let fw = Float::from_int(self.active_w)
                let fh = Float::from_int(self.active_h)
                let (cstart, ccnt) = self.upload_path_verts([
                  (0.0 : Float), (0.0 : Float), fw, (0.0 : Float), fw, fh,
                  (0.0 : Float), (0.0 : Float), fw, fh, (0.0 : Float), fh,
                ])
                cmd.set_scissor(0, 0, self.active_w, self.active_h)
                cmd.bind_pipeline(self.stencil_clear_clip_pipe)
                cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
                cmd.push_constants_floats(
                  self.stencil_clear_clip_pipe,
                  [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
                cmd.draw_instanced(ccnt, 1, cstart, 0)
              }
            }
          }
          None => ()
        }
      DrawOp::Concat(m) => self.cur_transform = self.cur_transform.concat(m)
      DrawOp::ClipRect(r, op) => {
        let mapped = self.cur_transform.map_rect(r)
        match op {
          // Rect clips are emitted per instance, so no batch flush is needed.
          ClipOp::Intersect => self.cur_scissor = self.cur_scissor.intersect(mapped)
          ClipOp::Difference => {
            self.flush_prims(cmd)
            let fw = Float::from_int(self.active_w)
            let fh = Float::from_int(self.active_h)
            if !self.has_stencil_clip {
              let l = self.cur_scissor.x
              let t = self.cur_scissor.y
              let r_x = self.cur_scissor.right()
              let b_y = self.cur_scissor.bottom()
              let (sstart, scnt) = self.upload_path_verts([l, t, r_x, t, r_x, b_y, l, t, r_x, b_y, l, b_y])
              cmd.set_scissor(0, 0, self.active_w, self.active_h)
              cmd.bind_pipeline(self.stencil_clip_pipe)
              cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
              cmd.push_constants_floats(self.stencil_clip_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
              cmd.draw_instanced(scnt, 1, sstart, 0)
            }
            let (cstart, ccnt) = self.upload_path_verts([
              mapped.x, mapped.y, mapped.right(), mapped.y, mapped.right(), mapped.bottom(),
              mapped.x, mapped.y, mapped.right(), mapped.bottom(), mapped.x, mapped.bottom(),
            ])
            cmd.set_scissor(0, 0, self.active_w, self.active_h)
            cmd.bind_pipeline(self.stencil_clear_clip_pipe)
            cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
            cmd.push_constants_floats(self.stencil_clear_clip_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
            cmd.draw_instanced(ccnt, 1, cstart, 0)
            self.has_stencil_clip = true
          }
        }
      }
      DrawOp::ClipRRect(rr, op) => {
        let sx = @tmath.abs_f(self.cur_transform.a)
        let sy = @tmath.abs_f(self.cur_transform.d)
        let uniform_scale = @tmath.abs_f(sx - sy) <= (1.0e-4 : Float)
        if !rr.is_circular() || !self.cur_transform.is_axis_aligned() || !uniform_scale {
          // The analytic ClipRRect path in the SDF shader assumes an
          // axis-aligned, uniformly-scaled, circular-cornered clip. Anything
          // else falls back to the stencil clip path for correctness.
          let p = PathBuilder::new().add_rrect(rr).build()
          self.replay_op(cmd, DrawOp::ClipPath(p, op))
          return
        }
        self.flush_prims(cmd)
        let mapped_r = self.cur_transform.map_rect(rr.rect)
        match op {
          ClipOp::Intersect => {
            self.cur_scissor = self.cur_scissor.intersect(mapped_r)
            self.cur_clip_rrect = Some({
              rect: mapped_r,
              tl: rr.tl * sx,
              tl_y: rr.tl_y * sy,
              tr: rr.tr * sx,
              tr_y: rr.tr_y * sy,
              br: rr.br * sx,
              br_y: rr.br_y * sy,
              bl: rr.bl * sx,
              bl_y: rr.bl_y * sy,
            })
          }
          ClipOp::Difference => {
            let pb = PathBuilder::new().add_rrect(rr).build()
            let (verts, _b) = self.tessellate_fill_cached(pb, self.cur_transform)
            let (vstart, vcnt) = self.upload_path_verts(verts)
            if vcnt >= 3 {
              let fw = Float::from_int(self.active_w)
              let fh = Float::from_int(self.active_h)
              if !self.has_stencil_clip {
                let l = self.cur_scissor.x
                let t = self.cur_scissor.y
                let r_x = self.cur_scissor.right()
                let b_y = self.cur_scissor.bottom()
                let (sstart, scnt) = self.upload_path_verts([l, t, r_x, t, r_x, b_y, l, t, r_x, b_y, l, b_y])
                cmd.set_scissor(0, 0, self.active_w, self.active_h)
                cmd.bind_pipeline(self.stencil_clip_pipe)
                cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
                cmd.push_constants_floats(self.stencil_clip_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
                cmd.draw_instanced(scnt, 1, sstart, 0)
              }
              cmd.set_scissor(0, 0, self.active_w, self.active_h)
              cmd.bind_pipeline(self.stencil_clear_clip_pipe)
              cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
              cmd.push_constants_floats(self.stencil_clear_clip_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
              cmd.draw_instanced(vcnt, 1, vstart, 0)
              self.has_stencil_clip = true
            }
          }
        }
      }
      DrawOp::ClipPath(path, op) => {
        self.flush_prims(cmd)
        let (verts, _bounds) = self.tessellate_fill_cached(path, self.cur_transform)
        let (vstart, vcnt) = self.upload_path_verts(verts)
        if vcnt >= 3 {
          let fw = Float::from_int(self.active_w)
          let fh = Float::from_int(self.active_h)
          match op {
            ClipOp::Intersect => {
              cmd.set_scissor(
                self.cur_scissor.x.to_int(),
                self.cur_scissor.y.to_int(),
                self.cur_scissor.width.to_int(),
                self.cur_scissor.height.to_int(),
              )
              cmd.bind_pipeline(self.stencil_clip_pipe)
              cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
              cmd.push_constants_floats(
                self.stencil_clip_pipe,
                [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
              cmd.draw_instanced(vcnt, 1, vstart, 0)
              self.has_stencil_clip = true
            }
            ClipOp::Difference => {
              if !self.has_stencil_clip {
                let l = self.cur_scissor.x
                let t = self.cur_scissor.y
                let r_x = self.cur_scissor.right()
                let b_y = self.cur_scissor.bottom()
                let (sstart, scnt) = self.upload_path_verts([l, t, r_x, t, r_x, b_y, l, t, r_x, b_y, l, b_y])
                cmd.set_scissor(0, 0, self.active_w, self.active_h)
                cmd.bind_pipeline(self.stencil_clip_pipe)
                cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
                cmd.push_constants_floats(self.stencil_clip_pipe, [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
                cmd.draw_instanced(scnt, 1, sstart, 0)
              }
              cmd.set_scissor(0, 0, self.active_w, self.active_h)
              cmd.bind_pipeline(self.stencil_clear_clip_pipe)
              cmd.bind_vertex(0, self.path_vbuf, self.slot_path_base())
              cmd.push_constants_floats(
                self.stencil_clear_clip_pipe,
                [fw, fh, (1.0 : Float) / fw, (1.0 : Float) / fh], 0)
              cmd.draw_instanced(vcnt, 1, vstart, 0)
              self.has_stencil_clip = true
            }
          }
        }
      }
      DrawOp::DrawRect(r, paint) =>
        self.replay_op(cmd, DrawOp::DrawRRect(RRect::from_rect(r), paint))
      DrawOp::DrawRRect(rr, paint) => {
        self.set_blend(cmd, paint.blend_mode)
        if self.maybe_draw_runtime(cmd, paint, rr.rect) {
          // Rounded corners are not masked by the runtime path; the effect
          // covers the bounding rect (documented in runtime_effect.mbt).
        } else {
        let sh = self.resolve_paint_shader(paint)
        let (bw, border_col, stroke_only) = match paint.style {
          PaintStyle::Fill => ((0.0 : Float), Color::transparent(), (0.0 : Float))
          PaintStyle::Stroke => (paint.stroke_width, paint.color, (1.0 : Float))
          PaintStyle::StrokeAndFill => (paint.stroke_width, paint.color, (0.0 : Float))
        }
        self.emit_prim(
          cmd,
          rr.rect.x,
          rr.rect.y,
          rr.rect.width,
          rr.rect.height,
          rr.tl,
          rr.tr,
          rr.br,
          rr.bl,
          sh.fill,
          border_col,
          sh.u0,
          sh.v0,
          sh.u1,
          sh.v1,
          bw,
          (0.0 : Float),
          (0.0 : Float),
          stroke_only,
          sh.grad_type,
          sh.tile_mode,
          sh.gp0,
          sh.gp1,
          sh.gp2,
          sh.gp3,
          sh.stop_off,
          sh.stop_cnt,
          extra0=sh.extra0,
          extra1=sh.extra1,
          radii_y=(rr.tl_y, rr.tr_y, rr.br_y, rr.bl_y),
          gp_ext=sh.gp_ext,
        )
        }
      }
      DrawOp::DrawCircle(center, radius, paint) => {
        self.set_blend(cmd, paint.blend_mode)
        if self.maybe_draw_runtime(
          cmd,
          paint,
          Rect::new(center.x - radius, center.y - radius, radius * (2.0 : Float), radius * (2.0 : Float)),
        ) {
          // The effect covers the bounding rect of the circle.
        } else {
        let sh = self.resolve_paint_shader(paint)
        let (bw, border_col, stroke_only) = match paint.style {
          PaintStyle::Fill => ((0.0 : Float), Color::transparent(), (0.0 : Float))
          PaintStyle::Stroke => (paint.stroke_width, paint.color, (1.0 : Float))
          PaintStyle::StrokeAndFill => (paint.stroke_width, paint.color, (0.0 : Float))
        }
        let d = radius * (2.0 : Float)
        self.emit_prim(
          cmd,
          center.x - radius,
          center.y - radius,
          d,
          d,
          radius,
          radius,
          radius,
          radius,
          sh.fill,
          border_col,
          sh.u0,
          sh.v0,
          sh.u1,
          sh.v1,
          bw,
          (0.0 : Float),
          (4.0 : Float),
          stroke_only,
          sh.grad_type,
          sh.tile_mode,
          sh.gp0,
          sh.gp1,
          sh.gp2,
          sh.gp3,
          sh.stop_off,
          sh.stop_cnt,
          extra0=sh.extra0,
          extra1=sh.extra1,
          gp_ext=sh.gp_ext,
        )
        }
      }
      DrawOp::DrawLine(p0, p1, paint) => {
        self.set_blend(cmd, paint.blend_mode)
        let sh = self.resolve_paint_shader(paint)
        self.emit_prim(
          cmd,
          p0.x,
          p0.y,
          p1.x,
          p1.y,
          p0.x,
          p0.y,
          p1.x,
          p1.y,
          sh.fill,
          Color::transparent(),
          sh.u0,
          sh.v0,
          sh.u1,
          sh.v1,
          @tmath.max_f((0.5 : Float), paint.stroke_width * (0.5 : Float)),
          (0.0 : Float),
          (5.0 : Float),
          (0.0 : Float),
          sh.grad_type,
          sh.tile_mode,
          sh.gp0,
          sh.gp1,
          sh.gp2,
          sh.gp3,
          sh.stop_off,
          sh.stop_cnt,
          extra0=sh.extra0,
          extra1=sh.extra1,
          gp_ext=sh.gp_ext,
        )
      }
      DrawOp::DrawRRectShadow(rr, dx, dy, blur, spread, col) => {
        self.set_blend(cmd, BlendMode2D::SrcOver)
        let r = rr.rect.offset(dx, dy).inflate(spread)
        let grow = fn(v : Float) {
          if v > (0.0 : Float) { @tmath.max_f((0.0 : Float), v + spread) } else { (0.0 : Float) }
        }
        let tl = grow(rr.tl)
        let tr = grow(rr.tr)
        let br = grow(rr.br)
        let bl = grow(rr.bl)
        let tly = grow(rr.tl_y)
        let tr_y = grow(rr.tr_y)
        let bry = grow(rr.br_y)
        let bly = grow(rr.bl_y)
        self.emit_prim(
          cmd,
          r.x,
          r.y,
          r.width,
          r.height,
          tl,
          tr,
          br,
          bl,
          col,
          Color::transparent(),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          @tmath.max_f((1.0 : Float), blur),
          (1.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          radii_y=(tly, tr_y, bry, bly),
        )
      }
      DrawOp::DrawPath(_, _) => ()
      DrawOp::DrawVertices(verts, idx, paint, image) => {
        self.flush_path_batch(cmd)
        self.flush_prims(cmd)
        self.draw_vertices_gpu(cmd, verts, idx, paint, image)
      }
      DrawOp::DrawImage(img, src, dst, paint) => {
        self.set_blend(cmd, paint.blend_mode)
        let (u0, v0, u1, v1, iw, ih, tex_id) = match self.ensure_image_texture(img) {
          Some((tid, tw, th)) =>
            (
              (0.0 : Float),
              (0.0 : Float),
              (1.0 : Float),
              (1.0 : Float),
              Float::from_int(tw),
              Float::from_int(th),
              Float::from_int(tid),
            )
          None => {
            let (a, b, c, d) = self.ensure_image_uv(img)
            (
              a,
              b,
              c,
              d,
              Float::from_int(if img.width > 0 { img.width } else { 1 }),
              Float::from_int(if img.height > 0 { img.height } else { 1 }),
              (-1.0 : Float),
            )
          }
        }
        let su0 = u0 + (u1 - u0) * (src.x / iw)
        let sv0 = v0 + (v1 - v0) * (src.y / ih)
        let su1 = u0 + (u1 - u0) * (src.right() / iw)
        let sv1 = v0 + (v1 - v0) * (src.bottom() / ih)
        self.emit_prim(
          cmd,
          dst.x,
          dst.y,
          dst.width,
          dst.height,
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          paint.color,
          Color::transparent(),
          su0,
          sv0,
          su1,
          sv1,
          (0.0 : Float),
          (0.0 : Float),
          (2.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          (0.0 : Float),
          extra0=tex_id,
        )
      }
      DrawOp::DrawParagraph(para, pos) => {
        self.set_blend(cmd, BlendMode2D::SrcOver)
        // Respect a caller-provided layout: re-laying out at infinite width
        // here would reset Center/Right alignment (x_start collapses to 0 once
        // max_width >= 1e8) and undo any wrapping the caller asked for.
        if !para.laid_out {
          para.layout((1.0e9 : Float))
        }
        for g in para.placed_glyphs() {
          match g.image {
            Some(_) => continue
            None => ()
          }
          // COLRv0/v1 vector color glyphs render as native path/gradient ops.
          if g.font.is_colr_glyph(g.glyph_id) {
            self.flush_prims(cmd)
            let gc = Canvas::new()
            gc.translate(pos.x + g.x, pos.y + g.baseline_y)
            let _ = g.font.render_colr_glyph(gc, g.glyph_id, g.font_size, g.color)
            self.replay_ops(cmd, gc.finish())
            self.flush_path_batch(cmd)
            continue
          }
          // Gradient / stroke foreground and drop shadows render the glyph as a
          // vector outline so paints and blurs apply (the atlas path only tints).
          if g.foreground_paint is Some(_) || g.shadows.length() > 0 {
            self.flush_prims(cmd)
            match g.font.glyph_path(g.glyph_id, g.font_size) {
              Some(path) => {
                let gc = Canvas::new()
                gc.translate(pos.x + g.x, pos.y + g.baseline_y)
                for sh in g.shadows {
                  gc.draw_path_shadow(path, sh)
                }
                let paint = match g.foreground_paint {
                  Some(p) => p
                  None => Paint::fill(g.color)
                }
                gc.draw_path(path, paint)
                self.replay_ops(cmd, gc.finish())
                self.flush_path_batch(cmd)
              }
              None => ()
            }
            continue
          }
          // Background highlight behind the glyph cell.
          match g.background_color {
            Some(bc) => {
              let (asc, desc, _lh) = g.font.metrics(g.font_size)
              self.emit_prim(
                cmd,
                pos.x + g.x,
                pos.y + g.baseline_y - asc,
                g.advance,
                asc + desc,
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                bc,
                Color::transparent(),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
              )
            }
            None => ()
          }
          match self.color_glyph_for(g.font, g.codepoint, g.font_size) {
            Some(cg) => {
              let scale = g.font_size / Float::from_int(cg.ppem)
              let gx = pos.x + g.x + Float::from_int(cg.bearing_x) * scale
              let gy = pos.y + g.baseline_y - Float::from_int(cg.bearing_y) * scale
              self.emit_prim(
                cmd,
                gx,
                gy,
                Float::from_int(cg.width) * scale,
                Float::from_int(cg.height) * scale,
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), g.color.a),
                Color::transparent(),
                cg.uv0,
                cg.uv1,
                cg.uv2,
                cg.uv3,
                (0.0 : Float),
                (-1.5 : Float),
                (7.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
                (0.0 : Float),
              )
            }
            None => {
              // 4x horizontal subpixel positioning for small axis-aligned text:
              // bake the fractional device x into the glyph bitmap phase and
              // snap the quad to an integer device column, keeping advances
              // crisp instead of relying on bilinear smearing of the bitmap.
              let m = self.cur_transform
              let dev_x = m.a * (pos.x + g.x) + m.tx
              let mut phase = 0
              let mut base_x = pos.x + g.x
              if m.is_axis_aligned() &&
                g.font_size <= (48.0 : Float) &&
                m.a != (0.0 : Float) {
                let snapped = dev_x.floor()
                phase = ((dev_x - snapped) * (4.0 : Float) + (0.5 : Float)).to_int() & 3
                base_x = (snapped - m.tx) / m.a
              }
              let ge = self.glyph_cache.get_or_rasterize_subpixel(
                g.font,
                g.glyph_id,
                g.codepoint,
                g.font_size,
                g.bold,
                g.italic,
                phase,
              )
              if ge.width > 0 && ge.height > 0 {
                let glyph_kind = if ge.is_msdf {
                  (9.0 : Float)
                } else if ge.is_sdf {
                  (8.0 : Float)
                } else {
                  (3.0 : Float)
                }
                // Route the batch to the glyph's atlas page (multi-slot
                // routing; a no-op for single-page atlases).
                if ge.is_msdf {
                  self.set_msdf_page(cmd, ge.page)
                } else {
                  self.set_glyph_page(cmd, ge.page)
                }
                // MSDF scales continuously, so keep its fractional placement.
                let place_x = if ge.is_msdf { pos.x + g.x } else { base_x }
                let gx = place_x + Float::from_int(ge.offset_x)
                let gy = pos.y + g.baseline_y + Float::from_int(ge.offset_y)
                self.emit_prim(
                  cmd,
                  gx,
                  gy,
                  Float::from_int(ge.width),
                  Float::from_int(ge.height),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  g.color,
                  Color::transparent(),
                  ge.uv_x0,
                  ge.uv_y0,
                  ge.uv_x1,
                  ge.uv_y1,
                  (0.0 : Float),
                  (0.0 : Float),
                  glyph_kind,
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                )
              }
            }
          }
        }
        for g in para.placed_glyphs() {
          match g.image {
            Some(img) =>
              if g.image_w > (0.0 : Float) && g.image_h > (0.0 : Float) {
                let (u0, v0, u1, v1) = self.ensure_image_uv(img)
                let iy = pos.y + g.baseline_y - g.image_h
                self.emit_prim(
                  cmd,
                  pos.x + g.x,
                  iy,
                  g.image_w,
                  g.image_h,
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  Color::white(),
                  Color::transparent(),
                  u0,
                  v0,
                  u1,
                  v1,
                  (0.0 : Float),
                  (0.0 : Float),
                  (2.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                  (0.0 : Float),
                )
              }
            None => ()
          }
        }
        // Decoration lines (underline / overline / line-through) with styles.
        let decos = para.decoration_lines()
        if decos.length() > 0 {
          self.flush_prims(cmd)
          let dc = Canvas::new()
          for dl in decos {
            let x = pos.x + dl.x
            let y = pos.y + dl.y
            let w = dl.width
            let t = dl.thickness
            let paint = Paint::fill(dl.color)
            match dl.style {
              TextDecorationStyle::Solid =>
                dc.draw_rect(Rect::new(x, y, w, t), paint)
              TextDecorationStyle::Double => {
                dc.draw_rect(Rect::new(x, y, w, t), paint)
                dc.draw_rect(Rect::new(x, y + t * (2.5 : Float), w, t), paint)
              }
              TextDecorationStyle::Dotted => {
                let step = t * (2.5 : Float)
                let mut xx = x
                while xx < x + w {
                  dc.draw_circle(Point::new(xx + t * (0.5 : Float), y + t * (0.5 : Float)), t * (0.5 : Float), paint)
                  xx = xx + step
                }
              }
              TextDecorationStyle::Dashed => {
                let dash = t * (4.0 : Float)
                let gap = t * (2.0 : Float)
                let mut xx = x
                while xx < x + w {
                  let dw = @tmath.min_f(dash, x + w - xx)
                  dc.draw_rect(Rect::new(xx, y, dw, t), paint)
                  xx = xx + dash + gap
                }
              }
              TextDecorationStyle::Wavy => {
                let amp = t * (1.5 : Float)
                let wavelength = t * (6.0 : Float)
                let pb = PathBuilder::new()
                let steps = @tmath.max_f((4.0 : Float), w / (wavelength * (0.25 : Float))).to_int()
                let _ = pb.move_to(x, y)
                for s = 1; s <= steps; s = s + 1 {
                  let fx = Float::from_int(s) / Float::from_int(steps)
                  let px = x + w * fx
                  let py = y + amp * @tmath.sin(fx * w / wavelength * (6.283185307179586 : Float))
                  let _ = pb.line_to(px, py)
                }
                dc.draw_path(pb.build(), Paint::stroke(dl.color, t))
              }
            }
          }
          self.replay_ops(cmd, dc.finish())
          self.flush_path_batch(cmd)
        }
      }
      DrawOp::DrawTextOnPath(para, path, paint, offset) => {
        self.set_blend(cmd, BlendMode2D::SrcOver)
        if !para.laid_out {
          para.layout((1.0e9 : Float))
        }
        let pm = path.measure()
        for g in para.placed_glyphs() {
          match g.image {
            Some(_) => continue
            None => ()
          }
          let (ox, oy, w, h, pixels) = g.font.rasterize_bitmap(
            g.glyph_id,
            g.codepoint,
            g.font_size,
            g.bold,
            g.italic,
          )
          if w <= 0 || h <= 0 {
            continue
          }
          let (p, dir) = match pm.pos_at(offset + g.x) {
            Some(v) => v
            None => continue
          }
          let angle = @tmath.atan2(dir.y, dir.x)
          let (rw, rh, rpx) = rotate_coverage(w, h, pixels, angle)
          let (u0, v0, u1, v1) = match self.glyph_cache.alloc_coverage(rw, rh, rpx) {
            Some((loc, a, b, c, d)) => {
              self.set_glyph_page(cmd, loc.page_index)
              (a, b, c, d)
            }
            None => continue
          }
          let c = @tmath.cos(angle)
          let s = @tmath.sin(angle)
          let lx = Float::from_int(ox) + Float::from_int(w) * (0.5 : Float)
          let ly = Float::from_int(oy) + Float::from_int(h) * (0.5 : Float)
          let rx = lx * c - ly * s
          let ry = lx * s + ly * c
          let qx = p.x + rx - Float::from_int(rw) * (0.5 : Float)
          let qy = p.y + ry - Float::from_int(rh) * (0.5 : Float)
          self.emit_prim(
            cmd,
            qx,
            qy,
            Float::from_int(rw),
            Float::from_int(rh),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            paint.color,
            Color::transparent(),
            u0,
            v0,
            u1,
            v1,
            (0.0 : Float),
            (0.0 : Float),
            (6.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
          )
        }
      }
      DrawOp::DrawDisplayList(sub) => self.replay_ops(cmd, sub)
    }
}

///|
fn Renderer2D::reset_frame_state(
  self : Renderer2D,
  width : Int,
  height : Int,
  slot : Int,
  rt_slot : Int,
) -> Unit {
  self.active_slot = slot
  self.active_rt_slot = rt_slot
  self.glyph_cache.begin_frame(self.frame_idx)
  self.rt_pool.release_slot(rt_slot)
  // Inline color-filter matrix slots are frame-scoped: the upload cursor and
  // the dedup map restart so matrices re-upload (and dedup) every frame.
  self.cf_slot_cursor = 0
  self.cf_slot_map.clear()
  self.runtime_ubo_cursor = 0
  // Reclaim overflow prim buffers that have been idle for several frames (the
  // extra slack covers the 2-frames-in-flight submissions).
  while self.overflow_prim_ssbos.length() > 0 {
    let last = self.overflow_prim_ssbos.length() - 1
    let used = if last < self.overflow_last_used.length() {
      self.overflow_last_used[last]
    } else {
      0
    }
    if used < self.frame_idx - 3 {
      match self.overflow_prim_ssbos.pop() {
        Some(b) => b.destroy()
        None => ()
      }
      let _ = self.overflow_last_used.pop()
    } else {
      break
    }
  }
  self.prim_cursor = 0
  self.prim_batch_start = 0
  self.prim_draw_count = 0
  self.prim_total = 0
  self.upload_bytes = 0
  self.coverage_draws = 0
  self.vert_cursor = 0
  self.vert_index_cursor = 0
  let cgen = self.color_atlas.generation()
  if cgen != self.color_atlas_gen {
    self.color_glyphs.clear()
    self.color_glyph_count = 0
    self.uploaded_images.clear()
    self.color_atlas_gen = cgen
  }
  self.active_prim_ssbo = self.prim_ssbo
  self.active_prim_slot_base = self.slot_prim_base()
  self.active_prim_chunk = 0
  self.stop_cursor = 0
  self.path_cursor = 0
  self.aa_cursor = 0
  self.aa_index_cursor = 0
  self.patch_cursor = 0
  self.cur_transform = Matrix3::identity()
  self.cur_scissor = Rect::new(
    (0.0 : Float),
    (0.0 : Float),
    Float::from_int(width),
    Float::from_int(height),
  )
  self.cur_clip_rrect = None
  self.has_stencil_clip = false
  self.cur_blend = BlendMode2D::SrcOver
  self.cur_color_format = @rhi.TextureFormat::RGBA8
  self.path_batch.clear()
  self.path_batch_bounds = None
  self.path_batch_count = 0
  self.state_stack.clear()
}

///|
// A layer's texture after its filter chain has been applied. Blur and drop
// shadow run their own render passes, so they are executed while *no* pass is
// open -- right after the child pass that produced the texture -- and the
// composite itself stays a plain textured draw inside the parent pass.
priv struct LayerPost {
  tex : @rhi.Texture
  u0 : Float
  v0 : Float
  u1 : Float
  v1 : Float
  shadow : @rhi.Texture?
  shadow_u1 : Float
  shadow_v1 : Float
  // Filter output extent in layer-local coordinates (origin = layer rect
  // origin). Plain results span the whole layer rect; DAG results may extend
  // past it (blur halo, dilate growth) or shrink (erode, crop).
  out_rect : Rect
}

///|
fn Renderer2D::prepare_layer_post(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  layer_tex : @rhi.Texture,
  layer_rect : Rect,
  paint : Paint,
) -> LayerPost raise @rhi.RhiError {
  let tex_w = Float::from_int(layer_tex.width())
  let tex_h = Float::from_int(layer_tex.height())
  let base_u1 = if tex_w > (0.0 : Float) {
    layer_rect.width / tex_w
  } else {
    (0.0 : Float)
  }
  let base_v1 = if tex_h > (0.0 : Float) {
    layer_rect.height / tex_h
  } else {
    (0.0 : Float)
  }
  let mut draw_tex = layer_tex
  let mut src_u1 = base_u1
  let mut src_v1 = base_v1
  let mut shadow_tex : @rhi.Texture? = None
  let mut shadow_u1 = (1.0 : Float)
  let mut shadow_v1 = (1.0 : Float)
  // DAG nodes beyond the three classic fast paths evaluate through
  // `eval_filter`, which owns its render passes (the layer pass is closed by
  // the time this runs).
  let mut dag_done = false
  let mut dag_out_rect = Rect::new((0.0 : Float), (0.0 : Float), layer_rect.width, layer_rect.height)
  match paint.image_filter {
    Some(f) => {
      let is_simple = match f {
        ImageFilter::Blur(_, _, _, _) | ImageFilter::DropShadow(_, _, _, _, _, _, _) => true
        ImageFilter::ColorFilterNode(cf, _) => color_filter_matrix(cf) is Some(_)
        _ => false
      }
      if !is_simple {
        let content = Rect::new(
          (0.0 : Float),
          (0.0 : Float),
          layer_rect.width,
          layer_rect.height,
        )
        let s : FilterSource = {
          tex: layer_tex,
          content,
          u0: (0.0 : Float),
          v0: (0.0 : Float),
          u1: base_u1,
          v1: base_v1,
        }
        let out = self.eval_filter(cmd, f, s)
        draw_tex = out.tex
        src_u1 = out.u1
        src_v1 = out.v1
        dag_out_rect = out.content
        dag_done = true
      }
    }
    None => ()
  }
  if !dag_done {
    match paint.image_filter {
      Some(ImageFilter::Blur(sx, sy, _, _)) => {
      let (btex, bw, bh) = self.run_blur_passes(
        cmd,
        layer_tex,
        layer_rect.width.to_int(),
        layer_rect.height.to_int(),
        sx,
        sy,
        src_u0=(0.0 : Float),
        src_v0=(0.0 : Float),
        src_u1=base_u1,
        src_v1=base_v1,
      )
      draw_tex = btex
      src_u1 = Float::from_int(bw) / Float::from_int(btex.width())
      src_v1 = Float::from_int(bh) / Float::from_int(btex.height())
    }
    Some(ImageFilter::DropShadow(_, _, sx, sy, _, _, _)) => {
      let (btex, bw, bh) = self.run_blur_passes(
        cmd,
        layer_tex,
        layer_rect.width.to_int(),
        layer_rect.height.to_int(),
        sx,
        sy,
        src_u0=(0.0 : Float),
        src_v0=(0.0 : Float),
        src_u1=base_u1,
        src_v1=base_v1,
      )
      shadow_tex = Some(btex)
      shadow_u1 = Float::from_int(bw) / Float::from_int(btex.width())
      shadow_v1 = Float::from_int(bh) / Float::from_int(btex.height())
    }
    _ => ()
  }
  }
  {
    tex: draw_tex,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: src_u1,
    v1: src_v1,
    shadow: shadow_tex,
    shadow_u1,
    shadow_v1,
    out_rect: dag_out_rect,
  }
}

///|
// Draw a prepared layer into the current pass. `layer_rect` is the pass'
// coverage in the parent's device space, so the sampled sub-rect and the
// destination line up even when the pooled texture is bucket-padded.
fn Renderer2D::draw_layer_post(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  post : LayerPost,
  layer_rect : Rect,
  paint : Paint,
) -> Unit raise @rhi.RhiError {
  // The filter output lives in layer-local coordinates; translate it into the
  // parent's device space. Plain fast-path results span the whole layer rect.
  let dst = post.out_rect.offset(layer_rect.x, layer_rect.y)
  match (paint.image_filter, post.shadow) {
    (Some(ImageFilter::DropShadow(dx, dy, _, _, scol, _, _)), Some(stex)) =>
      self.composite_texture(
        cmd,
        stex,
        (0.0 : Float),
        (0.0 : Float),
        post.shadow_u1,
        post.shadow_v1,
        layer_rect.offset(dx, dy),
        scol,
        paint.blend_mode,
        None,
        mode=(3.0 : Float),
      )
    _ => ()
  }
  match paint.image_filter {
    Some(ImageFilter::ColorFilterNode(cf, _)) =>
      match color_filter_matrix(cf) {
        Some(mat) =>
          self.composite_texture(
            cmd,
            post.tex,
            post.u0,
            post.v0,
            post.u1,
            post.v1,
            dst,
            paint.color,
            paint.blend_mode,
            None,
            mode=(2.0 : Float),
            color_matrix=mat,
          )
        None =>
          self.composite_texture(
            cmd,
            post.tex,
            post.u0,
            post.v0,
            post.u1,
            post.v1,
            dst,
            paint.color,
            paint.blend_mode,
            None,
          )
      }
    _ =>
      self.composite_texture(
        cmd,
        post.tex,
        post.u0,
        post.v0,
        post.u1,
        post.v1,
        dst,
        paint.color,
        paint.blend_mode,
        None,
      )
  }
}

///|
fn entity_op_index(content : EntityContent) -> Int {
  match content {
    EntityContent::Prim2D(inst) => inst.op_index
    EntityContent::ConvexPath(item) => item.op_index
    EntityContent::StencilCoverPath(item) => item.op_index
    EntityContent::VerticesMesh(item) => item.op_index
    EntityContent::SubpassComposite(_, _, _) => -1
  }
}

///|
// Replay one pass' program: state ops in order, entities through the op they
// reference, and sub-pass composites from the texture a child rendered into.
fn Renderer2D::replay_pass(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  pass : EntityPass,
  posts : Array[LayerPost?],
) -> Unit raise @rhi.RhiError {
  let ops = pass.ops()
  for step in pass.steps() {
    match step {
      PassStep::State(op) => self.replay_op(cmd, op)
      PassStep::Draw(ei) =>
        if ei >= 0 && ei < pass.entities.length() {
          let entity = pass.entities[ei]
          match entity.content {
            EntityContent::SubpassComposite(child, rect, paint) => {
              self.flush_prims(cmd)
              match posts[child] {
                Some(post) => self.draw_layer_post(cmd, post, rect, paint)
                None => ()
              }
            }
            _ => {
              let opi = entity_op_index(entity.content)
              if opi >= 0 && opi < ops.length() {
                self.replay_op(cmd, ops[opi])
              }
            }
          }
        }
    }
  }
  self.flush_path_batch(cmd)
  self.flush_prims(cmd)
}

///|
// Execute a compiled pass graph: sub-passes first (post-order), each into a
// pooled target sized to its own coverage, then the root pass, which only ever
// composites. The root pass is never suspended for a group layer.
fn Renderer2D::execute_pass_graph(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  graph : PassGraph,
  target : @rhi.Texture,
  ds : @rhi.Texture,
  width : Int,
  height : Int,
  load_op : @rhi.LoadOp,
  clear_color : Color,
  damage? : Rect,
) -> Unit raise @rhi.RhiError {
  self.graph_passes = graph.pass_count()
  self.graph_entities = graph.entity_count()
  self.graph_elided = graph.elided_layers()
  self.graph_culled = graph.culled_passes()
  self.graph_reordered = graph.reordered_entities()
  let posts : Array[LayerPost?] = Array::makei(graph.pass_count(), fn(_i) { None })
  let root = graph.root_id()
  for pid in graph.execution_order() {
    let pass = graph.pass(pid)
    if pass.is_culled() {
      continue
    }
    // Every pass replays with a fresh traversal state: the renderer's save
    // stack belongs to the pass, not to the whole frame.
    self.state_stack.clear()
    self.cur_clip_rrect = None
    self.has_stencil_clip = false
    self.cur_blend = BlendMode2D::SrcOver
    self.path_batch.clear()
    self.path_batch_bounds = None
    let mut pass_tex : @rhi.Texture? = None
    if pid == root {
      self.begin_target_pass(
        cmd,
        target,
        ds,
        width,
        height,
        load_op,
        clear_color,
        @rhi.LoadOp::Clear,
      )
      self.cur_transform = Matrix3::identity()
      self.cur_scissor = match damage {
        Some(d) => d
        None =>
          Rect::new(
            (0.0 : Float),
            (0.0 : Float),
            Float::from_int(width),
            Float::from_int(height),
          )
      }
      match damage {
        Some(d) => {
          // Partial repaint: clear only the dirty region, then clip to it.
          self.set_blend(cmd, BlendMode2D::Src)
          self.emit_prim(
            cmd,
            d.x,
            d.y,
            d.width,
            d.height,
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            clear_color,
            Color::transparent(),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
            (0.0 : Float),
          )
          self.flush_prims(cmd)
          self.set_blend(cmd, BlendMode2D::SrcOver)
        }
        None => ()
      }
    } else {
      let cov = pass.coverage_rect()
      let (ctex, cds_opt) = self.rt_pool.acquire(
        cov.width.to_int(),
        cov.height.to_int(),
        with_depth_stencil=true,
        slot=self.active_rt_slot,
        color_format=self.layer_color_format(),
      )
      let cds = cds_opt.unwrap()
      self.begin_target_pass(
        cmd,
        ctex,
        cds,
        ctex.width(),
        ctex.height(),
        @rhi.LoadOp::Clear,
        Color::transparent(),
        @rhi.LoadOp::Clear,
      )
      // Rebase the layer's device coordinates onto the shrunk target.
      self.cur_transform = Matrix3::translate(-cov.x, -cov.y).concat(
        pass.initial_transform(),
      )
      self.cur_scissor = Rect::new(
        (0.0 : Float),
        (0.0 : Float),
        cov.width,
        cov.height,
      )
      pass_tex = Some(ctex)
    }
    self.replay_pass(cmd, pass, posts)
    if pid != root {
      cmd.end_render_pass()
      // The pass is closed, so the filter chain (downsample + blur H/V) can open
      // its own render passes without nesting inside the parent's.
      match pass_tex {
        Some(tex) => {
          let paint = match pass.kind {
            PassKind::OffscreenLayer(p) => p
            PassKind::BackdropLayer(_, p) => p
            PassKind::Root => Paint::new()
          }
          posts[pid] = Some(
            self.prepare_layer_post(cmd, tex, pass.coverage_rect(), paint),
          )
        }
        None => ()
      }
    }
  }
  // The root pass stays open across all sub-passes so the main target is bound
  // once; close it here, which is the only `end_render_pass` the frame needs.
  cmd.end_render_pass()
}

///|
fn Renderer2D::render_into_scene(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  dl : DisplayList,
  width : Int,
  height : Int,
  clear_color : Color,
  slot? : Int = 0,
  rt_slot? : Int = 0,
) -> @rhi.Texture raise @rhi.RhiError {
  self.reset_frame_state(width, height, slot, rt_slot)
  self.frame_cmd = Some(cmd)
  let (scene_tex, scene_ds_opt) = self.rt_pool.acquire(
    width,
    height,
    with_depth_stencil=true,
    slot=rt_slot,
  )
  let scene_ds = scene_ds_opt.unwrap()
  let graph = build_pass_graph(
    dl,
    Rect::new((0.0 : Float), (0.0 : Float), Float::from_int(width), Float::from_int(height)),
  )
  self.execute_pass_graph(
    cmd,
    graph,
    scene_tex,
    scene_ds,
    width,
    height,
    @rhi.LoadOp::Clear,
    clear_color,
  )
  scene_tex
}

///|
/// Cached full-screen present pipeline. `blend` selects the premultiplied
/// variant so the pass can composite over existing swapchain content.
fn Renderer2D::present_pipeline(
  self : Renderer2D,
  fmt : @rhi.TextureFormat,
  ds_opt : @rhi.TextureFormat?,
  blend : Bool,
) -> @rhi.Pipeline raise @rhi.RhiError {
  if blend {
    match self.present_sc_blend_pipe {
      Some(p) => {
        if self.present_sc_blend_fmt == Some(fmt) &&
          self.present_sc_blend_depth_fmt == ds_opt {
          return p
        }
        p.destroy()
      }
      None => ()
    }
    let np = self.dev.create_graphics_pipeline(
      prefer_wgsl(
        self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_blur_vert,
                spv_blur_frag,
                blend_mode=@rhi.BlendMode::Premultiplied,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
                depth_format?=ds_opt,
              ),
        wgsl_blur_vert,
        wgsl_blur_frag,
        layout=blur_layout(),
      ),
    )
    self.present_sc_blend_pipe = Some(np)
    self.present_sc_blend_fmt = Some(fmt)
    self.present_sc_blend_depth_fmt = ds_opt
    np
  } else {
    match self.present_sc_pipe {
      Some(p) => {
        if self.present_sc_fmt == Some(fmt) && self.present_sc_depth_fmt == ds_opt {
          return p
        }
        p.destroy()
      }
      None => ()
    }
    let np = self.dev.create_graphics_pipeline(
      prefer_wgsl(
        self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_blur_vert,
                spv_blur_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
                depth_format?=ds_opt,
              ),
        wgsl_blur_vert,
        wgsl_blur_frag,
        layout=blur_layout(),
      ),
    )
    self.present_sc_pipe = Some(np)
    self.present_sc_fmt = Some(fmt)
    self.present_sc_depth_fmt = ds_opt
    np
  }
}

///|
/// Present the 2D scene texture into the swapchain. `load_op = Load` keeps the
/// existing image (used when a 3D pass already wrote it) and blends the
/// premultiplied 2D result on top.
fn Renderer2D::present_scene(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  sc : @rhi.Swapchain,
  scene_tex : @rhi.Texture,
  scene_w : Int,
  scene_h : Int,
  load_op : @rhi.LoadOp,
  clear_color : Color,
) -> Unit raise @rhi.RhiError {
  let w = sc.width()
  let h = sc.height()
  let ds_opt = if sc.has_depth() { Some(sc.depth_format()) } else { None }
  let blend = match load_op {
    @rhi.LoadOp::Load => true
    _ => false
  }
  let sc_pipe = self.present_pipeline(sc.color_format(), ds_opt, blend)
  let u1 = Float::from_int(scene_w) / Float::from_int(scene_tex.width())
  let v1 = Float::from_int(scene_h) / Float::from_int(scene_tex.height())
  let dst_w_frac = Float::from_int(scene_w) / Float::from_int(w)
  let dst_h_frac = Float::from_int(scene_h) / Float::from_int(h)
  cmd.swapchain_pass(
    sc,
    load_op,
    clear_color.to_clear_color(),
  fn(pass) {
    pass.set_viewport((0.0 : Float), (0.0 : Float), Float::from_int(w), Float::from_int(h))
    pass.set_scissor(0, 0, w, h)
    pass.bind_pipeline(sc_pipe)
    pass.bind_texture(sc_pipe, 0, scene_tex, self.sampler)
    pass.bind_storage(sc_pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(sc_pipe, [
      (0.0 : Float),
      (0.0 : Float),
      dst_w_frac,
      dst_h_frac,
      (0.0 : Float),
      (0.0 : Float),
      u1,
      v1,
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(w),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (-1.0 : Float),
      (-1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  
  },
)
  self.flush_atlas_uploads()
}

///|
pub fn Renderer2D::render_offscreen(
  self : Renderer2D,
  target : @rhi.Texture,
  dl : DisplayList,
  clear_color? : Color = Color::transparent(),
  damage? : Rect,
  load_op? : @rhi.LoadOp = @rhi.LoadOp::Clear,
) -> Unit raise @rhi.RhiError {
  self.frame_idx = self.frame_idx + 1
  // M6: route eligible whole-clear frames to the compute-driven pipeline. A
  // damage rect or Load op keeps the raster path (compute always repaints).
  if damage is None && self.should_use_compute(dl) {
    if self.try_compute_offscreen(target, dl, clear_color, load_op) {
      return
    }
  }
  self.dev.wait_idle()
  let w = target.width()
  let h = target.height()
  // Render straight into the caller's target: the previous implementation
  // rendered into a pooled scene texture and then blitted it, costing one full
  // extra color target plus a full-screen sample+write per offscreen render.
  self.reset_frame_state(w, h, 0, 2)
  self.cur_color_format = target.format()
  let damage_clip = match damage {
    Some(d) => {
      let clipped = d.intersect(
        Rect::new(
          (0.0 : Float),
          (0.0 : Float),
          Float::from_int(w),
          Float::from_int(h),
        ),
      )
      if clipped.is_empty() {
        // Fully outside the target: nothing to repaint. Bail out *before*
        // opening a command buffer, otherwise it would never be ended.
        self.rt_pool.release_slot(2)
        return
      }
      Some(clipped)
    }
    None => None
  }
  let cmd = self.dev.begin_commands()
  self.frame_cmd = Some(cmd)
  let ds = self.rt_pool.acquire_depth(w, h, slot=2)
  // Load keeps the existing pixels (3D scene underneath); a damage rect
  // additionally repaints only its clipped region.
  let color_load = match damage_clip {
    Some(_) => @rhi.LoadOp::Load
    None => load_op
  }
  // Compile the list into a pass graph. With a damage rect the builder walks
  // the R-Tree and drops every op and offscreen pass that cannot touch it.
  let graph = build_pass_graph(
    dl,
    Rect::new((0.0 : Float), (0.0 : Float), Float::from_int(w), Float::from_int(h)),
    damage?=damage_clip,
  )
  self.execute_pass_graph(
    cmd,
    graph,
    target,
    ds,
    w,
    h,
    color_load,
    clear_color,
    damage?=damage_clip,
  )
  self.flush_atlas_uploads()
  self.dev.end_commands(cmd)
  self.rt_pool.release_slot(2)
}

///|
pub fn Renderer2D::render_swapchain(
  self : Renderer2D,
  sc : @rhi.Swapchain,
  dl : DisplayList,
  clear_color? : Color = Color::black(),
  dl_size? : (Int, Int),
  load_op? : @rhi.LoadOp = @rhi.LoadOp::Clear,
) -> Unit raise @rhi.RhiError {
  self.frame_idx = self.frame_idx + 1
  let w = sc.width()
  let h = sc.height()
  let (scene_w, scene_h) = match dl_size {
    Some((dw, dh)) => if dw > 0 && dh > 0 { (dw, dh) } else { (w, h) }
    None => (w, h)
  }
  // M6: compute-driven swapchain path — render the vector scene into a pooled
  // RGBA8 texture with the compute pipeline, then present it through the usual
  // format-agnostic blit. Falls through to raster when ineligible.
  if self.should_use_compute(dl) {
    let (scene_tex, _) = self.rt_pool.acquire(scene_w, scene_h, slot=0)
    if self.try_compute_offscreen(scene_tex, dl, clear_color, @rhi.LoadOp::Clear) {
      let cmd = sc.begin_frame_commands()
      self.present_scene(cmd, sc, scene_tex, scene_w, scene_h, load_op, clear_color)
      sc.end_frame(cmd)
      self.rt_pool.release_slot(0)
      return
    }
    self.rt_pool.release_slot(0)
  }
  // Direct-to-swapchain: prim-only scenes that match the swapchain size and
  // carry a Depth24Stencil8 attachment (matching the prim pipelines) can skip
  // the offscreen scene texture and the full-screen presentation blit.
  if sc.has_depth() &&
    sc.depth_format() == @rhi.TextureFormat::Depth24Stencil8 &&
    !dl.needs_offscreen() &&
    scene_w == w &&
    scene_h == h {
    let cmd = sc.begin_frame_commands()
    let sc_slot = cmd.frame_slot() & 1
    self.reset_frame_state(w, h, sc_slot, sc_slot)
    self.frame_cmd = Some(cmd)
    self.active_tex = None
    self.active_ds = None
    self.active_w = w
    self.active_h = h
    self.cur_color_format = sc.color_format()
    cmd.begin_swapchain_pass(
      sc,
      load_op,
      clear_color.to_clear_color(),
    )
    self.replay_ops(cmd, dl)
    self.flush_path_batch(cmd)
    self.flush_prims(cmd)
    cmd.end_swapchain_pass()
    self.flush_atlas_uploads()
    sc.end_frame(cmd)
    return
  }
  let cmd = sc.begin_frame_commands()
  let sc_slot = cmd.frame_slot() & 1
  let scene_tex = self.render_into_scene(
    cmd,
    dl,
    scene_w,
    scene_h,
    clear_color,
    slot=sc_slot,
    rt_slot=sc_slot,
  )
  self.present_scene(cmd, sc, scene_tex, scene_w, scene_h, load_op, clear_color)
  sc.end_frame(cmd)
}

///|
/// Draw `dl` over an already-open swapchain frame, e.g. after
/// `Renderer3D::render_swapchain_into`. It neither acquires nor presents: the
/// caller must invoke `Swapchain::end_frame` with the same command buffer.
/// Defaults to `Load` with a transparent clear so the 3D image survives.
pub fn Renderer2D::render_swapchain_pass(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  sc : @rhi.Swapchain,
  dl : DisplayList,
  clear_color? : Color = Color::transparent(),
  load_op? : @rhi.LoadOp = @rhi.LoadOp::Load,
  dl_size? : (Int, Int),
) -> Unit raise @rhi.RhiError {
  self.frame_idx = self.frame_idx + 1
  let w = sc.width()
  let h = sc.height()
  let (scene_w, scene_h) = match dl_size {
    Some((dw, dh)) => if dw > 0 && dh > 0 { (dw, dh) } else { (w, h) }
    None => (w, h)
  }
  let sc_slot = cmd.frame_slot() & 1
  let scene_tex = self.render_into_scene(
    cmd,
    dl,
    scene_w,
    scene_h,
    clear_color,
    slot=sc_slot,
    rt_slot=sc_slot,
  )
  self.present_scene(cmd, sc, scene_tex, scene_w, scene_h, load_op, clear_color)
}

///|
// Descriptors carry handle ids (`UInt64`), not handles: `rhi/types` cannot
// depend on the handle types, so the core resolves ids at the call boundary.
// These two helpers are the conversion, kept in one place per package.
fn heap_id(h : @rhi.BindlessHeap?) -> UInt64? {
  match h {
    Some(x) => Some(x.id())
    None => None
  }
}

fn texture_id(t : @rhi.Texture?) -> UInt64? {
  match t {
    Some(x) => Some(x.id())
    None => None
  }
}
