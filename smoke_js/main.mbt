// Browser probe for `Renderer2D::render_swapchain`.
//
// The 2D path has two halves: rendering into an offscreen scene texture, and
// presenting that texture to the swapchain. `2d/svg-icons` proves the renderer's
// bookkeeping on either backend but cannot show pixels on the browser (no GPU
// readback), so this probe exists to look at a canvas instead -- with a scene small
// enough that a software rasteriser is not a plausible explanation.
//
// `?blit` swaps the present half for a plain `blit_to_swapchain`, which turns a
// blank canvas into a usable signal: if blitting the scene texture shows the
// scene, the geometry pass worked and the present pipeline did not (and the other
// way round). A probe that cannot localise its own failure has not earned its
// place in the tree.

///|
extern "js" fn js_report(line : String) -> Unit =
  "(line) => { console.log(line); document.title = line; }"

///|
fn report(line : String) -> Unit {
  js_report(line)
}

///|
extern "js" fn js_query() -> String =
  "() => (typeof location !== 'undefined' ? location.search : '')"

///|
fn use_blit() -> Bool {
  js_query().contains("blit")
}


///|
extern "js" fn js_wgsl_words(src : String) -> FixedArray[UInt32] =
  "(src) => { const b = new TextEncoder().encode(src); const out = new Uint32Array(Math.ceil(b.length / 4)); for (let i = 0; i < b.length; i++) out[i >> 2] |= b[i] << ((i & 3) * 8); return out; }"

///|
const RAW_VERT : String =
  #|@vertex
  #|fn vs_main(@builtin(vertex_index) i : u32) -> @builtin(position) vec4<f32> {
  #|  var p = array<vec2<f32>, 3>(vec2<f32>(-0.9, -0.9), vec2<f32>(0.9, -0.9), vec2<f32>(0.0, 0.9));
  #|  return vec4<f32>(p[i], 0.0, 1.0);
  #|}

///|
const RAW_FRAG : String =
  #|@fragment
  #|fn fs_main() -> @location(0) vec4<f32> {
  #|  return vec4<f32>(1.0, 0.0, 1.0, 1.0);
  #|}

///|
/// `?raw` draws one hand-written triangle into the same kind of target the
/// renderer uses -- an offscreen attachment with a depth/stencil slice -- and
/// blits it. It is the control experiment: it shares the pass, the target and the
/// blit with `Renderer2D`, and shares no shader, no bind group and no storage
/// buffer with it.
async fn raw_probe(
  dev : @rhi.Device,
  sc : @rhi.Swapchain,
  rt : @rhi.Texture,
) -> Unit raise @rhi.RhiError {
  let depth = dev.create_depth_texture_format(
    320,
    200,
    @rhi.TextureFormat::Depth24Stencil8,
    @rhi.SampleCount::X1,
  )
  let pipe = dev.create_graphics_pipeline(
    @rhi.PipelineDesc::new(
      js_wgsl_words(RAW_VERT),
      js_wgsl_words(RAW_FRAG),
      vert_entry="vs_main",
      frag_entry="fs_main",
      color_format=@rhi.TextureFormat::RGBA8,
      depth_format=@rhi.TextureFormat::Depth24Stencil8,
    ),
  )
  for i = 0; i < 2; i = i + 1 {
    // One command buffer for both passes, exactly like `render_swapchain`: the
    // offscreen pass and the canvas pass are recorded before either is submitted.
    let cb = sc.begin_frame_commands()
    cb.begin_render_pass(
      [
        @rhi.RenderTargetDesc::new(
          rt.id(),
          load_op=@rhi.LoadOp::Clear,
          clear_color=@rhi.ClearColor::rgba(0.0, 0.0, 0.25, 1.0),
        ),
      ],
      @rhi.DepthTargetDesc::new(depth.id(), clear_depth=1.0),
    )
    cb.bind_pipeline(pipe)
    cb.draw(3, 1)
    cb.end_render_pass()
    // `blit_to_swapchain` is a sampling pass of its own, not a copy: it must not
    // be nested inside a canvas pass, which is why it is called here directly.
    // The screenshot then says which step produced the pixels -- magenta = the
    // triangle rasterised, dark blue = the target holds only its clear.
    cb.blit_to_swapchain(rt, sc)
    sc.end_frame(cb)
    @async.sleep(16)
  }
  depth.destroy()
  pipe.destroy()
}

