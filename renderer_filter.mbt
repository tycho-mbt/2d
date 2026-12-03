// M3 filter machinery: destination snapshots, the programmable advanced-blend
// quad, the ImageFilter DAG evaluator and the inline color-filter matrix pool
// (design doc `03_milestone_m3_compositing_filters_and_color.md`, section 4).
//
// Everything here runs *between* render passes: filters own their render
// passes, exactly like the pre-M3 blur chain. `eval_filter` walks the DAG
// bottom-up, threading a `FilterSource` (texture + content rect + uv rect)
// through the nodes; coordinate bookkeeping nodes (Offset / Crop) never open
// a pass, pixel-moving nodes produce a fresh pooled target.

///|
/// Number of inline color-filter matrix slots (per frame half of the buffer).
const CFMAT_SLOTS : Int = 256

///|
/// Bytes per 4x5 row-major color matrix.
const CFMAT_BYTES : Int = 80

///|
/// A filter evaluation intermediate: one texture, the content rect it holds
/// (in filter-local pixel space) and the uv rect where the content sits inside
/// the (bucket-padded) texture.
priv struct FilterSource {
  tex : @rhi.Texture
  content : Rect
  u0 : Float
  v0 : Float
  u1 : Float
  v1 : Float
}

///|
fn FilterSource::is_empty(self : FilterSource) -> Bool {
  self.content.is_empty()
}

///|
/// Filter pipeline kinds for `filter_pipe_for`.
const FP_BLUR : Int = 0 // opaque, no depth (separable 9-tap)
const FP_ADVANCED : Int = 1 // opaque + depth (advanced blend inside a live pass)
const FP_MORPHOLOGY : Int = 2 // opaque, no depth
const FP_DOWNSAMPLE : Int = 3 // opaque, no depth (tent)
const FP_ARITHMETIC : Int = 4 // opaque, no depth (post-process)
const FP_COMPOSITE : Int = 5 // premultiplied + depth (plain layer composite)
const FP_COMPOSITE_SRC : Int = 6 // opaque + depth (backdrop replace)

///|
/// Color format of a format-cache index (mirrors `color_format_index`).
fn filter_pipe_format(fi : Int) -> @rhi.TextureFormat {
  match fi {
    1 => @rhi.TextureFormat::BGRA8
    2 => @rhi.TextureFormat::RGBA8Srgb
    3 => @rhi.TextureFormat::BGRA8Srgb
    4 => @rhi.TextureFormat::RGBA16F
    _ => @rhi.TextureFormat::RGBA8
  }
}

///|
/// Resolve (creating lazily) the filter pipeline `kind` for color-format
/// cache index `fi`. The blur family draws into pooled offscreen targets with
/// no depth attachment; the advanced blend and the replace composite draw
/// inside live passes and therefore carry Depth24Stencil8.
fn Renderer2D::filter_pipe_for(
  self : Renderer2D,
  kind : Int,
  fi : Int,
) -> @rhi.Pipeline raise @rhi.RhiError {
  let key = fi * 8 + kind
  match self.filter_pipes.get(key) {
    Some(p) => p
    None => {
      let fmt = filter_pipe_format(fi)
      let pipe : @rhi.Pipeline = match kind {
        FP_ADVANCED =>
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_filter_pass_vert,
                spv_advanced_blend_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
                depth_format=@rhi.TextureFormat::Depth24Stencil8,
              ),
              wgsl_advanced_blend_vert,
              wgsl_advanced_blend_frag,
              layout=advanced_blend_layout(),
            ),
          )
        FP_MORPHOLOGY =>
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_filter_pass_vert,
                spv_morphology_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
              ),
              wgsl_morphology_vert,
              wgsl_morphology_frag,
              layout=morphology_layout(),
            ),
          )
        FP_DOWNSAMPLE =>
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_filter_pass_vert,
                spv_blur_downsample_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
              ),
              wgsl_blur_downsample_vert,
              wgsl_blur_downsample_frag,
              layout=blur_downsample_layout(),
            ),
          )
        FP_ARITHMETIC =>
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_filter_pass_vert,
                spv_filter_arithmetic_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
              ),
              wgsl_filter_arithmetic_vert,
              wgsl_filter_arithmetic_frag,
              layout=filter_arithmetic_layout(),
            ),
          )
        FP_COMPOSITE_SRC =>
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_blur_vert,
                spv_blur_frag,
                blend_mode=@rhi.BlendMode::Opaque,
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
                depth_format=@rhi.TextureFormat::Depth24Stencil8,
              ),
              wgsl_blur_vert,
              wgsl_blur_frag,
              layout=blur_layout(),
            ),
          )
        _ =>
          // FP_BLUR / FP_COMPOSITE keep the eagerly-created RGBA8 pipes when
          // possible; other formats get their own variant.
          self.dev.create_graphics_pipeline(
            prefer_wgsl(
              self.dev,
              @rhi.PipelineDesc::from_spirv(
                spv_blur_vert,
                spv_blur_frag,
                blend_mode=(if kind == FP_COMPOSITE {
                  @rhi.BlendMode::Premultiplied
                } else {
                  @rhi.BlendMode::Opaque
                }),
                cull_mode=@rhi.CullMode::None,
                color_format=fmt,
                // FP_BLUR draws into pooled color-only targets (no depth
                // attachment); only the live-pass composite carries depth.
                // WebGPU rejects a depth-declaring pipeline in a color-only
                // pass, so the blur variant must omit the depth format.
                depth_format?=(if kind == FP_COMPOSITE {
                  Some(@rhi.TextureFormat::Depth24Stencil8)
                } else {
                  None
                }),
              ),
              wgsl_blur_vert,
              wgsl_blur_frag,
              layout=blur_layout(),
            ),
          )
      }
      self.filter_pipes[key] = pipe
      pipe
    }
  }
}

