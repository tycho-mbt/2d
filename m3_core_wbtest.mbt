// M3 core-math whitebox tests: colour spaces, Oklab/Oklch interpolation,
// the 29-mode blend reference model, ImageFilter DAG coverage propagation and
// ColorFilter affine folding. All CPU-only.

///|
const WB_TOL1 : Float = 0.000001

///|
const WB_TOL4 : Float = 0.0001

///|
const WB_TOL3 : Float = 0.001

///|
fn wb_ulp(a : Float, b : Float, tol : Float) -> Bool {
  @tmath.abs_f(a - b) <= tol
}

///|
fn wb_ulp1(a : Float, b : Float) -> Bool {
  wb_ulp(a, b, WB_TOL1)
}

///|
test "sRGB transfer functions round-trip" {
  let samples : Array[Float] = [0.0, 0.01, 0.04045, 0.1, 0.5, 0.9045, 0.98, 1.0]
  for x in samples {
    let lin = srgb_channel_to_linear(x)
    let back = linear_channel_to_srgb(lin)
    assert_true(wb_ulp(x, back, WB_TOL4))
  }
  // Piecewise breakpoints.
  let bp : Float = 0.04045
  let inv : Float = 12.92
  assert_true(wb_ulp1(srgb_channel_to_linear(bp), bp / inv))
  assert_true(wb_ulp1(srgb_channel_to_linear(1.0), 1.0))
  let bp2 : Float = 0.0031308
  assert_true(wb_ulp1(linear_channel_to_srgb(bp2), bp2 * inv))
}

///|
test "Oklab reference values and round-trip" {
  // Björn Ottosson's reference: linear sRGB (1,0,0) -> Oklab.
  let (l, a, b) = linear_srgb_to_oklab(1.0, 0.0, 0.0)
  assert_true(wb_ulp(l, 0.6279554, WB_TOL3))
  assert_true(wb_ulp(a, 0.2248630, WB_TOL3))
  assert_true(wb_ulp(b, 0.1258463, WB_TOL3))
  // Round trips through every primary and a mix.
  let probes : Array[(Float, Float, Float)] = [
    (1.0, 0.0, 0.0),
    (0.0, 1.0, 0.0),
    (0.0, 0.0, 1.0),
    (0.3, 0.6, 0.9),
  ]
  for p in probes {
    let (l1, a1, b1) = linear_srgb_to_oklab(p.0, p.1, p.2)
    let (r, g, bl) = oklab_to_linear_srgb(l1, a1, b1)
    assert_true(wb_ulp(r, p.0, 0.0005))
    assert_true(wb_ulp(g, p.1, 0.0005))
    assert_true(wb_ulp(bl, p.2, 0.0005))
  }
}

///|
test "Oklch hue/chroma round-trip" {
  let (l, a, b) = linear_srgb_to_oklab(0.8, 0.2, 0.4)
  let (l2, c, h) = oklab_to_oklch(l, a, b)
  assert_true(wb_ulp1(l, l2))
  let (a2, b2) = (c * @tmath.cos(h), c * @tmath.sin(h))
  assert_true(wb_ulp(a, a2, WB_TOL4))
  assert_true(wb_ulp(b, b2, WB_TOL4))
}

///|
test "gamut conversion matrices are invertible pairs" {
  // sRGB white must stay white in every gamut (D65 everywhere).
  for g in [Gamut::P3Primaries, Gamut::Rec2020Primaries] {
    let (r, gg, b) = gamut_convert_linear(Gamut::SRGBPrimaries, g, 1.0, 1.0, 1.0)
    assert_true(wb_ulp(r, 1.0, WB_TOL3))
    assert_true(wb_ulp(gg, 1.0, WB_TOL3))
    assert_true(wb_ulp(b, 1.0, WB_TOL3))
  }
}