///|
fn use_raw() -> Bool {
  js_query().contains("raw")
}


///|
/// The same triangle, but with the two things `prim2d` does and the control probe
/// does not: the positions come from a **storage buffer** and the draw is
/// **instanced**. If this rasterises, the backend is not the problem and the
/// difference lives in the generated WGSL or in how the renderer fills the
/// descriptor.
const STORAGE_VERT : String =
  #|@group(0) @binding(0) var<storage> verts : array<vec2<f32>>;
  #|@vertex
  #|fn vs_main(@builtin(vertex_index) i : u32) -> @builtin(position) vec4<f32> {
  #|  return vec4<f32>(verts[i], 0.0, 1.0);
  #|}

///|
async fn storage_probe(
  dev : @rhi.Device,
  sc : @rhi.Swapchain,
  rt : @rhi.Texture,
) -> Unit raise @rhi.RhiError {
  let depth = dev.create_depth_texture_format(
    320,
    200,
    @rhi.TextureFormat::Depth24Stencil8,
    @rhi.SampleCount::X1,
  )
  let pipe = dev.create_graphics_pipeline(
    @rhi.PipelineDesc::new(
      js_wgsl_words(STORAGE_VERT),
      js_wgsl_words(RAW_FRAG),
      vert_entry="vs_main",
      frag_entry="fs_main",
      color_format=@rhi.TextureFormat::RGBA8,
      depth_format=@rhi.TextureFormat::Depth24Stencil8,
      storage_slots=1,
    ),
  )
  let buf = dev.create_buffer_usage(
    24,
    @rhi.BufferUsage::storage(),
    @rhi.MemoryLocation::CpuToGpu,
  )
  let verts : FixedArray[Float] = FixedArray::make(6, 0.0)
  verts[0] = -0.9
  verts[1] = -0.9
  verts[2] = 0.9
  verts[3] = -0.9
  verts[4] = 0.0
  verts[5] = 0.9
  buf.upload_floats(verts, 0, -1)
  for i = 0; i < 2; i = i + 1 {
    let cb = sc.begin_frame_commands()
    cb.begin_render_pass(
      [
        @rhi.RenderTargetDesc::new(
          rt.id(),
          load_op=@rhi.LoadOp::Clear,
          clear_color=@rhi.ClearColor::rgba(0.0, 0.0, 0.25, 1.0),
        ),
      ],
      @rhi.DepthTargetDesc::new(depth.id(), clear_depth=1.0),
    )
    cb.bind_pipeline(pipe)
    cb.bind_storage(pipe, 0, buf, 0, 24)
    cb.draw_instanced(3, 1, 0, 0)
    cb.end_render_pass()
    cb.blit_to_swapchain(rt, sc)
    sc.end_frame(cb)
    @async.sleep(16)
  }
  buf.destroy()
  depth.destroy()
  pipe.destroy()
}

///|
fn use_storage() -> Bool {
  js_query().contains("storage")
}