///|
/// Byte base of the active frame slot inside `cfmat_ssbo`.
fn Renderer2D::slot_cfmat_base(self : Renderer2D) -> Int {
  (self.active_slot % 2) * CFMAT_SLOTS * CFMAT_BYTES
}

///|
/// Reserve a color-matrix slot for the inline filter path. Matrices are keyed
/// by their float payload so repeated paints share one upload per frame.
/// Returns the 1-based slot index for the prim instance (`0` = no filter).
fn Renderer2D::push_cf_matrix(
  self : Renderer2D,
  cf : ColorFilter,
) -> Float raise @rhi.RhiError {
  let m = match cf.as_matrix() {
    Some(m) => m
    None => ColorFilter::identity_matrix()
  }
  let mut key = ""
  for i = 0; i < 20; i = i + 1 {
    key = key + m[i].to_string()
    key = key + ","
  }
  match self.cf_slot_map.get(key) {
    Some(idx) => return Float::from_int(idx + 1)
    None => ()
  }
  let idx = if self.cf_slot_cursor < CFMAT_SLOTS {
    let i = self.cf_slot_cursor
    self.cf_slot_cursor = i + 1
    i
  } else {
    // Pool exhausted: reuse slot 0. Degrades to "wrong matrix for prims 257+"
    // instead of corrupting the whole batch.
    0
  }
  let upload : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
  for i = 0; i < 20; i = i + 1 {
    upload[i] = m[i]
  }
  self.cfmat_ssbo.upload_floats(upload, self.slot_cfmat_base() + idx * CFMAT_BYTES, 20)
  self.cf_slot_map[key] = idx
  Float::from_int(idx + 1)
}

///|
/// Configure the working-space pipeline (working space, offscreen texture
/// format, linear blending).
pub fn Renderer2D::set_color_config(self : Renderer2D, config : ColorConfig) -> Unit {
  self.color_config = config
}

///|
/// Color format used for pooled offscreen layer targets.
fn Renderer2D::layer_color_format(self : Renderer2D) -> @rhi.TextureFormat {
  self.color_config.offscreen_format
}

