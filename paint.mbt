// Paint styles, gradients, blend modes, and image filters for laplaceliu/tycho_2d.

///|
#derive(Eq, Debug)
pub(all) enum PaintStyle {
  Fill
  Stroke
  StrokeAndFill
}

///|
#derive(Eq, Debug)
pub(all) enum StrokeCap {
  Butt
  Round
  Square
}

///|
#derive(Eq, Debug)
pub(all) enum StrokeJoin {
  Miter
  Round
  Bevel
}

///|
#derive(Eq, Debug)
pub(all) enum TileMode {
  Clamp
  Repeat
  Mirror
  Decal
}

///|
#derive(Eq, Debug)
pub(all) struct GradientStop {
  offset : Float
  color : Color
}

///|
pub fn GradientStop::new(offset : Float, color : Color) -> GradientStop {
  { offset: @tmath.clamp_f(offset, (0.0 : Float), (1.0 : Float)), color }
}

///|
// Monotonic id source for Image2D handles. Ids are only used as renderer cache
// keys, so allocating them internally removes a whole class of user-side
// collisions (two components both picking `id = 1`).
let g_next_image_id : Ref[Int] = Ref(1)

///|
fn alloc_image_id() -> Int {
  let id = g_next_image_id.val
  g_next_image_id.val = id + 1
  id
}

// Image2D handle wraps a GPU texture (or queued pixels uploaded via Renderer2D).
pub(all) struct Image2D {
  priv id : Int
  width : Int
  height : Int
  pixels : Bytes
  texture : @rhi.Texture?
  // Pixel encoding hints. `pixels` is straight-alpha RGBA8 by default;
  // `premultiplied` marks data that is already premultiplied. `srgb` selects
  // an sRGB texture format when the image is promoted out of the atlas.
  srgb : Bool
  premultiplied : Bool
}

///|
/// Renderer-side cache key. Unique per handle, allocated on construction.
pub fn Image2D::id(self : Image2D) -> Int {
  self.id
}

///|
fn is_srgb_texture_format(f : @rhi.TextureFormat) -> Bool {
  match f {
    @rhi.TextureFormat::RGBA8Srgb => true
    @rhi.TextureFormat::BGRA8Srgb => true
    _ => false
  }
}

///|
pub fn Image2D::from_bytes(
  width : Int,
  height : Int,
  pixels : Bytes,
  srgb? : Bool = false,
  premultiplied? : Bool = false,
) -> Image2D {
  {
    id: alloc_image_id(),
    width,
    height,
    pixels,
    texture: None,
    srgb,
    premultiplied,
  }
}

///|
pub fn Image2D::from_texture(texture : @rhi.Texture) -> Image2D {
  {
    id: alloc_image_id(),
    width: texture.width(),
    height: texture.height(),
    pixels: b"",
    texture: Some(texture),
    srgb: is_srgb_texture_format(texture.format()),
    premultiplied: true,
  }
}

///|
pub(all) enum Shader2D {
  Solid(Color)
  LinearGradient(Point, Point, Array[GradientStop], TileMode)
  RadialGradient(Point, Float, Array[GradientStop], TileMode)
  SweepGradient(Point, Float, Float, Array[GradientStop], TileMode)
  ImagePattern(Image2D, Matrix3, @rhi.Filter, TileMode, TileMode)
  // M3: gradients with an explicit interpolation space. The base variants
  // interpolate in the destination space (sRGB channel lerp).
  LinearGradientIn(GradientColorSpace, Point, Point, Array[GradientStop], TileMode)
  RadialGradientIn(GradientColorSpace, Point, Float, Array[GradientStop], TileMode)
  SweepGradientIn(GradientColorSpace, Point, Float, Float, Array[GradientStop], TileMode)
}

///|
/// Paint-level color filter tree, independent of ImageFilter.
///
/// `Matrix` is a 4x5 row-major color matrix (20 floats). `Compose` nests two
/// filters (`outer(inner(c))`), `Lerp` interpolates two filter outputs, the
/// gamma variants convert between sRGB and linear light, `LumaColor` turns RGB
/// into a luminance mask and `Table` looks channels up in four 256-byte 1D
/// LUTs.
#derive(Eq, Debug)
pub(all) enum ColorFilter {
  Matrix(FixedArray[Float])
  Blend(Color, BlendMode2D)
  Compose(ColorFilter, ColorFilter) // outer(inner(c))
  Lerp(Float, ColorFilter, ColorFilter) // t-lerp of two filter outputs
  LinearToSrgbGamma
  SrgbToLinearGamma
  LumaColor // RGB folded into a luminance mask
  Table(Bytes, Bytes, Bytes, Bytes) // 256B x 4 channel 1D LUT (R/G/B/A)
}

