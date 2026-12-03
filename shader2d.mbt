// The extended M4 shader model: two-point conical gradients, value/gradient
// noise, compositing shaders, local-matrix wrapping, and first-class sampling
// options for image patterns.
//
// Every GPU-facing shader kind carries a dense `grad_type` code shared with
// `prim2d.frag` / `prim2d_bindless.frag`:
//
//   0 solid, 1 linear, 2 radial, 3 sweep, 4 image pattern,
//   5 two-point conical, 6 perlin noise, 7 blend shader, 8 local matrix,
//   9 runtime effect.
//
// The CPU evaluation helpers in this file are reference models: they mirror
// the fragment-shader math term by term (including the integer hash used by
// the noise shaders) so golden tests can verify the GPU output.

///|
/// Mip-level selection mode for sampled images (`SamplingOptions::Linear`).
#derive(Eq, Debug)
pub(all) enum MipmapMode {
  // No mipmaps: sample the base level only. (`Base` rather than `None` so
  // the constructor cannot shadow `Option::None` inside the package.)
  Base
  // Select the nearest mip level (trilinear filter disabled).
  Nearest
  // Trilinear: blend the two adjacent mip levels.
  Linear
}

///|
/// Mitchell-style cubic filter weights `(B, C)`:
/// `CatmullRom` = (0, 0.5), `Mitchell` = (1/3, 1/3), `B_spline` = (1, 0).
/// Values outside the standard ranges are clamped like Skia does.
#derive(Eq, Debug)
pub(all) struct CubicResampler {
  b : Float
  c : Float
}

///|
pub fn CubicResampler::new(b : Float, c : Float) -> CubicResampler {
  {
    b: @tmath.clamp_f(b, (-1.0 : Float), (1.0 : Float)),
    c: @tmath.clamp_f(c, (-1.0 : Float), (1.0 : Float)),
  }
}

///|
/// Preset cubic resamplers (constructed per call site — `CubicResampler` is a
/// plain struct, not a compile-time constant).
pub fn CubicResampler::catmull_rom() -> CubicResampler {
  CubicResampler::new((0.0 : Float), (0.5 : Float))
}

///|
pub fn CubicResampler::mitchell() -> CubicResampler {
  CubicResampler::new((1.0 : Float) / (3.0 : Float), (1.0 : Float) / (3.0 : Float))
}

///|
pub fn CubicResampler::b_spline() -> CubicResampler {
  CubicResampler::new((1.0 : Float), (0.0 : Float))
}

///|
/// Image sampling configuration for `ImagePattern`, replacing the M1
/// `@rhi.Filter` field: magnification/minification filter, mip selection and
/// a bicubic resampler.
#derive(Eq, Debug)
pub(all) enum SamplingOptions {
  // Nearest-neighbour magnification and minification, no mips.
  Nearest
  // Bilinear with a mip-level selection policy.
  Linear(MipmapMode)
  // 4-tap bicubic resampling (single mip level; the cubic kernel subsumes
  // bilinear minification up to the first mip break).
  Cubic(CubicResampler)
}

///|
pub fn SamplingOptions::linear() -> SamplingOptions {
  SamplingOptions::Linear(MipmapMode::Base)
}

///|
/// True when the sampling option benefits from (or requires) a mipmapped
/// texture; such images are promoted to dedicated bindless textures.
pub fn SamplingOptions::wants_mipmap(self : SamplingOptions) -> Bool {
  match self {
    Linear(MipmapMode::Nearest) | Linear(MipmapMode::Linear) => true
    _ => false
  }
}

///|
/// Dense sampling code shared with `prim2d.frag` (`grad_pts2.z`):
/// 0 default linear, 1 nearest texel snap, 2 bicubic 4-tap.
pub fn SamplingOptions::code(self : SamplingOptions) -> Int {
  match self {
    Nearest => 1
    Linear(_) => 0
    Cubic(_) => 2
  }
}

///|
/// Perlin-noise flavor. Both evaluate the same gradient-noise basis;
/// `FractalNoise` sums signed octaves, `Turbulence` sums absolute values.
#derive(Eq, Debug)
pub(all) enum NoiseKind {
  FractalNoise
  Turbulence
}