///|
/// The renderer's *own* prim2d shaders and binding numbers, driven from outside the
/// renderer with one hand-built instance. It shares the shader, the layout and the
/// draw shape with `Renderer2D` and shares none of its bookkeeping, so the answer
/// splits the problem in two: a green rect means the renderer fills something
/// wrong, no rect means the shader or the layout is wrong.
async fn prim2d_probe(
  dev : @rhi.Device,
  sc : @rhi.Swapchain,
  rt : @rhi.Texture,
) -> Unit raise @rhi.RhiError {
  let depth = dev.create_depth_texture_format(
    320,
    200,
    @rhi.TextureFormat::Depth24Stencil8,
    @rhi.SampleCount::X1,
  )
  // `?vs` keeps the renderer's vertex shader and swaps in a constant fragment, so
  // a magenta rect means the vertex stage is fine and the fragment stage is what
  // produces nothing.
  // `?prim2d` drives the renderer's own shaders and layout with one hand-built
  // instance. A blank frame from here and a filled one from `?raw` is what once
  // separated "the backend cannot draw" from "the renderer fills something
  // wrong" -- the answer (in ADR-005 7.7) is the latter's opposite: the renderer
  // was right and this probe's instance carried a UV rect into an empty atlas.
  let frag_wgsl = @t2d.wgsl_prim2d_frag
  let vert_wgsl = @t2d.wgsl_prim2d_vert
  let desc = @rhi.PipelineDesc::new(
    js_wgsl_words(vert_wgsl),
    js_wgsl_words(frag_wgsl),
    vert_entry="main",
    frag_entry="main",
    texture_slots=3,
    storage_slots=2,
    push_constant_size=64,
    color_format=@rhi.TextureFormat::RGBA8,
    depth_format=@rhi.TextureFormat::Depth24Stencil8,
    blend_mode=@rhi.BlendMode::Premultiplied,
  )
  let pipe = dev.create_graphics_pipeline({
    ..desc,
    layout: {
      texture_base: @t2d.wgsl_prim2d_texture_base,
      sampler_base: @t2d.wgsl_prim2d_sampler_base,
      storage_base: @t2d.wgsl_prim2d_storage_base,
      uniform_base: 0,
      push: @t2d.wgsl_prim2d_push_binding,
    },
  })
  // One Prim2D: a full-target green fill, kind 0 (rounded rect), identity transform.
  let prims : FixedArray[Float] = FixedArray::make(48, 0.0)
  prims[0] = 0.0
  prims[1] = 0.0
  prims[2] = 320.0
  prims[3] = 200.0
  prims[8] = 0.0
  prims[9] = 1.0
  prims[10] = 0.0
  prims[11] = 1.0
  prims[16] = 0.0
  prims[17] = 0.0
  prims[18] = 1.0
  prims[19] = 1.0
  prims[24] = 1.0
  prims[25] = 0.0
  prims[28] = 0.0
  prims[29] = 1.0
  let prim_buf = dev.create_buffer_usage(192, @rhi.BufferUsage::storage(), @rhi.MemoryLocation::CpuToGpu)
  prim_buf.upload_floats(prims, 0, -1)
  // One GradientStop is 32 B (two vec4); the shader's binding minimum is that.
  let grad_buf = dev.create_buffer_usage(32, @rhi.BufferUsage::storage(), @rhi.MemoryLocation::CpuToGpu)
  grad_buf.upload_floats(FixedArray::make(8, 0.0), 0, -1)
  let atlas = dev.create_render_target(1, 1, @rhi.TextureFormat::RGBA8, @rhi.SampleCount::X1)
  // kind 0 multiplies the fill by the colour atlas when the instance carries a UV
  // rect, so the atlas has to hold white or the fill comes out multiplied by zero.
  atlas.upload_subregion(0, 0, 1, 1, b"\xff\xff\xff\xff", 0, 0)
  let sampler = dev.create_sampler_desc(@rhi.SamplerDesc::new())
  for i = 0; i < 2; i = i + 1 {
    let cb = sc.begin_frame_commands()
    cb.begin_render_pass(
      [
        @rhi.RenderTargetDesc::new(
          rt.id(),
          load_op=@rhi.LoadOp::Clear,
          clear_color=@rhi.ClearColor::rgba(0.0, 0.0, 0.25, 1.0),
        ),
      ],
      @rhi.DepthTargetDesc::new(depth.id(), clear_depth=1.0),
    )
    cb.bind_pipeline(pipe)
    // Bind exactly what this rung's shaders declare: `layout: "auto"` derives the
    // group layout from the shader, so an extra entry invalidates the whole bind
    // group and every result becomes "black" for the wrong reason.
    cb.bind_storage(pipe, 0, prim_buf, 0, 192)
    {
      cb.bind_storage(pipe, 1, grad_buf, 0, 32)
      cb.bind_texture(pipe, 0, atlas, sampler)
      cb.bind_texture(pipe, 1, atlas, sampler)
      cb.bind_texture(pipe, 2, atlas, sampler)
    }
    cb.push_constants_floats(pipe, [
      320.0, 200.0, 1.0 / 320.0, 1.0 / 200.0, 0.0, 0.0, -1.0, -1.0, 0.0, 0.0, 0.0, 0.0, 0.0,
      0.0, 0.0, 0.0,
    ], 0)
    cb.draw_instanced(6, 1, 0, 0)
    cb.end_render_pass()
    cb.blit_to_swapchain(rt, sc)
    sc.end_frame(cb)
    @async.sleep(16)
  }
  atlas.destroy()
  grad_buf.destroy()
  prim_buf.destroy()
  depth.destroy()
  pipe.destroy()
}