///|
/// Fold the filter into a single 4x5 row-major color matrix when the whole
/// chain is affine (matrix / constant-color blend / luma / lerp of those).
/// Consecutive matrices are pre-multiplied on the CPU exactly as the design
/// doc prescribes, so an inlined chain costs one matrix application.
///
/// Non-affine leaves (`Table`, gamma filters) return `None` — the layer
/// composite path evaluates those through the LUT shader instead.
pub fn ColorFilter::as_matrix(self : ColorFilter) -> FixedArray[Float]? {
  match self {
    Matrix(m) => if m.length() >= 20 { Some(m) } else { None }
    Blend(c, BlendMode2D::Multiply) => {
      let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
      m[0] = c.r
      m[6] = c.g
      m[12] = c.b
      m[18] = (1.0 : Float)
      Some(m)
    }
    Blend(c, BlendMode2D::Screen) => {
      let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
      m[0] = (1.0 : Float) - c.r
      m[4] = c.r
      m[6] = (1.0 : Float) - c.g
      m[9] = c.g
      m[12] = (1.0 : Float) - c.b
      m[14] = c.b
      m[18] = (1.0 : Float)
      Some(m)
    }
    LumaColor => {
      let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
      m[0] = (0.2126 : Float)
      m[1] = (0.7152 : Float)
      m[2] = (0.0722 : Float)
      m[6] = (0.2126 : Float)
      m[7] = (0.7152 : Float)
      m[8] = (0.0722 : Float)
      m[12] = (0.2126 : Float)
      m[13] = (0.7152 : Float)
      m[14] = (0.0722 : Float)
      m[18] = (1.0 : Float)
      Some(m)
    }
    Compose(outer, inner) =>
      match (outer.as_matrix(), inner.as_matrix()) {
        (Some(a), Some(b)) => Some(color_matrix_concat(a, b))
        _ => None
      }
    Lerp(t, a, b) =>
      match (a.as_matrix(), b.as_matrix()) {
        (Some(ma), Some(mb)) => {
          let k = @tmath.clamp_f(t, (0.0 : Float), (1.0 : Float))
          Some(FixedArray::makei(20, fn(i) { ma[i] + (mb[i] - ma[i]) * k }))
        }
        _ => None
      }
    _ => None
  }
}

///|
/// True when the whole filter chain can be folded into one affine matrix and
/// therefore inlined into the source draw without an offscreen pass.
pub fn ColorFilter::is_inline_capable(self : ColorFilter) -> Bool {
  self.as_matrix() is Some(_)
}

///|
/// Concatenate two 4x5 row-major color matrices: result applies `b` first,
/// then `a` (`ColorFilter::Compose(a, b)`).
fn color_matrix_concat(a : FixedArray[Float], b : FixedArray[Float]) -> FixedArray[Float] {
  // R[i][j] = sum_k A[i][k] * B[k][j]  (+ A[i][4] for the bias column).
  FixedArray::makei(20, fn(i) {
    let r = i / 5
    let c = i % 5
    let mut s = (0.0 : Float)
    for k = 0; k < 4; k = k + 1 {
      s = s + a[r * 5 + k] * b[k * 5 + c]
    }
    if c == 4 {
      s + a[r * 5 + 4]
    } else {
      s
    }
  })
}

///|
/// Identity 4x5 color matrix.
pub fn ColorFilter::identity_matrix() -> FixedArray[Float] {
  let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
  m[0] = (1.0 : Float)
  m[6] = (1.0 : Float)
  m[12] = (1.0 : Float)
  m[18] = (1.0 : Float)
  m
}

///|
/// Brightness multiplier on straight RGB (k = 1 keeps colours, 0 blackens).
pub fn ColorFilter::brightness_matrix(k : Float) -> FixedArray[Float] {
  let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
  m[0] = k
  m[6] = k
  m[12] = k
  m[18] = (1.0 : Float)
  m
}

///|
/// Saturation matrix (k = 0 yields luminance grey, 1 identity, > 1 oversaturate).
pub fn ColorFilter::saturation_matrix(k : Float) -> FixedArray[Float] {
  let lum_r = (0.2126 : Float)
  let lum_g = (0.7152 : Float)
  let lum_b = (0.0722 : Float)
  let s = k
  let m : FixedArray[Float] = FixedArray::make(20, (0.0 : Float))
  m[0] = lum_r * ((1.0 : Float) - s) + s
  m[1] = lum_g * ((1.0 : Float) - s)
  m[2] = lum_b * ((1.0 : Float) - s)
  m[5] = lum_r * ((1.0 : Float) - s)
  m[6] = lum_g * ((1.0 : Float) - s) + s
  m[7] = lum_b * ((1.0 : Float) - s)
  m[10] = lum_r * ((1.0 : Float) - s)
  m[11] = lum_g * ((1.0 : Float) - s)
  m[12] = lum_b * ((1.0 : Float) - s) + s
  m[18] = (1.0 : Float)
  m
}