///|
test "ColorSpace conversions" {
  // Identity conversions.
  let (r, g, b) = ColorSpace::SRGB.convert_rgb(ColorSpace::SRGB, 0.3, 0.6, 0.9)
  assert_true(wb_ulp1(r, 0.3) && wb_ulp1(g, 0.6) && wb_ulp1(b, 0.9))
  // sRGB -> LinearSRGB -> sRGB round-trips.
  let (lr, lg, lb) = ColorSpace::LinearSRGB.convert_rgb(ColorSpace::SRGB, 0.2, 0.5, 0.8)
  let (rr, rg2, rb) = ColorSpace::SRGB.convert_rgb(ColorSpace::LinearSRGB, lr, lg, lb)
  assert_true(wb_ulp(rr, 0.2, WB_TOL4) && wb_ulp(rg2, 0.5, WB_TOL4) && wb_ulp(rb, 0.8, WB_TOL4))
  // P3 primaries hold more saturated colours than sRGB: converting sRGB red
  // into P3 keeps it inside gamut and round-trips back.
  let (p3r, p3g, p3b) = ColorSpace::DisplayP3.convert_rgb(ColorSpace::SRGB, 1.0, 0.0, 0.0)
  assert_true(p3r >= 0.0 && p3r <= 1.0 && p3g >= 0.0 && p3b >= 0.0)
  let (br, bg, bb) = ColorSpace::SRGB.convert_rgb(ColorSpace::DisplayP3, p3r, p3g, p3b)
  assert_true(wb_ulp(br, 1.0, WB_TOL3) && wb_ulp(bg, 0.0, WB_TOL3) && wb_ulp(bb, 0.0, WB_TOL3))
}

///|
test "gradient interpolation: Oklab avoids the dark band of sRGB" {
  let red = Color::rgb(0.8, 0.05, 0.1)
  let green = Color::rgb(0.1, 0.8, 0.15)
  let srgb_mid = GradientColorSpace::SRGB.interpolate_color(
    ColorSpace::SRGB,
    red,
    green,
    0.5,
  )
  let oklab_mid = GradientColorSpace::Oklab.interpolate_color(
    ColorSpace::SRGB,
    red,
    green,
    0.5,
  )
  // The channels differ (proving the space is actually consulted) ...
  assert_true(
    @tmath.abs_f(srgb_mid.r - oklab_mid.r) > WB_TOL3 ||
    @tmath.abs_f(srgb_mid.g - oklab_mid.g) > WB_TOL3,
  )
  // ... and the Oklab midpoint keeps more lightness: Oklab interpolation is
  // linear in L, so the midpoint L is exactly the endpoint mean, while the
  // sRGB-lerped midpoint dips below it (the "dark band" artifact).
  let l_of = fn(c : Color) -> Float {
    let (l, _a, _b) = linear_srgb_to_oklab(
      srgb_channel_to_linear(c.r),
      srgb_channel_to_linear(c.g),
      srgb_channel_to_linear(c.b),
    )
    l
  }
  let l_end_mean = (l_of(red) + l_of(green)) * 0.5
  assert_true(wb_ulp(l_of(oklab_mid), l_end_mean, WB_TOL4))
  assert_true(l_of(srgb_mid) < l_end_mean - 0.01)
  // Endpoints are exact regardless of space.
  for space in [
    GradientColorSpace::Destination,
    GradientColorSpace::SRGBLinear,
    GradientColorSpace::Oklab,
    GradientColorSpace::Oklch,
  ] {
    let e = space.interpolate_color(ColorSpace::SRGB, red, green, 0.0)
    assert_true(wb_ulp(e.r, red.r, WB_TOL4) && wb_ulp(e.g, red.g, WB_TOL4))
    let e2 = space.interpolate_color(ColorSpace::SRGB, red, green, 1.0)
    assert_true(wb_ulp(e2.g, green.g, WB_TOL4))
  }
  // A grey ramp stays perfectly neutral in Oklab (achromaticity preserved,
  // even though L-space pacing differs from the sRGB channel ramp).
  let g0 = Color::rgb(0.1, 0.1, 0.1)
  let g1 = Color::rgb(0.9, 0.9, 0.9)
  let b2 = GradientColorSpace::Oklab.interpolate_color(ColorSpace::SRGB, g0, g1, 0.25)
  assert_true(
    wb_ulp(b2.r, b2.g, WB_TOL4) && wb_ulp(b2.g, b2.b, WB_TOL4),
  )
  // And the Oklab grey sits between the endpoints in value.
  assert_true(b2.r > g0.r && b2.r < g1.r)
}