///|
fn use_prim2d() -> Bool {
  js_query().contains("prim2d")
}



///|
/// `?readback` renders the same display list twice with different clear colours and
/// reads both back. If the two extractions are equal the readback is handing out
/// stale data, and any "the passes agree" result downstream is an artefact rather
/// than a measurement.
async fn readback_probe(
  dev : @rhi.Device,
  sc : @rhi.Swapchain,
) -> Unit raise @rhi.RhiError {
  let _ = sc
  let a = dev.create_render_target(64, 64, @rhi.TextureFormat::RGBA8, @rhi.SampleCount::X1)
  let b = dev.create_render_target(64, 64, @rhi.TextureFormat::RGBA8, @rhi.SampleCount::X1)
  let colours : Array[@rhi.ClearColor] = [
    @rhi.ClearColor::rgba(1.0, 0.0, 0.0, 1.0),
    @rhi.ClearColor::rgba(0.0, 0.0, 1.0, 1.0),
  ]
  // The same target twice as well: a second readback of one texture must see the
  // *newer* contents, or every "these two renders agree" result is an artefact of
  // a cached extraction.
  let targets : Array[@rhi.Texture] = [a, a]
  let bytes : Array[Int] = []
  for i = 0; i < 2; i = i + 1 {
    let cb = dev.begin_commands()
    cb.begin_render_pass(
      [
        @rhi.RenderTargetDesc::new(
          targets[i].id(),
          load_op=@rhi.LoadOp::Clear,
          clear_color=colours[i],
        ),
      ],
      @rhi.DepthTargetDesc::new((0 : UInt64)),
    )
    cb.end_render_pass()
    dev.end_commands(cb)
    let px = try {
      @app.read_texture(targets[i])
    } catch {
      _ => None
    }
    let head = match px {
      Some(v) => if v.length() > 0 { v[0].to_int() } else { -1 }
      None => -2
    }
    bytes.push(head)
  }
  report("2d js smoke: readback first=\{bytes[0]} second=\{bytes[1]} (same target, red then blue)")
  if bytes[0] < 0 || bytes[1] < 0 {
    report("2d js smoke: readback FAIL (a target could not be read)")
  } else if bytes[0] == bytes[1] {
    report("2d js smoke: readback FAIL (both targets returned the same byte)")
  } else {
    report("2d js smoke: readback OK")
  }
  a.destroy()
  b.destroy()
}

///|
fn use_readback() -> Bool {
  js_query().contains("readback")
}