///|
/// Feather style for the blur mask filter (mirrors SkBlurStyle).
#derive(Eq, Debug)
pub(all) enum BlurStyle {
  Normal // blur inside and outside the shape edge
  Solid // keep the interior solid, feather only outward
  Outer // feather outward, hollow out the interior
  Inner // feather inward only
}

///|
#derive(Eq, Debug)
pub(all) enum MaskFilter {
  Blur(Float, Float, BlurStyle) // sigma_x, sigma_y, style
}

///|
/// Back-compat constructor for the pre-M3 two-argument blur mask filter.
pub fn MaskFilter::blur(sx : Float, sy : Float, style? : BlurStyle = BlurStyle::Normal) -> MaskFilter {
  MaskFilter::Blur(sx, sy, style)
}

///|
/// Renderer working-space configuration (see `color_space.mbt`).
///
/// `offscreen_format` selects the pooled offscreen `EntityPass` texture:
/// `RGBA8` by default, `RGBA16F` for wide-gamut / HDR compositing where blur
/// and blend run in 16-bit linear light.
#derive(Eq, Debug)
pub(all) struct ColorConfig {
  working_space : ColorSpace
  offscreen_format : @rhi.TextureFormat
  linear_blending : Bool
}

///|
/// Default configuration: plain sRGB pipeline, 8-bit offscreen targets.
pub fn ColorConfig::new(
  working_space? : ColorSpace = ColorSpace::SRGB,
  offscreen_format? : @rhi.TextureFormat = @rhi.TextureFormat::RGBA8,
  linear_blending? : Bool = false,
) -> ColorConfig {
  { working_space, offscreen_format, linear_blending }
}

///|
pub(all) struct Paint {
  color : Color
  style : PaintStyle
  stroke_width : Float
  stroke_cap : StrokeCap
  stroke_join : StrokeJoin
  stroke_miter : Float
  blend_mode : BlendMode2D
  shader : Shader2D?
  image_filter : ImageFilter?
  color_filter : ColorFilter?
  mask_filter : MaskFilter?
  anti_alias : Bool
  // Geometry rewritten before tessellation (dash / corner / stamp / ...).
  // `Canvas::draw_path` bakes this into the recorded path, so the display list
  // only ever holds final geometry.
  path_effect : PathEffect?
}

///|
pub fn Paint::new(
  color? : Color = Color::white(),
  style? : PaintStyle = PaintStyle::Fill,
  stroke_width? : Float = (1.0 : Float),
  stroke_cap? : StrokeCap = StrokeCap::Butt,
  stroke_join? : StrokeJoin = StrokeJoin::Miter,
  stroke_miter? : Float = (4.0 : Float),
  blend_mode? : BlendMode2D = BlendMode2D::SrcOver,
  shader? : Shader2D,
  image_filter? : ImageFilter,
  color_filter? : ColorFilter,
  mask_filter? : MaskFilter,
  anti_alias? : Bool = true,
  path_effect? : PathEffect,
) -> Paint {
  {
    color,
    style,
    stroke_width,
    stroke_cap,
    stroke_join,
    stroke_miter,
    blend_mode,
    shader,
    image_filter,
    color_filter,
    mask_filter,
    anti_alias,
    path_effect,
  }
}

///|
// A drop shadow described by named fields instead of four anonymous floats.
// `blur` is the gaussian sigma, `spread` grows (or shrinks, when negative) the
// shadow shape before blurring.
pub(all) struct BoxShadow {
  dx : Float
  dy : Float
  blur : Float
  spread : Float
  color : Color
}

///|
pub fn BoxShadow::new(
  color : Color,
  dx? : Float = (0.0 : Float),
  dy? : Float = (4.0 : Float),
  blur? : Float = (8.0 : Float),
  spread? : Float = (0.0 : Float),
) -> BoxShadow {
  { dx, dy, blur, spread, color }
}

///|
pub fn Paint::fill(color : Color) -> Paint {
  Paint::new(color~)
}

///|
pub fn Paint::stroke(
  color : Color,
  width : Float,
  cap? : StrokeCap = StrokeCap::Butt,
  join? : StrokeJoin = StrokeJoin::Miter,
) -> Paint {
  Paint::new(
    color~,
    style=PaintStyle::Stroke,
    stroke_width=width,
    stroke_cap=cap,
    stroke_join=join,
  )
}