///|
test "gradient interpolation: Oklch takes the shortest hue arc" {
  let red = Color::rgb(0.9, 0.1, 0.1)
  let blue = Color::rgb(0.1, 0.1, 0.9)
  let mid = GradientColorSpace::Oklch.interpolate_color(ColorSpace::SRGB, red, blue, 0.5)
  // Red (h~29deg) and blue (h~264deg) sweep through magenta, not yellow:
  // the green channel stays low at the midpoint.
  assert_true(mid.g < 0.45)
  // Hue direction is stable: swapping endpoints mirrors the sweep.
  let rev = GradientColorSpace::Oklch.interpolate_color(ColorSpace::SRGB, blue, red, 0.5)
  assert_true(wb_ulp1(mid.r, rev.r) && wb_ulp1(mid.b, rev.b))
}

///|
test "29 blend modes: hardware set and counts" {
  assert_eq(BLEND_MODES, 29)
  let mut hw = 0
  let hardware : Array[BlendMode2D] = [
    BlendMode2D::Clear,
    BlendMode2D::Src,
    BlendMode2D::Dst,
    BlendMode2D::SrcOver,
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
  ]
  for m in hardware {
    assert_true(m.is_hardware_blended())
    hw = hw + 1
  }
  assert_eq(hw, 14)
  for m in [
    BlendMode2D::Multiply,
    BlendMode2D::Screen,
    BlendMode2D::Darken,
    BlendMode2D::Lighten,
    BlendMode2D::Overlay,
    BlendMode2D::ColorDodge,
    BlendMode2D::ColorBurn,
    BlendMode2D::HardLight,
    BlendMode2D::SoftLight,
    BlendMode2D::Difference,
    BlendMode2D::Exclusion,
    BlendMode2D::Hue,
    BlendMode2D::Saturation,
    BlendMode2D::Color,
    BlendMode2D::Luminosity,
  ] {
    assert_true(!m.is_hardware_blended())
  }
  // Dense, unique indices.
  assert_eq(BlendMode2D::SrcOver.index(), 0)
  assert_eq(BlendMode2D::Luminosity.index(), 28)
}

///|
test "Porter-Duff reference compositing matches exact equations" {
  let src = Color::rgba(0.3, 0.1, 0.2, 0.5)
  let dst = Color::rgba(0.4, 0.35, 0.05, 0.25)
  let eq = BlendMode2D::SrcOver.blend_premul(src, dst)
  // src + dst * (1 - sa), premul domain.
  assert_true(wb_ulp1(eq.r, 0.3 + 0.4 * 0.5))
  assert_true(wb_ulp1(eq.a, 0.5 + 0.25 * 0.5))
  assert_eq(BlendMode2D::Src.blend_premul(src, dst), src)
  assert_eq(BlendMode2D::Dst.blend_premul(src, dst), dst)
  let clear = BlendMode2D::Clear.blend_premul(src, dst)
  assert_true(clear.a == 0.0)
  let srcin = BlendMode2D::SrcIn.blend_premul(src, dst)
  assert_true(wb_ulp1(srcin.a, 0.5 * 0.25))
  let plus = BlendMode2D::Plus.blend_premul(
    Color::rgba(0.8, 0.8, 0.8, 0.8),
    Color::rgba(0.7, 0.7, 0.7, 0.7),
  )
  assert_true(wb_ulp1(plus.r, 1.0)) // saturated at 1
  let modulate = BlendMode2D::Modulate.blend_premul(src, dst)
  assert_true(wb_ulp1(modulate.r, 0.3 * 0.4))
}

///|
test "separable blend functions match W3C" {
  let cb : (Float, Float, Float) = (0.4, 0.6, 0.2)
  let cs : (Float, Float, Float) = (0.9, 0.3, 0.7)
  // multiply: cs*cb
  let m = BlendMode2D::Multiply.blend_function(cb, cs)
  assert_true(wb_ulp1(m.0, 0.36))
  // screen: cs + cb - cs*cb
  let s = BlendMode2D::Screen.blend_function(cb, cs)
  assert_true(wb_ulp1(s.0, 0.9 + 0.4 - 0.36))
  // darken/lighten
  let d = BlendMode2D::Darken.blend_function(cb, cs)
  assert_true(wb_ulp1(d.0, 0.4))
  let li = BlendMode2D::Lighten.blend_function(cb, cs)
  assert_true(wb_ulp1(li.0, 0.9))
  // difference / exclusion
  let dif = BlendMode2D::Difference.blend_function(cb, cs)
  assert_true(wb_ulp1(dif.0, 0.5))
  let ex = BlendMode2D::Exclusion.blend_function(cb, cs)
  assert_true(wb_ulp1(ex.0, 0.4 + 0.9 - 2.0 * 0.4 * 0.9))
  // color dodge: cs==1 -> 1; burn: cs==0 -> 0
  let one : (Float, Float, Float) = (1.0, 1.0, 1.0)
  let zero : (Float, Float, Float) = (0.0, 0.0, 0.0)
  let dodge = BlendMode2D::ColorDodge.blend_function(cb, one)
  assert_true(wb_ulp1(dodge.1, 1.0))
  let burn = BlendMode2D::ColorBurn.blend_function(cb, zero)
  assert_true(wb_ulp1(burn.1, 0.0))
}