///|
async fn main {
  try {
    let dev = @rhi.Device::new_desc(
      @rhi.DeviceDesc::new("tycho-2d-smoke-js", headless=false),
    )
    if !@app.wait_device_ready(dev) {
      report("2d js smoke: FAIL device never became ready")
      return
    }
    report("2d js smoke: device \{dev.capabilities().device_name}")
    let sc = dev.create_swapchain_desc(
      @rhi.SwapchainDesc::new("tycho-2d-smoke-js", 320, 200, enable_readback=true),
    )
    report(
      "2d js smoke: swapchain \{sc.width()}x\{sc.height()} depth=\{sc.has_depth()} fmt=\{sc.color_format()}",
    )
    let rt = dev.create_render_target(
      320,
      200,
      @rhi.TextureFormat::RGBA8,
      @rhi.SampleCount::X1,
    )
    if use_readback() {
      readback_probe(dev, sc)
      report("2d js smoke: mode=readback")
      report("2d js smoke: OK")
      return
    }
    if use_prim2d() {
      prim2d_probe(dev, sc, rt)
      @async.sleep(48)
      report("2d js smoke: mode=prim2d")
      report("2d js smoke: validation errors=\{dev.validation_errors()}")
      report("2d js smoke: OK")
      return
    }
    if use_storage() {
      storage_probe(dev, sc, rt)
      @async.sleep(48)
      report("2d js smoke: mode=storage")
      report("2d js smoke: validation errors=\{dev.validation_errors()}")
      report("2d js smoke: OK")
      return
    }
    if use_raw() {
      raw_probe(dev, sc, rt)
      @async.sleep(48)
      report("2d js smoke: mode=raw")
      report("2d js smoke: validation errors=\{dev.validation_errors()}")
      report("2d js smoke: OK")
      return
    }
    let renderer = @t2d.Renderer2D::new(dev)
    let bg = @t2d.Color::from_rgba8(18, 22, 34)
    let c = @t2d.Canvas::new()
    c.clear(bg)
    c.draw_rect(
      @t2d.Rect::from_ltrb(16.0, 16.0, 144.0, 96.0),
      @t2d.Paint::fill(@t2d.Color::from_rgba8(220, 80, 60)),
    )
    c.draw_circle(
      @t2d.Point::new(230.0, 70.0),
      40.0,
      @t2d.Paint::fill(@t2d.Color::from_rgba8(60, 160, 220)),
    )
    let path = @t2d.PathBuilder::new()
      .move_to(40.0, 130.0)
      .line_to(140.0, 130.0)
      .line_to(90.0, 180.0)
      .close()
      .build()
    c.draw_path(path, @t2d.Paint::fill(@t2d.Color::from_rgba8(240, 200, 60)))
    let dl = c.finish()

    let mut frames = 0
    if use_blit() {
      for i = 0; i < 3; i = i + 1 {
        renderer.render_offscreen(rt, dl, clear_color=bg)
        let cb = sc.begin_frame_commands()
        cb.begin_swapchain_pass(sc, @rhi.LoadOp::Clear, bg.to_clear_color())
        cb.blit_to_swapchain(rt, sc)
        cb.end_swapchain_pass()
        sc.end_frame(cb)
        @async.sleep(16)
        frames = frames + 1
      }
      report("2d js smoke: mode=blit frames=\{frames}")
    } else {
      for i = 0; i < 3; i = i + 1 {
        renderer.render_swapchain(sc, dl, clear_color=bg)
        @async.sleep(16)
        frames = frames + 1
      }
      report("2d js smoke: mode=present frames=\{frames}")
    }
    // One more turn of the event loop so the last frame is composited before the
    // harness screenshots the canvas.
    @async.sleep(48)
    report("2d js smoke: validation errors=\{dev.validation_errors()}")
    report("2d js smoke: OK")
  } catch {
    e => report("2d js smoke: FAIL (\{e})")
  }
}