///|
/// Dense noise-kind code shared with `prim2d.frag` (`extra0`):
/// 0 fractal, 1 turbulence.
pub fn NoiseKind::code(self : NoiseKind) -> Int {
  match self {
    FractalNoise => 0
    Turbulence => 1
  }
}

///|
/// The extended shader set. `ImagePattern` now carries `SamplingOptions`
/// instead of a bare magnification filter.
pub(all) enum Shader2D {
  Solid(Color)
  LinearGradient(Point, Point, Array[GradientStop], TileMode)
  RadialGradient(Point, Float, Array[GradientStop], TileMode)
  SweepGradient(Point, Float, Float, Array[GradientStop], TileMode)
  ImagePattern(Image2D, Matrix3, SamplingOptions, TileMode, TileMode)
  // M4: two-point conical (start circle c0/r0, end circle c1/r1) with an
  // optional interpolation space.
  TwoPointConicalGradient(
    Point,
    Float,
    Point,
    Float,
    Array[GradientStop],
    TileMode,
    GradientColorSpace?,
  )
  // M4: Skia-style procedural noise. `freq_x`/`freq_y` are base frequencies
  // in cycles per local pixel, `octaves` (clamped 1..8) the octave count and
  // `seed` an arbitrary float hashed into the permutation.
  PerlinNoise(NoiseKind, Float, Float, Int, Float)
  // M4: compositing shader `dst ⊕ src` in the W3C blend domain; at least one
  // operand should be cheap (Solid) for the inline path.
  BlendShader(BlendMode2D, Shader2D, Shader2D)
  // M4: extra local-space transform applied before the child shader is
  // evaluated (`child(m⁻¹ · p)`).
  LocalMatrix(Matrix3, Shader2D)
  // M4: AOT runtime effect instance (see runtime_effect.mbt). Drawn through
  // dedicated quad pipelines, not the batched prim path.
  Runtime(RuntimeShaderInstance)
  // M3: gradients with an explicit interpolation space. The base variants
  // interpolate in the destination space (sRGB channel lerp).
  LinearGradientIn(GradientColorSpace, Point, Point, Array[GradientStop], TileMode)
  RadialGradientIn(GradientColorSpace, Point, Float, Array[GradientStop], TileMode)
  SweepGradientIn(GradientColorSpace, Point, Float, Float, Array[GradientStop], TileMode)
}

///|
/// Canonicalized two-point conical parameters shared by the CPU reference and
/// the fragment shader.
///
/// Focal mode scales the space so the end center sits at `(1, 0)`; the
/// fragment shader then solves
/// `A·t² + B·t + C = 0` with `A = 1 − dr'²`, `B = −2(x' + r0'·dr')`,
/// `C = x'² + y'² − r0'²`, rejecting roots whose interpolated radius `r(t) =
/// r0' + t·dr'` is negative. Radial mode (coincident centers) reduces to
/// `t = (|p − c0| − r0) / dr` which the shader evaluates directly. Strip mode
/// (equal radii, `dr' = 0`) has two always-valid roots; the larger one
/// `t = x' + √(r0'² − y'²)` is taken, matching Skia's `quadSign = +1`.
pub(all) struct ConicalCanonical {
  // 2x3 row-major matrix: x' = ma·x + mc·y + mtx, y' = mb·x + md·y + mty.
  ma : Float
  mc : Float
  mtx : Float
  mb : Float
  md : Float
  mty : Float
  // Start radius / radius delta in canonical units (raw units for radial).
  r0 : Float
  dr : Float
  radial : Bool
}