///|
test "advanced blend premul composite: opaque dst absorbs the unpremul step" {
  // Over an opaque backdrop, B(Cb, Cs) is the straight result (alpha terms
  // collapse): multiply of grey 0.5 over grey 0.5 is 0.25.
  let dst = Color::rgb(0.5, 0.5, 0.5)
  let src = Color::rgb(0.5, 0.5, 0.5)
  let r = BlendMode2D::Multiply.blend_premul(src, dst)
  assert_true(wb_ulp1(r.r, 0.25))
  assert_true(wb_ulp1(r.a, 1.0))
  // Screen over opaque: 0.5 + 0.5 - 0.25 = 0.75.
  let s = BlendMode2D::Screen.blend_premul(src, dst)
  assert_true(wb_ulp1(s.r, 0.75))
  // Difference over opaque black yields the source itself.
  let d = BlendMode2D::Difference.blend_premul(Color::rgb(0.3, 0.6, 0.9), Color::black())
  assert_true(wb_ulp1(d.r, 0.3) && wb_ulp1(d.g, 0.6) && wb_ulp1(d.b, 0.9))
  // A fully transparent source leaves the destination untouched (any mode).
  let dst2 = Color::rgba(0.4, 0.5, 0.6, 0.8)
  for m in [
    BlendMode2D::Multiply,
    BlendMode2D::Hue,
    BlendMode2D::Luminosity,
    BlendMode2D::SoftLight,
  ] {
    let out = m.blend_premul(Color::transparent(), dst2)
    assert_true(wb_ulp1(out.r, dst2.r))
    assert_true(wb_ulp1(out.a, dst2.a))
  }
}

///|
test "ImageFilter DAG coverage: blur, offset, crop forward propagation" {
  let content = Rect::new(0.0, 0.0, 10.0, 10.0)
  // Blur inflates by ceil(3 sigma).
  let blur = ImageFilter::blur(4.0, 4.0)
  let out = blur.output_bounds(content)
  assert_eq(out, Rect::new(-12.0, -12.0, 34.0, 34.0))
  // Reverse: to fill `content` the input must be inflated by the same reach.
  assert_eq(blur.input_bounds(content), Rect::new(-12.0, -12.0, 34.0, 34.0))
  // Offset shifts forward and translates back in reverse.
  let off = ImageFilter::offset(5.0, -3.0)
  assert_eq(off.output_bounds(content), Rect::new(5.0, -3.0, 10.0, 10.0))
  assert_eq(off.input_bounds(Rect::new(5.0, -3.0, 10.0, 10.0)), content)
  // Crop intersects.
  let crop = ImageFilter::Crop(Rect::new(2.0, 2.0, 4.0, 4.0), TileMode::Clamp, None)
  assert_eq(crop.output_bounds(content), Rect::new(2.0, 2.0, 4.0, 4.0))
}