///|
/// Copy `region` (pixels of the currently active target) into a pooled
/// texture. The current render pass must already be suspended.
fn Renderer2D::snapshot_region(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : @rhi.Texture,
  region : Rect,
) -> (@rhi.Texture, Int, Int) raise @rhi.RhiError {
  let rw = @tmath.max_f((1.0 : Float), region.width).to_int()
  let rh = @tmath.max_f((1.0 : Float), region.height).to_int()
  let (dst, _) = self.rt_pool.acquire(rw, rh, with_depth_stencil=false, slot=self.active_rt_slot)
  let dw = Float::from_int(dst.width())
  let dh = Float::from_int(dst.height())
  let tw = Float::from_int(src.width())
  let th = Float::from_int(src.height())
  let u0 = region.x / tw
  let v0 = region.y / th
  let u1 = region.right() / tw
  let v1 = region.bottom() / th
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
    pass.set_scissor(0, 0, rw, rh)
    pass.bind_pipeline(self.blur_pipe)
    pass.bind_texture(self.blur_pipe, 0, src, self.sampler)
    pass.bind_storage(self.blur_pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(self.blur_pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(rw) / dw,
      Float::from_int(rh) / dh,
      u0,
      v0,
      u1,
      v1,
      (0.0 : Float),
      (0.0 : Float),
      dw,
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
  (dst, rw, rh)
}

///|
/// Draw one advanced-blend quad with the shared `filter_pass` push layout:
/// dst_rect(4) | uv0(4) | uv1(4) | params(4) | coeffs(4) | misc(4).
/// Runs inside the *currently open* render pass with the Opaque blend, so the
/// composite result replaces the target pixels (the shader folded the
/// destination snapshot in itself).
fn Renderer2D::draw_advanced_blend_quad(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  pipe : @rhi.Pipeline,
  src_tex : @rhi.Texture,
  dst_tex : @rhi.Texture,
  uv0 : (Float, Float, Float, Float),
  uv1 : (Float, Float, Float, Float),
  dst_rect_px : Rect,
  mode_idx : Int,
  alpha : Float,
) -> Unit raise @rhi.RhiError {
  let aw_f = Float::from_int(self.active_w)
  let ah_f = Float::from_int(self.active_h)
  cmd.set_scissor(
    self.cur_scissor.x.to_int(),
    self.cur_scissor.y.to_int(),
    self.cur_scissor.width.to_int(),
    self.cur_scissor.height.to_int(),
  )
  cmd.bind_pipeline(pipe)
  cmd.bind_texture(pipe, 0, src_tex, self.sampler)
  cmd.bind_texture(pipe, 1, dst_tex, self.sampler)
  cmd.push_constants_floats(pipe, [
    dst_rect_px.x / aw_f,
    dst_rect_px.y / ah_f,
    dst_rect_px.width / aw_f,
    dst_rect_px.height / ah_f,
    uv0.0,
    uv0.1,
    uv0.2,
    uv0.3,
    uv1.0,
    uv1.1,
    uv1.2,
    uv1.3,
    dst_rect_px.width,
    dst_rect_px.height,
    (0.0 : Float),
    Float::from_int(mode_idx),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
    alpha,
    (0.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
  ], 0)
  cmd.draw(6, 1)
}

///|
/// Suspend the active pass, snapshot `rect` of the active target, reopen the
/// pass with Load and draw `src` over the snapshot with the programmable
/// advanced blend. This is the whole two-tier strategy for the 15 modes that
/// fixed-function blending cannot express.
fn Renderer2D::composite_advanced(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : @rhi.Texture,
  src_u0 : Float,
  src_v0 : Float,
  src_u1 : Float,
  src_v1 : Float,
  dst_rect_px : Rect,
  mode : BlendMode2D,
  alpha : Float,
) -> Unit raise @rhi.RhiError {
  let otex = self.active_tex.unwrap()
  let ods = self.active_ds.unwrap()
  let ow = self.active_w
  let oh = self.active_h
  // Clip the snapshot to what can actually affect the target.
  let region = dst_rect_px.intersect(
    Rect::new((0.0 : Float), (0.0 : Float), Float::from_int(ow), Float::from_int(oh)),
  )
  if region.is_empty() {
    return
  }
  cmd.end_render_pass()
  let (snap, _sw, _sh) = self.snapshot_region(cmd, otex, region)
  self.begin_target_pass(cmd, otex, ods, ow, oh, @rhi.LoadOp::Load, Color::transparent(), @rhi.LoadOp::Load)
  let fi = color_format_index(self.cur_color_format)
  let pipe = self.filter_pipe_for(FP_ADVANCED, fi)
  // Map the source uv rect onto the snapshot region: both cover the same
  // destination area, so scale the source rect by region/dst_rect.
  let sx = if dst_rect_px.width > (0.0 : Float) {
    region.width / dst_rect_px.width
  } else {
    (1.0 : Float)
  }
  let sy = if dst_rect_px.height > (0.0 : Float) {
    region.height / dst_rect_px.height
  } else {
    (1.0 : Float)
  }
  let u0 = src_u0 + (region.x - dst_rect_px.x) / @tmath.max_f((1.0 : Float), dst_rect_px.width) * (src_u1 - src_u0)
  let v0 = src_v0 + (region.y - dst_rect_px.y) / @tmath.max_f((1.0 : Float), dst_rect_px.height) * (src_v1 - src_v0)
  let u1 = u0 + (src_u1 - src_u0) * sx
  let v1 = v0 + (src_v1 - src_v0) * sy
  let tw = Float::from_int(snap.width())
  let th = Float::from_int(snap.height())
  self.draw_advanced_blend_quad(
    cmd,
    pipe,
    src,
    snap,
    (u0, v0, u1, v1),
    ((0.0 : Float), (0.0 : Float), region.width / tw, region.height / th),
    region,
    mode.index(),
    alpha,
  )
}

// --------------------------------------------------------------------------- //
// ImageFilter DAG evaluation
// --------------------------------------------------------------------------- //

///|
/// uv rect of `filter-local` rect `r` as seen through `src`'s content->uv
/// mapping (used when a quad larger than the source content samples it).
fn map_uv_for(src : FilterSource, r : Rect) -> (Float, Float, Float, Float) {
  let w = src.content.width
  let h = src.content.height
  let su = if w > (0.0 : Float) { (src.u1 - src.u0) / w } else { (0.0 : Float) }
  let sv = if h > (0.0 : Float) { (src.v1 - src.v0) / h } else { (0.0 : Float) }
  (
    src.u0 + (r.x - src.content.x) * su,
    src.v0 + (r.y - src.content.y) * sv,
    src.u0 + (r.right() - src.content.x) * su,
    src.v0 + (r.bottom() - src.content.y) * sv,
  )
}

///|
/// Resolve a `FilterInput` against the current source graphic.
fn Renderer2D::eval_filter_input(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  input : FilterInput,
  src : FilterSource,
) -> FilterSource raise @rhi.RhiError {
  match input {
    FilterInput::SourceGraphic | FilterInput::Backdrop => src
    FilterInput::Filter(f) => self.eval_filter(cmd, f, src)
  }
}

///|
/// Evaluate one DAG node. Contract: `src` must be a live texture; the result
/// may alias `src` for coordinate-only nodes (Offset / Crop). Every pass this
/// opens runs between render passes, so callers must not hold a pass open.
fn Renderer2D::eval_filter(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  f : ImageFilter,
  src : FilterSource,
) -> FilterSource raise @rhi.RhiError {
  if src.is_empty() {
    return src
  }
  let fi = color_format_index(self.layer_color_format())
  match f {
    Blur(sx, sy, tile, _) => {
      let reach = (3.0 : Float) * @tmath.max_f(sx, sy)
      let out_content = src.content.inflate_xy(reach, reach)
      if out_content.is_empty() {
        return src
      }
      let (tex, w, h) = self.run_blur_passes(
        cmd,
        src.tex,
        src.content.width.to_int(),
        src.content.height.to_int(),
        sx,
        sy,
        tile~,
        src_u0=src.u0,
        src_v0=src.v0,
        src_u1=src.u1,
        src_v1=src.v1,
      )
      let tw = Float::from_int(tex.width())
      let th = Float::from_int(tex.height())
      {
        tex,
        content: out_content,
        u0: (0.0 : Float),
        v0: (0.0 : Float),
        u1: Float::from_int(w) / tw,
        v1: Float::from_int(h) / th,
      }
    }
    Offset(dx, dy, _) =>
      { ..src, content: src.content.offset(dx, dy) }
    Crop(rect, _tile, _) => {
      // Tile-filled crops degrade to Clamp for now: the cropped rect is
      // intersected and the uv rect follows it.
      let c = src.content.intersect(rect)
      if c.is_empty() {
        { ..src, content: c }
      } else {
        let (u0, v0, u1, v1) = map_uv_for(src, c)
        { ..src, content: c, u0, v0, u1, v1 }
      }
    }
    Dilate(rx, ry, _) => self.eval_morphology(cmd, src, rx, ry, true, fi)
    Erode(rx, ry, _) => self.eval_morphology(cmd, src, rx, ry, false, fi)
    ColorFilterNode(cf, _) => self.eval_color_filter(cmd, cf, src, fi)
    MatrixTransform(m, _filter, _) => self.eval_matrix_transform(cmd, m, src, fi)
    DropShadow(dx, dy, sx, sy, color, shadow_only, _) =>
      self.eval_drop_shadow(cmd, src, dx, dy, sx, sy, color, shadow_only)
    Blend(mode, a_in, b_in) => {
      let a = self.eval_filter_input(cmd, a_in, src)
      let b = self.eval_filter_input(cmd, b_in, src)
      if a.is_empty() && b.is_empty() {
        return src
      }
      if a.is_empty() {
        return b
      }
      if b.is_empty() {
        // `a` over nothing: the composite still needs the blend function
        // against transparent black, which the advanced shader handles.
        return self.composite_two(cmd, a, a, mode)
      }
      self.composite_two(cmd, a, b, mode)
    }
    Arithmetic(k1, k2, k3, k4, enforce, a_in, b_in) => {
      let a = self.eval_filter_input(cmd, a_in, src)
      let b = self.eval_filter_input(cmd, b_in, src)
      if a.is_empty() || b.is_empty() {
        return src
      }
      let out = a.content.union(b.content)
      let (rt, _) = self.rt_pool.acquire(
        out.width.to_int(),
        out.height.to_int(),
        with_depth_stencil=false,
        slot=self.active_rt_slot,
        color_format=self.layer_color_format(),
      )
      let dw = Float::from_int(rt.width())
      let dh = Float::from_int(rt.height())
      cmd.render_pass([
        @rhi.RenderTargetDesc::new(
          rt.id(),
          load_op=@rhi.LoadOp::Clear,
          store_op=@rhi.StoreOp::Store,
          clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
        ),
      ],
      fn(pass) {
        pass.set_viewport((0.0 : Float), (0.0 : Float), dw, dh)
        pass.set_scissor(0, 0, out.width.to_int(), out.height.to_int())
        let pipe = self.filter_pipe_for(FP_ARITHMETIC, fi)
        pass.bind_pipeline(pipe)
        pass.bind_texture(pipe, 0, a.tex, self.sampler)
        pass.bind_texture(pipe, 1, b.tex, self.sampler)
        let auv = map_uv_for(a, out)
        let buv = map_uv_for(b, out)
        let ux = out.x - out.x
        let _ = ux
        pass.push_constants_floats(pipe, [
          (0.0 : Float),
          (0.0 : Float),
          Float::from_int(out.width.to_int()) / dw,
          Float::from_int(out.height.to_int()) / dh,
          auv.0,
          auv.1,
          auv.2,
          auv.3,
          buv.0,
          buv.1,
          buv.2,
          buv.3,
          Float::from_int(out.width.to_int()),
          Float::from_int(out.height.to_int()),
          (0.0 : Float),
          (10.0 : Float),
          k1,
          k2,
          k3,
          k4,
          (1.0 : Float),
          (0.0 : Float),
          (if enforce { (1.0 : Float) } else { (0.0 : Float) }),
          (0.0 : Float),
        ], 0)
        pass.draw(6, 1)
      },
      )
      let tw = Float::from_int(rt.width())
      let th = Float::from_int(rt.height())
      {
        tex: rt,
        content: out,
        u0: (0.0 : Float),
        v0: (0.0 : Float),
        u1: Float::from_int(out.width.to_int()) / tw,
        v1: Float::from_int(out.height.to_int()) / th,
      }
    }
    Compose(outer, inner) => {
      let mid = self.eval_filter(cmd, inner, src)
      self.eval_filter(cmd, outer, mid)
    }
  }
}

///|
/// Two-input combine: draw `b` plain, then `a` over it with the programmable
/// blend `mode`, into one pooled target. The advanced composite inside
/// `composite_texture` snapshots the just-drawn `b` automatically.
fn Renderer2D::composite_two(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  a : FilterSource,
  b : FilterSource,
  mode : BlendMode2D,
) -> FilterSource raise @rhi.RhiError {
  let out = a.content.union(b.content)
  let (rt, _) = self.rt_pool.acquire(
    out.width.to_int(),
    out.height.to_int(),
    with_depth_stencil=true,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let rds = self.rt_pool.acquire_depth(
    rt.width(),
    rt.height(),
    slot=self.active_rt_slot,
  )
  self.begin_target_pass(
    cmd,
    rt,
    rds,
    rt.width(),
    rt.height(),
    @rhi.LoadOp::Clear,
    Color::transparent(),
    @rhi.LoadOp::Clear,
  )
  let saved_xf = self.cur_transform
  let saved_scissor = self.cur_scissor
  self.cur_transform = Matrix3::translate(-out.x, -out.y)
  self.cur_scissor = Rect::new((0.0 : Float), (0.0 : Float), out.width, out.height)
  let b_uv = map_uv_for(b, out)
  self.composite_texture(
    cmd,
    b.tex,
    b_uv.0,
    b_uv.1,
    b_uv.2,
    b_uv.3,
    b.content.offset(-out.x, -out.y),
    Color::white(),
    BlendMode2D::SrcOver,
    None,
  )
  let a_uv = map_uv_for(a, out)
  self.composite_texture(
    cmd,
    a.tex,
    a_uv.0,
    a_uv.1,
    a_uv.2,
    a_uv.3,
    a.content.offset(-out.x, -out.y),
    Color::white(),
    mode,
    None,
  )
  self.flush_prims(cmd)
  cmd.end_render_pass()
  self.cur_transform = saved_xf
  self.cur_scissor = saved_scissor
  let tw = Float::from_int(rt.width())
  let th = Float::from_int(rt.height())
  {
    tex: rt,
    content: out,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(out.width.to_int()) / tw,
    v1: Float::from_int(out.height.to_int()) / th,
  }
}

///|
/// Separable dilate / erode: horizontal then vertical min/max passes.
fn Renderer2D::eval_morphology(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : FilterSource,
  rx : Float,
  ry : Float,
  dilate : Bool,
  fi : Int,
) -> FilterSource raise @rhi.RhiError {
  let out = if dilate {
    src.content.inflate_xy(rx, ry)
  } else {
    src.content.inset_xy(rx, ry)
  }
  if out.is_empty() {
    return { ..src, content: out }
  }
  let mode = if dilate { (0.0 : Float) } else { (1.0 : Float) }
  // Horizontal
  let (tmp, _) = self.rt_pool.acquire(
    out.width.to_int(),
    src.content.height.to_int(),
    with_depth_stencil=false,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  self.run_morphology_pass(
    cmd,
    tmp,
    out.width.to_int(),
    src.content.height.to_int(),
    src,
    Rect::new(out.x, src.content.y, out.width, src.content.height),
    mode,
    0.0,
    rx,
    fi,
  )
  let tmp_src : FilterSource = {
    tex: tmp,
    content: Rect::new(out.x, src.content.y, out.width, src.content.height),
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(out.width.to_int()) / Float::from_int(tmp.width()),
    v1: Float::from_int(src.content.height.to_int()) / Float::from_int(tmp.height()),
  }
  // Vertical
  let (dst, _) = self.rt_pool.acquire(
    out.width.to_int(),
    out.height.to_int(),
    with_depth_stencil=false,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  self.run_morphology_pass(
    cmd,
    dst,
    out.width.to_int(),
    out.height.to_int(),
    tmp_src,
    Rect::new(out.x, out.y, out.width, out.height),
    mode,
    1.0,
    ry,
    fi,
  )
  let tw = Float::from_int(dst.width())
  let th = Float::from_int(dst.height())
  {
    tex: dst,
    content: out,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(out.width.to_int()) / tw,
    v1: Float::from_int(out.height.to_int()) / th,
  }
}

///|
/// One morphology pass. `region` is the destination content rect in target
/// pixels; `sample_rect` is the source content rect in filter-local space.
fn Renderer2D::run_morphology_pass(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  dst : @rhi.Texture,
  dw_px : Int,
  dh_px : Int,
  src : FilterSource,
  sample_rect : Rect,
  mode : Float,
  direction : Float,
  radius : Float,
  fi : Int,
) -> Unit raise @rhi.RhiError {
  let dw = Float::from_int(dst.width())
  let dh = Float::from_int(dst.height())
  let uv = map_uv_for(src, sample_rect)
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
    pass.set_scissor(0, 0, dw_px, dh_px)
    let pipe = self.filter_pipe_for(FP_MORPHOLOGY, fi)
    pass.bind_pipeline(pipe)
    pass.bind_texture(pipe, 0, src.tex, self.sampler)
    pass.push_constants_floats(pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(dw_px) / dw,
      Float::from_int(dh_px) / dh,
      uv.0,
      uv.1,
      uv.2,
      uv.3,
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(dw_px),
      Float::from_int(dh_px),
      (0.0 : Float),
      mode,
      Float::from_int(src.content.width.to_int()),
      Float::from_int(src.content.height.to_int()),
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      direction,
      radius,
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  },
  )
}

///|
/// ColorFilterNode evaluation. Affine chains ride the shared ColorMatBuf
/// (mode 11), gamma filters use the dedicated transfer mode (13) and Table
/// uploads a 256x4 LUT texture (mode 12, cached by payload).
fn Renderer2D::eval_color_filter(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  cf : ColorFilter,
  src : FilterSource,
  fi : Int,
) -> FilterSource raise @rhi.RhiError {
  let (mode, lut_tex) : (Float, @rhi.Texture?) = match cf {
    ColorFilter::Table(r, g, b, a) => {
      let tex = self.lut_texture_for(r, g, b, a)
      (12.0, Some(tex))
    }
    ColorFilter::LinearToSrgbGamma => (13.0, None)
    ColorFilter::SrgbToLinearGamma => (13.0, None)
    _ =>
      match color_filter_matrix(cf) {
        Some(m) => {
          self.color_mat_ssbo.upload_floats(m, self.slot_cmat_base(), 20)
          (11.0, None)
        }
        None => return src
      }
  }
  let cw = src.content.width.to_int()
  let ch = src.content.height.to_int()
  let (rt, _) = self.rt_pool.acquire(
    cw,
    ch,
    with_depth_stencil=false,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let dw = Float::from_int(rt.width())
  let dh = Float::from_int(rt.height())
  let gamma_dir = match cf {
    ColorFilter::SrgbToLinearGamma => (0.0 : Float)
    _ => (1.0 : Float)
  }
  cmd.render_pass([
    @rhi.RenderTargetDesc::new(
      rt.id(),
      load_op=@rhi.LoadOp::Clear,
      store_op=@rhi.StoreOp::Store,
      clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
    ),
  ],
  fn(pass) {
    pass.set_viewport((0.0 : Float), (0.0 : Float), dw, dh)
    pass.set_scissor(0, 0, cw, ch)
    let pipe = self.filter_pipe_for(FP_ARITHMETIC, fi)
    pass.bind_pipeline(pipe)
    pass.bind_texture(pipe, 0, src.tex, self.sampler)
    match lut_tex {
      Some(t) => pass.bind_texture(pipe, 1, t, self.sampler)
      None => pass.bind_texture(pipe, 1, src.tex, self.sampler)
    }
    pass.bind_storage(pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(cw) / dw,
      Float::from_int(ch) / dh,
      src.u0,
      src.v0,
      src.u1,
      src.v1,
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(cw),
      Float::from_int(ch),
      (0.0 : Float),
      mode,
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      gamma_dir,
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  },
  )
  {
    tex: rt,
    content: src.content,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(cw) / dw,
    v1: Float::from_int(ch) / dh,
  }
}

///|
/// 256x4 RGBA8 LUT texture cache (rows R/G/B/A), keyed by the payload hash.
fn Renderer2D::lut_texture_for(
  self : Renderer2D,
  r : Bytes,
  g : Bytes,
  b : Bytes,
  a : Bytes,
) -> @rhi.Texture raise @rhi.RhiError {
  let key = fnv_hash4(r, g, b, a)
  match self.lut_cache.get(key) {
    Some(t) => return t
    None => ()
  }
  let pixels : Array[Byte] = Array::make(256 * 4 * 4, b'\x00')
  for y = 0; y < 4; y = y + 1 {
    let src_row = match y {
      0 => r
      1 => g
      2 => b
      _ => a
    }
    for x = 0; x < 256; x = x + 1 {
      let v : Byte = if x < src_row.length() { src_row[x] } else { b'\xff' }
      // The shader samples the red channel of each row, so the ramp byte
      // goes to offset +0; the other channels stay 0.
      let o = (y * 256 + x) * 4
      pixels[o] = v
    }
  }
  let tex = self.dev.create_texture_format(256, 4, @rhi.TextureFormat::RGBA8, Bytes::from_array(pixels))
  self.lut_cache[key] = tex
  tex
}

///|
fn fnv_hash(s : String) -> Int {
  let mut h : UInt = 2166136261
  for ch in s.iter() {
    h = (h ^ ch.to_int().reinterpret_as_uint()) * 16777619
  }
  h.reinterpret_as_int()
}

///|
fn fnv_hash4(a : Bytes, b : Bytes, c : Bytes, d : Bytes) -> Int {
  let mut h : UInt = 2166136261
  for bytes in [a, b, c, d] {
    for i = 0; i < bytes.length(); i = i + 1 {
      h = (h ^ bytes[i].to_int().reinterpret_as_uint()) * 16777619
    }
    h = h * 16777619
  }
  h.reinterpret_as_int()
}

// --------------------------------------------------------------------------- //
// Advanced blending for direct draws
// --------------------------------------------------------------------------- //

///|
/// True when `op` is a direct draw whose paint carries a programmable blend
/// mode. Non-draw ops (and text ops, which the pass builder forces to
/// SrcOver) resolve to a default paint and return false.
fn op_blend_is_advanced(op : DrawOp) -> Bool {
  match op {
    DrawOp::DrawRect(_, _)
    | DrawOp::DrawRRect(_, _)
    | DrawOp::DrawCircle(_, _, _)
    | DrawOp::DrawLine(_, _, _)
    | DrawOp::DrawPath(_, _)
    | DrawOp::DrawImage(_, _, _, _)
    | DrawOp::DrawVertices(_, _, _, _) => !paint_of(op).blend_mode.is_hardware_blended()
    _ => false
  }
}

///|
/// Rewrite every paint blend mode in `op` to `mode` (used to render advanced
/// blend content neutrally into the offscreen source, and to demote when a
/// stencil clip cannot be reproduced there).
fn rewrite_op_blend(op : DrawOp, mode : BlendMode2D) -> DrawOp {
  let set = fn(p : Paint) -> Paint { { ..p, blend_mode: mode } }
  match op {
    DrawOp::DrawRect(r, p) => DrawOp::DrawRect(r, set(p))
    DrawOp::DrawRRect(rr, p) => DrawOp::DrawRRect(rr, set(p))
    DrawOp::DrawCircle(c, rad, p) => DrawOp::DrawCircle(c, rad, set(p))
    DrawOp::DrawLine(a, b, p) => DrawOp::DrawLine(a, b, set(p))
    DrawOp::DrawPath(p, paint) => DrawOp::DrawPath(p, set(paint))
    DrawOp::DrawImage(i, s, d, p) => DrawOp::DrawImage(i, s, d, set(p))
    DrawOp::DrawVertices(v, idx, p, img) => DrawOp::DrawVertices(v, idx, set(p), img)
    _ => op
  }
}

///|
/// Device-space bounds of a direct draw op (stroke padding included).
fn op_device_bounds(op : DrawOp, xf : Matrix3) -> Rect {
  let stroke_pad = fn(p : Paint) -> Float {
    if p.style == PaintStyle::Fill {
      (0.0 : Float)
    } else {
      p.stroke_width * (0.5 : Float)
    }
  }
  let raw = match op {
    DrawOp::DrawRect(r, p) => r.inflate(stroke_pad(p))
    DrawOp::DrawRRect(rr, p) => rr.rect.inflate(stroke_pad(p))
    DrawOp::DrawCircle(c, rad, p) =>
      Rect::new(c.x - rad, c.y - rad, rad * (2.0 : Float), rad * (2.0 : Float)).inflate(stroke_pad(p))
    DrawOp::DrawLine(a, b, p) => {
      let x0 = @tmath.min_f(a.x, b.x)
      let y0 = @tmath.min_f(a.y, b.y)
      let x1 = @tmath.max_f(a.x, b.x)
      let y1 = @tmath.max_f(a.y, b.y)
      Rect::from_ltrb(x0, y0, x1, y1).inflate(p.stroke_width * (0.5 : Float))
    }
    DrawOp::DrawPath(p, paint) => p.bounds().inflate(stroke_pad(paint))
    DrawOp::DrawImage(_, _, dst, _) => dst
    _ => Rect::zero()
  }
  if raw.is_empty() {
    return Rect::zero()
  }
  xf.map_rect(raw)
}

///|
/// Render one advanced-blend draw: content into a tight offscreen, a
/// destination snapshot taken while the pass is suspended, then the
/// programmable composite over the reopened parent pass.
fn Renderer2D::replay_advanced_blend_op(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  op : DrawOp,
) -> Unit raise @rhi.RhiError {
  let paint = paint_of(op)
  // A live stencil clip cannot be reproduced inside the offscreen (the clip
  // ops are long gone). Demote to SrcOver rather than corrupt the stencil.
  if self.has_stencil_clip || self.active_tex is None {
    self.replay_op(cmd, rewrite_op_blend(op, BlendMode2D::SrcOver))
    return
  }
  let bounds = op_device_bounds(op, self.cur_transform)
    .intersect(self.cur_scissor)
    .pixel_snapped()
  if bounds.is_empty() {
    return
  }
  let otex = self.active_tex.unwrap()
  let ods = self.active_ds.unwrap()
  let ow = self.active_w
  let oh = self.active_h
  let parent_xf = self.cur_transform
  let parent_scissor = self.cur_scissor
  let parent_clip_rrect = self.cur_clip_rrect
  self.flush_path_batch(cmd)
  self.flush_prims(cmd)
  cmd.end_render_pass()
  let (snap, sw, sh) = self.snapshot_region(cmd, otex, bounds)
  // Content pass: neutral SrcOver onto transparent black yields exactly the
  // premultiplied source the blend shader expects.
  let (stex, sds_opt) = self.rt_pool.acquire(
    bounds.width.to_int(),
    bounds.height.to_int(),
    with_depth_stencil=true,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let sds = sds_opt.unwrap()
  self.begin_target_pass(
    cmd,
    stex,
    sds,
    stex.width(),
    stex.height(),
    @rhi.LoadOp::Clear,
    Color::transparent(),
    @rhi.LoadOp::Clear,
  )
  self.cur_transform = parent_xf.concat(Matrix3::translate(-bounds.x, -bounds.y))
  self.cur_scissor = Rect::new((0.0 : Float), (0.0 : Float), bounds.width, bounds.height)
  self.cur_clip_rrect = None
  self.cur_blend = BlendMode2D::SrcOver
  self.has_stencil_clip = false
  self.replay_op(cmd, rewrite_op_blend(op, BlendMode2D::SrcOver))
  self.flush_path_batch(cmd)
  self.flush_prims(cmd)
  cmd.end_render_pass()
  // Composite over the reopened parent pass.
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
  self.cur_transform = parent_xf
  self.cur_scissor = parent_scissor
  self.cur_clip_rrect = parent_clip_rrect
  let fi = color_format_index(self.cur_color_format)
  let pipe = self.filter_pipe_for(FP_ADVANCED, fi)
  let stw = Float::from_int(stex.width())
  let sth = Float::from_int(stex.height())
  let snw = Float::from_int(snap.width())
  let snh = Float::from_int(snap.height())
  self.draw_advanced_blend_quad(
    cmd,
    pipe,
    stex,
    snap,
    (
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(bounds.width.to_int()) / stw,
      Float::from_int(bounds.height.to_int()) / sth,
    ),
    (
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(sw) / snw,
      Float::from_int(sh) / snh,
    ),
    bounds,
    paint.blend_mode.index(),
    (1.0 : Float),
  )
}

///|
/// MatrixTransform evaluation. Axis-aligned scale/translate remaps the uv
/// rect without a pass; anything else samples through the 2x3 affine in
/// mode 14.
fn Renderer2D::eval_matrix_transform(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  m : Matrix3,
  src : FilterSource,
  fi : Int,
) -> FilterSource raise @rhi.RhiError {
  let pure_scale = m.b == (0.0 : Float) && m.c == (0.0 : Float) && !m.has_perspective()
  if pure_scale {
    let content = m.map_rect(src.content)
    let (u0, v0, u1, v1) = map_uv_for(src, content)
    return { ..src, content, u0, v0, u1, v1 }
  }
  let out = map_rect_aabb(m, src.content)
  if out.is_empty() {
    return { ..src, content: out }
  }
  let (rt, _) = self.rt_pool.acquire(
    out.width.to_int(),
    out.height.to_int(),
    with_depth_stencil=false,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let dw = Float::from_int(rt.width())
  let dh = Float::from_int(rt.height())
  // Compose dst-pixel -> source-texture-uv: uv = uv_scale * (M * px_local)
  let su = if src.content.width > (0.0 : Float) {
    (src.u1 - src.u0) / src.content.width
  } else {
    (0.0 : Float)
  }
  let sv = if src.content.height > (0.0 : Float) {
    (src.v1 - src.v0) / src.content.height
  } else {
    (0.0 : Float)
  }
  // px_local = v_px + out.origin (filter-local space); uv = u0 + (pos.x - content.x) * su.
  let m00 = m.a * su
  let m01 = m.c * sv
  let m10 = m.b * su
  let m11 = m.d * sv
  let m02 = src.u0 + (m.tx - src.content.x) * su + (m.c * sv) * (0.0 : Float)
  let m12 = src.v0 + (m.ty - src.content.y) * sv
  let mat : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
  mat[0] = m00
  mat[1] = m01
  mat[2] = m02
  mat[5] = m10
  mat[6] = m11
  mat[7] = m12
  self.color_mat_ssbo.upload_floats(mat, self.slot_cmat_base(), 20)
  cmd.render_pass([
    @rhi.RenderTargetDesc::new(
      rt.id(),
      load_op=@rhi.LoadOp::Clear,
      store_op=@rhi.StoreOp::Store,
      clear_color=@rhi.ClearColor::rgba((0.0 : Float), (0.0 : Float), (0.0 : Float), (0.0 : Float)),
    ),
  ],
  fn(pass) {
    pass.set_viewport((0.0 : Float), (0.0 : Float), dw, dh)
    pass.set_scissor(0, 0, out.width.to_int(), out.height.to_int())
    let pipe = self.filter_pipe_for(FP_ARITHMETIC, fi)
    pass.bind_pipeline(pipe)
    pass.bind_texture(pipe, 0, src.tex, self.sampler)
    pass.bind_texture(pipe, 1, src.tex, self.sampler)
    pass.bind_storage(pipe, 0, self.color_mat_ssbo, self.slot_cmat_base(), 80)
    pass.push_constants_floats(pipe, [
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(out.width.to_int()) / dw,
      Float::from_int(out.height.to_int()) / dh,
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      (1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      Float::from_int(out.width.to_int()),
      Float::from_int(out.height.to_int()),
      (0.0 : Float),
      (14.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (1.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
      (0.0 : Float),
    ], 0)
    pass.draw(6, 1)
  },
  )
  let tw = Float::from_int(rt.width())
  let th = Float::from_int(rt.height())
  {
    tex: rt,
    content: out,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(out.width.to_int()) / tw,
    v1: Float::from_int(out.height.to_int()) / th,
  }
}

///|
/// DropShadow evaluation: blur the source once, then composite the tinted
/// shadow beneath (or instead of, for shadow_only) the original content.
fn Renderer2D::eval_drop_shadow(
  self : Renderer2D,
  cmd : @rhi.CommandBuffer,
  src : FilterSource,
  dx : Float,
  dy : Float,
  sx : Float,
  sy : Float,
  color : Color,
  shadow_only : Bool,
) -> FilterSource raise @rhi.RhiError {
  let reach = (3.0 : Float) * @tmath.max_f(sx, sy)
  let shadow_content = src.content.offset(dx, dy).inflate_xy(reach, reach)
  let out = if shadow_only {
    shadow_content
  } else {
    src.content.union(shadow_content)
  }
  if out.is_empty() {
    return { ..src, content: out }
  }
  if !shadow_only && dx == (0.0 : Float) && dy == (0.0 : Float) && sx <= (0.0 : Float) && sy <= (0.0 : Float) {
    return src
  }
  let (btex, bw, bh) = self.run_blur_passes(
    cmd,
    src.tex,
    src.content.width.to_int(),
    src.content.height.to_int(),
    sx,
    sy,
    src_u0=src.u0,
    src_v0=src.v0,
    src_u1=src.u1,
    src_v1=src.v1,
  )
  let blur_src : FilterSource = {
    tex: btex,
    // The blurred content covers the source content inflated by the blur.
    content: src.content.inflate_xy(reach, reach),
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(bw) / Float::from_int(btex.width()),
    v1: Float::from_int(bh) / Float::from_int(btex.height()),
  }
  let (rt, _) = self.rt_pool.acquire(
    out.width.to_int(),
    out.height.to_int(),
    with_depth_stencil=true,
    slot=self.active_rt_slot,
    color_format=self.layer_color_format(),
  )
  let rds = self.rt_pool.acquire_depth(rt.width(), rt.height(), slot=self.active_rt_slot)
  self.begin_target_pass(
    cmd,
    rt,
    rds,
    rt.width(),
    rt.height(),
    @rhi.LoadOp::Clear,
    Color::transparent(),
    @rhi.LoadOp::Clear,
  )
  let saved_xf = self.cur_transform
  let saved_scissor = self.cur_scissor
  self.cur_transform = Matrix3::translate(-out.x, -out.y)
  self.cur_scissor = Rect::new((0.0 : Float), (0.0 : Float), out.width, out.height)
  // Shadow first (tinted blurred silhouette), then the content on top.
  let s_uv = map_uv_for(blur_src, out)
  self.composite_texture(
    cmd,
    blur_src.tex,
    s_uv.0,
    s_uv.1,
    s_uv.2,
    s_uv.3,
    blur_src.content.offset(-out.x, -out.y),
    color,
    BlendMode2D::SrcOver,
    None,
    mode=(3.0 : Float),
  )
  if !shadow_only {
    let c_uv = map_uv_for(src, out)
    self.composite_texture(
      cmd,
      src.tex,
      c_uv.0,
      c_uv.1,
      c_uv.2,
      c_uv.3,
      src.content.offset(-out.x, -out.y),
      Color::white(),
      BlendMode2D::SrcOver,
      None,
    )
  }
  self.flush_prims(cmd)
  cmd.end_render_pass()
  self.cur_transform = saved_xf
  self.cur_scissor = saved_scissor
  let tw = Float::from_int(rt.width())
  let th = Float::from_int(rt.height())
  {
    tex: rt,
    content: out,
    u0: (0.0 : Float),
    v0: (0.0 : Float),
    u1: Float::from_int(out.width.to_int()) / tw,
    v1: Float::from_int(out.height.to_int()) / th,
  }
}