///|
/// Canonicalize `(c0, r0) -> (c1, r1)`. Degenerate inputs (both radii equal
/// on coincident centers) collapse to a constant; callers should fold those
/// into `Shader2D::Solid` via `Shader2D::canonicalize_conical`.
pub fn ConicalCanonical::new(
  c0 : Point,
  r0 : Float,
  c1 : Point,
  r1 : Float,
) -> ConicalCanonical {
  let dx = c1.x - c0.x
  let dy = c1.y - c0.y
  let d = @tmath.sqrt(dx * dx + dy * dy)
  if d < (1.0e-6 : Float) {
    // Radial case: coincident centers; (ma, mc) hold the center, r0/dr the
    // raw radii.
    {
      ma: c0.x,
      mc: c0.y,
      mtx: (0.0 : Float),
      mb: (0.0 : Float),
      md: (0.0 : Float),
      mty: (0.0 : Float),
      r0,
      dr: r1 - r0,
      radial: true,
    }
  } else {
    let inv = (1.0 : Float) / d
    // Unit direction u = (c1 - c0)/d and its perpendicular.
    let ux = dx * inv
    let uy = dy * inv
    // x' = (u · (p - c0)) / d, y' = (perp(u) · (p - c0)) / d
    {
      ma: ux * inv,
      mc: uy * inv,
      mtx: -(ux * c0.x + uy * c0.y) * inv,
      mb: -uy * inv,
      md: ux * inv,
      mty: (uy * c0.x - ux * c0.y) * inv,
      r0: r0 * inv,
      dr: (r1 - r0) * inv,
      radial: false,
    }
  }
}

///|
/// CPU reference evaluation: raw (untiled) gradient parameter of point `p`,
/// or `-1.0` when the point lies outside the gradient cone (no valid circle
/// of non-negative radius passes through it).
pub fn ConicalCanonical::eval(self : ConicalCanonical, p : Point) -> Float {
  if self.radial {
    let dx = p.x - self.ma
    let dy = p.y - self.mc
    let r = @tmath.sqrt(dx * dx + dy * dy)
    return (r - self.r0) / self.dr
  }
  let x = self.ma * p.x + self.mc * p.y + self.mtx
  let y = self.mb * p.x + self.md * p.y + self.mty
  let a = (1.0 : Float) - self.dr * self.dr
  let b = (-2.0 : Float) * (x + self.r0 * self.dr)
  let c = x * x + y * y - self.r0 * self.r0
  let eps = (1.0e-5 : Float)
  if @tmath.abs_f(self.dr) < eps {
    // Strip: equal radii — both roots keep r(t) = r0 >= 0, so take the
    // larger one (t = x + sqrt(r0^2 - y^2)); A == 1 here.
    let disc = b * b - (4.0 : Float) * c
    if disc < (0.0 : Float) {
      return (-1.0 : Float)
    }
    return (-b + @tmath.sqrt(disc)) * (0.5 : Float)
  }
  if @tmath.abs_f(a) < eps {
    if @tmath.abs_f(b) < eps {
      return (-1.0 : Float)
    }
    return -c / b
  }
  let disc = b * b - (4.0 : Float) * a * c
  if disc < (0.0 : Float) {
    return (-1.0 : Float)
  }
  let sq = @tmath.sqrt(disc)
  let inv2a = (1.0 : Float) / ((2.0 : Float) * a)
  let t0 = (-b - sq) * inv2a
  let t1 = (-b + sq) * inv2a
  // Reject roots whose interpolated radius is negative (imaginary circles).
  let t_lo = if self.r0 + t0 * self.dr >= (-eps : Float) { Some(t0) } else { None }
  let t_hi = if self.r0 + t1 * self.dr >= (-eps : Float) { Some(t1) } else { None }
  match (t_lo, t_hi) {
    (Some(lo), Some(hi)) => if lo < hi {
      lo
    } else {
      hi
    }
    (Some(v), None) => v
    (None, Some(v)) => v
    (None, None) => (-1.0 : Float)
  }
}