///|
test "ImageFilter DAG coverage: compose chains and drop shadows" {
  let content = Rect::new(0.0, 0.0, 10.0, 10.0)
  // Compose(Offset(5,5), Blur(2,2)): blur inflates 6, then offset shifts.
  let chain = ImageFilter::Compose(ImageFilter::offset(5.0, 5.0), ImageFilter::blur(2.0, 2.0))
  let out = chain.output_bounds(content)
  assert_eq(out, Rect::new(-1.0, -1.0, 22.0, 22.0))
  // Reverse through the same chain. `input_bounds` answers "what input
  // support guarantees output over R" (design doc 4.3), so a blur inflates:
  // the offset needs (-6,-6,22,22) of blur output, and blur needs that
  // inflated by its own reach — a conservative superset of the content.
  let back = chain.input_bounds(Rect::new(-1.0, -1.0, 22.0, 22.0))
  assert_eq(back, Rect::new(-12.0, -12.0, 34.0, 34.0))
  // A crop DOES shrink the required input: only the cropped region matters.
  let crop_chain = ImageFilter::Compose(
    ImageFilter::Crop(Rect::new(0.0, 0.0, 2.0, 2.0), TileMode::Clamp, None),
    ImageFilter::blur(2.0, 2.0),
  )
  let crop_back = crop_chain.input_bounds(Rect::new(0.0, 0.0, 2.0, 2.0))
  // crop keeps (0,0,2,2), then blur inflates by 6.
  assert_eq(crop_back, Rect::new(-6.0, -6.0, 14.0, 14.0))
  // DropShadow: content plus offset blurred halo.
  let ds = ImageFilter::drop_shadow(10.0, 0.0, 2.0, 2.0, Color::black())
  let dso = ds.output_bounds(content)
  // shadow = (10,0,10,10) inflate 6 => (4,-6,22,22), i.e. x in [4,26];
  // union with the content rect [0,10] spans [0,26].
  assert_eq(dso, Rect::new(0.0, -6.0, 26.0, 22.0))
  // shadow_only drops the content contribution.
  let ds_only = ImageFilter::drop_shadow(10.0, 0.0, 2.0, 2.0, Color::black(), shadow_only=true)
  assert_eq(ds_only.output_bounds(content), Rect::new(4.0, -6.0, 22.0, 22.0))
  // Reverse bounds of the shadow chain cover the content.
  let back2 = ds.input_bounds(dso)
  assert_true(
    back2.contains(Point::new(0.0, 0.0)) && back2.contains(Point::new(10.0, 10.0)),
  )
}

///|
test "ImageFilter DAG coverage: dilate, erode and two-input nodes" {
  let content = Rect::new(0.0, 0.0, 10.0, 10.0)
  let dil = ImageFilter::dilate(3.0, 2.0)
  assert_eq(dil.output_bounds(content), Rect::new(-3.0, -2.0, 16.0, 14.0))
  let ero = ImageFilter::erode(3.0, 2.0)
  assert_eq(ero.output_bounds(content), Rect::new(3.0, 2.0, 4.0, 6.0))
  // Erode to nothing stays empty (not negative-sized).
  let ero2 = ImageFilter::erode(20.0, 20.0)
  assert_true(ero2.output_bounds(content).is_empty())
  // Blend/Arithmetic cover the union of both inputs' outputs.
  let bl = ImageFilter::Blend(
    BlendMode2D::Multiply,
    FilterInput::Filter(ImageFilter::blur(1.0, 1.0)),
    FilterInput::Filter(ImageFilter::offset(4.0, 0.0)),
  )
  let blout = bl.output_bounds(content)
  // blur(1,1) covers (-3,-3,16,16); offset(4,0) covers (4,0,10,10).
  assert_eq(blout, Rect::new(-3.0, -3.0, 17.0, 16.0))
}

///|
test "ColorFilter affine folding" {
  // Compose concatenates: outer(inner(c)) applies inner first.
  let inner = ColorFilter::Matrix(ColorFilter::saturation_matrix(0.0)) // -> grey
  let outer = ColorFilter::Matrix(ColorFilter::brightness_matrix(2.0))
  match (outer.as_matrix(), inner.as_matrix()) {
    (Some(a), Some(b)) => {
      let manual : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
      for i = 0; i < 20; i = i + 1 {
        let r = i / 5
        let c = i % 5
        let mut s : Float = (0.0 : Float)
        for k = 0; k < 4; k = k + 1 {
          s = s + a[r * 5 + k] * b[k * 5 + c]
        }
        manual[i] = if c == 4 { s + a[r * 5 + 4] } else { s }
      }
      match ColorFilter::Compose(outer, inner).as_matrix() {
        Some(combined) =>
          for i = 0; i < 20; i = i + 1 {
            assert_true(wb_ulp(combined[i], manual[i], WB_TOL4))
          }
        None => assert_true(false)
      }
    }
    _ => assert_true(false)
  }
  // Lerp of two matrices is the componentwise midpoint.
  let ma = ColorFilter::brightness_matrix(1.0)
  let mb = ColorFilter::brightness_matrix(3.0)
  match ColorFilter::Lerp(0.5, ColorFilter::Matrix(ma), ColorFilter::Matrix(mb)).as_matrix() {
    Some(m) => assert_true(wb_ulp1(m[0], 2.0))
    None => assert_true(false)
  }
  // LumaColor and gamma filters behave as expected.
  match ColorFilter::LumaColor.as_matrix() {
    Some(m) => assert_true(wb_ulp1(m[0], 0.2126) && wb_ulp1(m[18], 1.0))
    None => assert_true(false)
  }
  let lut_table : Bytes = Bytes::make(256, b'\x00')
  assert_true(
    !ColorFilter::Table(lut_table, lut_table, lut_table, lut_table).is_inline_capable(),
  )
  assert_true(!ColorFilter::LinearToSrgbGamma.is_inline_capable())
}

