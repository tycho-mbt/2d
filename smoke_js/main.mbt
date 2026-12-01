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
    let renderer = @g2d.Renderer2D::new(dev)
    let bg = @g2d.Color::from_rgba8(18, 22, 34)
    let c = @g2d.Canvas::new()
    c.clear(bg)
    c.draw_rect(
      @g2d.Rect::from_ltrb(16.0, 16.0, 144.0, 96.0),
      @g2d.Paint::fill(@g2d.Color::from_rgba8(220, 80, 60)),
    )
    c.draw_circle(
      @g2d.Point::new(230.0, 70.0),
      40.0,
      @g2d.Paint::fill(@g2d.Color::from_rgba8(60, 160, 220)),
    )
    let path = @g2d.PathBuilder::new()
      .move_to(40.0, 130.0)
      .line_to(140.0, 130.0)
      .line_to(90.0, 180.0)
      .close()
      .build()
    c.draw_path(path, @g2d.Paint::fill(@g2d.Color::from_rgba8(240, 200, 60)))
    let dl = c.finish()

    let mut frames = 0
    if use_blit() {
      let rt = dev.create_render_target(
        320,
        200,
        @rhi.TextureFormat::RGBA8,
        @rhi.SampleCount::X1,
      )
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