///|
/// CPU reference for the GPU noise shader. `channel` selects one of four
/// independent noise fields (RGBA) exactly as the fragment shader offsets its
/// lattice. Returns the mapped `[0, 1]` value.
pub fn perlin_noise_cpu(
  kind : NoiseKind,
  freq_x : Float,
  freq_y : Float,
  octaves : Int,
  seed : Float,
  x : Float,
  y : Float,
  channel : Int,
) -> Float {
  let oct = if octaves < 1 {
    1
  } else if octaves > 8 {
    8
  } else {
    octaves
  }
  let sd = seed.to_int().land(0xFFFF)
  let seed_u = (sd * 3129871 + channel * 11618478).reinterpret_as_uint().land(0x7FFFFFFFU)
  let px = x * freq_x + Float::from_int(channel * 211) * (0.0137 : Float)
  let py = y * freq_y + Float::from_int(channel * 137) * (0.0129 : Float)
  let mut sum = (0.0 : Float)
  let mut norm = (0.0 : Float)
  let mut amp = (1.0 : Float)
  let mut fx = px
  let mut fy = py
  for i = 0; i < oct; i = i + 1 {
    let n = perlin_gradient_noise(fx, fy, seed_u.lor(i.reinterpret_as_uint() << 24))
    let v = match kind {
      NoiseKind::FractalNoise => n
      NoiseKind::Turbulence => @tmath.abs_f(n)
    }
    sum = sum + v * amp
    norm = norm + amp
    amp = amp * (0.5 : Float)
    fx = fx * (2.0 : Float)
    fy = fy * (2.0 : Float)
  }
  if norm <= (0.0 : Float) {
    return (0.0 : Float)
  }
  let raw = sum / norm
  match kind {
    NoiseKind::FractalNoise => raw * (0.5 : Float) + (0.5 : Float)
    NoiseKind::Turbulence => raw
  }
}

///|
/// Quintic fade (Perlin's improved noise).
fn perlin_fade(t : Float) -> Float {
  t * t * t * (t * (t * (6.0 : Float) - (15.0 : Float)) + (10.0 : Float))
}

///|
/// Integer lattice hash (PCG-XSH-RR style), identical to the GLSL `uint` math
/// in prim2d.frag so CPU golden tests match the GPU bit for bit.
fn perlin_hash(ix : Int, iy : Int, seed : UInt32) -> UInt32 {
  let a = ix.reinterpret_as_uint().mul(374761393U)
  let b = iy.reinterpret_as_uint().mul(668265263U)
  let c = seed.mul(1013904223U)
  let h = a.add(b).add(c)
  let h2 = h.lxor(h >> 13).mul(1274126177U)
  h2.lxor(h2 >> 16)
}

///|
/// Unit gradient direction from a hash (24 quantized angles).
fn perlin_grad(h : UInt32) -> (Float, Float) {
  let q = (h >> 27).reinterpret_as_int().land(15)
  let angle = Float::from_int(q) * (0.3926991 : Float) // 2π / 16
  (@tmath.cos(angle), @tmath.sin(angle))
}

///|
/// Classic 2D gradient (Perlin) noise in [-1, 1] — CPU reference for the GPU
/// implementation.
fn perlin_gradient_noise(x : Float, y : Float, seed : UInt32) -> Float {
  let xi = x.floor().to_int()
  let yi = y.floor().to_int()
  let xf = x - Float::from_int(xi)
  let yf = y - Float::from_int(yi)
  let u = perlin_fade(xf)
  let v = perlin_fade(yf)
  let dot = fn(gx : Float, gy : Float, dx : Float, dy : Float) {
    gx * dx + gy * dy
  }
  let (g00x, g00y) = perlin_grad(perlin_hash(xi, yi, seed))
  let (g10x, g10y) = perlin_grad(perlin_hash(xi + 1, yi, seed))
  let (g01x, g01y) = perlin_grad(perlin_hash(xi, yi + 1, seed))
  let (g11x, g11y) = perlin_grad(perlin_hash(xi + 1, yi + 1, seed))
  let n00 = dot(g00x, g00y, xf, yf)
  let n10 = dot(g10x, g10y, xf - (1.0 : Float), yf)
  let n01 = dot(g01x, g01y, xf, yf - (1.0 : Float))
  let n11 = dot(g11x, g11y, xf - (1.0 : Float), yf - (1.0 : Float))
  let nx0 = n00 + u * (n10 - n00)
  let nx1 = n01 + u * (n11 - n01)
  nx0 + v * (nx1 - nx0)
}