///|
test "geometry helpers and ColorConfig defaults" {
  let r = Rect::new(1.5, 2.5, 10.0, 12.0)
  assert_eq(r.pixel_snapped(), Rect::new(1.0, 2.0, 11.0, 13.0))
  assert_eq(r.inflate_xy(2.0, 4.0), Rect::new(-0.5, -1.5, 14.0, 20.0))
  assert_eq(r.inset_xy(1.0, 2.0), Rect::new(2.5, 4.5, 8.0, 8.0))
  let cfg = ColorConfig::new()
  assert_eq(cfg.working_space, ColorSpace::SRGB)
  assert_eq(cfg.offscreen_format, @rhi.TextureFormat::RGBA8)
  assert_true(!cfg.linear_blending)
  let hdr = ColorConfig::new(
    working_space=ColorSpace::LinearSRGB,
    offscreen_format=@rhi.TextureFormat::RGBA16F,
    linear_blending=true,
  )
  assert_eq(hdr.offscreen_format, @rhi.TextureFormat::RGBA16F)
}

///|
test "advanced blend layers keep their own offscreen pass" {
  let c = Canvas::new()
  let _ = c.save_layer(
    bounds=Rect::new(0.0, 0.0, 60.0, 60.0),
    paint=Paint::new(blend_mode=BlendMode2D::Luminosity),
  )
  c.draw_rect(Rect::new(10.0, 10.0, 30.0, 30.0), wb_ok())
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 0)
  assert_eq(graph.offscreen_pass_count(), 1)
  // The composite entity carries the advanced blend mode.
  let root = graph.pass(graph.root_id())
  let mut seen_advanced = false
  for step in root.steps() {
    match step {
      PassStep::Draw(ei) =>
        match root.entities[ei].content {
          EntityContent::SubpassComposite(_, _, paint) =>
            if paint.blend_mode == BlendMode2D::Luminosity {
              seen_advanced = true
            }
          _ => ()
        }
      PassStep::State(_) => ()
    }
  }
  assert_true(seen_advanced)
}

///|
test "inline-capable color filters skip the offscreen layer wrap" {
  let c = Canvas::new()
  // Affine-only chain: applied inline in the prim shader, no layer.
  c.draw_rect(
    Rect::new(0.0, 0.0, 20.0, 20.0),
    Paint::new(color_filter=ColorFilter::Matrix(ColorFilter::brightness_matrix(2.0))),
  )
  c.draw_rect(
    Rect::new(30.0, 0.0, 20.0, 20.0),
    Paint::new(color_filter=ColorFilter::LumaColor),
  )
  let dl = c.finish()
  assert_eq(dl.op_count(), 2)
  // Non-affine filters (Table) still wrap in a save_layer.
  let c2 = Canvas::new()
  let lut = Bytes::make(256, b'\x80')
  c2.draw_rect(
    Rect::new(0.0, 0.0, 20.0, 20.0),
    Paint::new(color_filter=ColorFilter::Table(lut, lut, lut, lut)),
  )
  let dl2 = c2.finish()
  // SaveLayer + DrawRect + Restore.
  assert_eq(dl2.op_count(), 3)
}

///|
test "advanced blend direct draws are recorded without wrapping" {
  let c = Canvas::new()
  c.draw_rect(
    Rect::new(0.0, 0.0, 20.0, 20.0),
    Paint::new(color=Color::rgb(0.8, 0.2, 0.3), blend_mode=BlendMode2D::Difference),
  )
  let dl = c.finish()
  // Direct draw: no save_layer around it (advanced blending happens at
  // replay time via the destination snapshot).
  assert_eq(dl.op_count(), 1)
}