///|
/// Smart constructor for the two-point conical shader. Degenerate gradients
/// (coincident centers with equal radii) fold to a solid; coincident centers
/// with different radii fold to a plain radial gradient only when the tile
/// mode is Clamp or Decal (Repeat/Mirror need the offset parameterization the
/// radial shader cannot express).
pub fn Shader2D::two_point_conical(
  c0 : Point,
  r0 : Float,
  c1 : Point,
  r1 : Float,
  stops : Array[GradientStop],
  tile : TileMode,
  space? : GradientColorSpace,
) -> Shader2D {
  let dx = c1.x - c0.x
  let dy = c1.y - c0.y
  let d2 = dx * dx + dy * dy
  if d2 < (1.0e-12 : Float) && @tmath.abs_f(r1 - r0) < (1.0e-6 : Float) {
    let col = if stops.length() > 0 {
      stops[0].color
    } else {
      Color::transparent()
    }
    return Shader2D::Solid(col)
  }
  // A start radius of zero collapses the conical to the plain radial
  // parameterization (t = |p - c0| / r1) for every tile mode.
  if d2 < (1.0e-12 : Float) && @tmath.abs_f(r0) < (1.0e-6 : Float) {
    return Shader2D::RadialGradient(c0, r1, stops, tile)
  }
  Shader2D::TwoPointConicalGradient(c0, r0, c1, r1, stops, tile, space)
}

///|
/// Straight-alpha wrapper around `BlendMode2D::blend_premul` (which speaks
/// premultiplied): premultiply both operands, apply the W3C reference model,
/// unpremultiply the result. Mirrors the fragment-shader `blend_premul_sh`.
pub fn blend_straight(mode : BlendMode2D, src : Color, dst : Color) -> Color {
  let ps = Color::rgba(src.r * src.a, src.g * src.a, src.b * src.a, src.a)
  let pd = Color::rgba(dst.r * dst.a, dst.g * dst.a, dst.b * dst.a, dst.a)
  let r = mode.blend_premul(ps, pd)
  let inv_a = if r.a > (1.0e-5 : Float) {
    (1.0 : Float) / r.a
  } else {
    (0.0 : Float)
  }
  Color::rgba(r.r * inv_a, r.g * inv_a, r.b * inv_a, r.a)
}

///|
/// Smart constructor for the compositing shader. Two solid operands fold on
/// the CPU via the W3C reference model; nested local matrices compose.
pub fn Shader2D::blend(
  mode : BlendMode2D,
  dst : Shader2D,
  src : Shader2D,
) -> Shader2D {
  let (_dm, d_child) = Shader2D::unwrap_local_matrix(dst)
  let (_sm, s_child) = Shader2D::unwrap_local_matrix(src)
  match (d_child, s_child) {
    (Solid(cd), Solid(cs)) => Shader2D::Solid(mode.blend_premul(cs, cd))
    _ => Shader2D::BlendShader(mode, dst, src)
  }
}

///|
/// Smart constructor for the local-matrix wrapper. Linear-gradient children
/// fold exactly (an affine image of a linear gradient is a linear gradient),
/// radial/conical children fold under similarity transforms, solid children
/// fold trivially, and nested wrappers compose their matrices.
pub fn Shader2D::local_matrix(m : Matrix3, child : Shader2D) -> Shader2D {
  match child {
    Solid(_) => child
    LocalMatrix(m2, inner) => Shader2D::local_matrix(m.concat(m2), inner)
    LinearGradient(p0, p1, stops, tile) =>
      Shader2D::LinearGradient(m.map_point(p0), m.map_point(p1), stops, tile)
    RadialGradient(center, radius, stops, tile) =>
      match Shader2D::similarity_scale(m) {
        Some(s) => Shader2D::RadialGradient(m.map_point(center), radius * s, stops, tile)
        None => Shader2D::LocalMatrix(m, child)
      }
    TwoPointConicalGradient(c0, r0, c1, r1, stops, tile, space) =>
      match Shader2D::similarity_scale(m) {
        Some(s) =>
          Shader2D::TwoPointConicalGradient(
            m.map_point(c0),
            r0 * s,
            m.map_point(c1),
            r1 * s,
            stops,
            tile,
            space,
          )
        None => Shader2D::LocalMatrix(m, child)
      }
    _ => Shader2D::LocalMatrix(m, child)
  }
}

///|
/// Uniform scale factor of a similarity transform (rotation + uniform scale +
/// translation), or `None` when the matrix distorts circles.
pub fn Shader2D::similarity_scale(m : Matrix3) -> Float? {
  if !m.is_affine() {
    return None
  }
  let s2a = m.a * m.a + m.b * m.b
  let s2c = m.c * m.c + m.d * m.d
  if @tmath.abs_f(s2a - s2c) > (1.0e-6 : Float) || s2a < (1.0e-12 : Float) {
    return None
  }
  Some(@tmath.sqrt(s2a))
}

///|
/// Strip a LocalMatrix wrapper, returning the matrix and inner shader, or
/// identity + `self` when unwrapped.
pub fn Shader2D::unwrap_local_matrix(self : Shader2D) -> (Matrix3, Shader2D) {
  match self {
    LocalMatrix(m, inner) => (m, inner)
    _ => (Matrix3::identity(), self)
  }
}

///|
/// Apply a local matrix on top of any shader (folding where possible).
pub fn Shader2D::with_local_matrix(self : Shader2D, m : Matrix3) -> Shader2D {
  Shader2D::local_matrix(m, self)
}

///|
/// Base gradient channels of a child shader for the wrapper kinds
/// (`BlendShader` / `LocalMatrix`). Returns
/// `(grad_type, gp0, gp1, gp2, gp3, extra0, tile_mode, stops)` — everything
/// the fragment shader needs to evaluate the child besides the prim-level
/// stop window. Conical, image, runtime and nested-wrapper children exceed
/// the inline channel budget and report `None` (callers fall back to
/// resolving the child on its own).
pub fn Shader2D::wrapper_child_channels(
  self : Shader2D,
) -> (Int, Float, Float, Float, Float, Float, TileMode, Array[GradientStop])? {
  match self {
    Solid(c) =>
      Some((0, c.r, c.g, c.b, c.a, (0.0 : Float), TileMode::Clamp, []))
    LinearGradient(p0, p1, stops, t) =>
      Some((1, p0.x, p0.y, p1.x, p1.y, (0.0 : Float), t, stops))
    RadialGradient(c, r, stops, t) =>
      Some((2, c.x, c.y, r, (0.0 : Float), (0.0 : Float), t, stops))
    SweepGradient(c, a0, a1, stops, t) =>
      Some((3, c.x, c.y, a0, a1, (0.0 : Float), t, stops))
    PerlinNoise(kind, fx, fy, oct, seed) =>
      Some((
        6,
        fx,
        fy,
        Float::from_int(int_clamp(oct, 1, 8)),
        seed,
        Float::from_int(kind.code()),
        TileMode::Clamp,
        [],
      ))
    LinearGradientIn(space, p0, p1, stops, t) =>
      Some((1, p0.x, p0.y, p1.x, p1.y, gradient_space_code(space), t, stops))
    RadialGradientIn(space, c, r, stops, t) =>
      Some((2, c.x, c.y, r, (0.0 : Float), gradient_space_code(space), t, stops))
    SweepGradientIn(space, c, a0, a1, stops, t) =>
      Some((3, c.x, c.y, a0, a1, gradient_space_code(space), t, stops))
    _ => None
  }
}

///|
/// Interpolation-space code mirrored by `prim2d.frag` (`v_grad_extra.x`):
/// 0 destination, 1 sRGB, 2 linear sRGB, 3 Oklab, 4 Oklch.
pub fn gradient_space_code(space : GradientColorSpace) -> Float {
  match space {
    GradientColorSpace::Destination => (0.0 : Float)
    GradientColorSpace::SRGB => (1.0 : Float)
    GradientColorSpace::SRGBLinear => (2.0 : Float)
    GradientColorSpace::Oklab => (3.0 : Float)
    GradientColorSpace::Oklch => (4.0 : Float)
  }
}

///|
fn int_clamp(v : Int, lo : Int, hi : Int) -> Int {
  if v < lo {
    lo
  } else if v > hi {
    hi
  } else {
    v
  }
}
