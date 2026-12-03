// End-to-end color management for the M3 compositing pipeline (design doc
// `03_milestone_m3_compositing_filters_and_color.md`, sections 3.1 / 4.1).
//
// Three independent axes are managed here:
//   * gamut primaries (sRGB / Display P3 / Rec.2020, extended sRGB);
//   * transfer function (non-linear sRGB gamma vs. linear light);
//   * perceptual gradient interpolation (Oklab / Oklch).
//
// Every conversion runs on the CPU with the exact constants the GPU shaders
// mirror (`prim2d.frag` keeps its own copies of the Oklab matrices), so the
// golden tests in this file pin down the numbers both sides must agree on.

///|
/// Working color spaces for the render pipeline.
#derive(Eq, Debug)
pub(all) enum ColorSpace {
  SRGB // Standard sRGB (non-linear gamma ~2.2), the default
  LinearSRGB // Linear sRGB (physically correct alpha blending and blur)
  DisplayP3 // Apple / modern wide gamut (D65, P3 primaries)
  LinearDisplayP3
  ExtendedSRGB // scRGB (channels may go below 0.0 or above 1.0; pairs with RGBA16F)
  Rec2020
}

///|
/// Perceptual interpolation spaces for gradient stops.
#derive(Eq, Debug)
pub(all) enum GradientColorSpace {
  Destination // Follow the destination color space
  SRGB
  SRGBLinear
  Oklab // Perceptually uniform gradient interpolation (no muddy midpoints)
  Oklch // Polar form of perceptually uniform interpolation
}

// --------------------------------------------------------------------------- //
// Transfer functions
// --------------------------------------------------------------------------- //

///|
/// IEC 61966-2-1 sRGB EOTF (single channel), exact piecewise form.
pub fn srgb_channel_to_linear(x : Float) -> Float {
  if x <= (0.04045 : Float) {
    x / (12.92 : Float)
  } else {
    let base = (x + (0.055 : Float)) / (1.055 : Float)
    let e = (2.4 : Float)
    @tmath.pow(base, e)
  }
}

///|
/// Inverse sRGB EOTF (single channel).
pub fn linear_channel_to_srgb(x : Float) -> Float {
  if x <= (0.0031308 : Float) {
    x * (12.92 : Float)
  } else {
    let e = (1.0 : Float) / (2.4 : Float)
    (1.055 : Float) * @tmath.pow(x, e) - (0.055 : Float)
  }
}

///|
/// True when the space stores linear-light channel values.
pub fn ColorSpace::is_linear_transfer(self : ColorSpace) -> Bool {
  match self {
    ColorSpace::SRGB => false
    ColorSpace::LinearSRGB => true
    ColorSpace::DisplayP3 => false
    ColorSpace::LinearDisplayP3 => true
    ColorSpace::ExtendedSRGB => true
    ColorSpace::Rec2020 => false
  }
}

///|
/// Extended-range spaces allow channels outside [0, 1] (scRGB / RGBA16F).
pub fn ColorSpace::is_extended(self : ColorSpace) -> Bool {
  match self {
    ColorSpace::ExtendedSRGB => true
    _ => false
  }
}

///|
/// Which set of RGB primaries this space uses. `ExtendedSRGB` shares the sRGB
/// primaries with unbounded range.
fn ColorSpace::primaries(self : ColorSpace) -> Gamut {
  match self {
    ColorSpace::SRGB => Gamut::SRGBPrimaries
    ColorSpace::LinearSRGB => Gamut::SRGBPrimaries
    ColorSpace::DisplayP3 => Gamut::P3Primaries
    ColorSpace::LinearDisplayP3 => Gamut::P3Primaries
    ColorSpace::ExtendedSRGB => Gamut::SRGBPrimaries
    ColorSpace::Rec2020 => Gamut::Rec2020Primaries
  }
}

///|
#derive(Eq)
pub(all) enum Gamut {
  SRGBPrimaries
  P3Primaries
  Rec2020Primaries
}

///|
/// Decode a colour into linear light in the space's own primaries. Values stay
/// unclamped for extended-range spaces.
pub fn ColorSpace::decode_to_linear(
  self : ColorSpace,
  r : Float,
  g : Float,
  b : Float,
) -> (Float, Float, Float) {
  if self.is_linear_transfer() {
    (r, g, b)
  } else {
    (srgb_channel_to_linear(r), srgb_channel_to_linear(g), srgb_channel_to_linear(b))
  }
}

///|
/// Encode linear-light primaries-space values back into the space.
pub fn ColorSpace::encode_from_linear(
  self : ColorSpace,
  r : Float,
  g : Float,
  b : Float,
) -> (Float, Float, Float) {
  if self.is_linear_transfer() {
    (r, g, b)
  } else {
    (linear_channel_to_srgb(r), linear_channel_to_srgb(g), linear_channel_to_srgb(b))
  }
}

// --------------------------------------------------------------------------- //
// Gamut conversion matrices (row-major 3x3, linear light, D65 white)
// --------------------------------------------------------------------------- //

///|
fn f9(vals : Array[Float]) -> FixedArray[Float] {
  FixedArray::makei(9, fn(i) { vals[i] })
}

///|
let mat_srgb_to_xyz : FixedArray[Float] = f9([
  0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522, 0.0721750, 0.0193339, 0.1191920, 0.9503041,
])

///|
let mat_xyz_to_srgb : FixedArray[Float] = f9([
  3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252,
])

///|
let mat_p3_to_xyz : FixedArray[Float] = f9([
  0.4865709, 0.2656677, 0.1982173, 0.2289746, 0.6917385, 0.0792869, 0.0000000, 0.0451134, 1.0439444,
])

///|
let mat_xyz_to_p3 : FixedArray[Float] = f9([
  2.4934969, -0.9313836, -0.4027108, -0.8294890, 1.7626641, 0.0236247, 0.0358458, -0.0761724, 0.9568845,
])

///|
let mat_rec2020_to_xyz : FixedArray[Float] = f9([
  0.6369580, 0.1446169, 0.1688809, 0.2627002, 0.6779981, 0.0593017, 0.0000000, 0.0280727, 1.0607577,
])

///|
let mat_xyz_to_rec2020 : FixedArray[Float] = f9([
  1.7166512, -0.3556708, -0.2533663, -0.6666844, 1.6164812, 0.0157685, 0.0176399, -0.0427706, 0.9421031,
])

///|
/// 3x3 row-major multiply: r = a * b.
fn mat3_mul(a : FixedArray[Float], b : FixedArray[Float]) -> FixedArray[Float] {
  FixedArray::makei(9, fn(i) {
    let r = i / 3
    let c = i % 3
    let mut s = (0.0 : Float)
    for k = 0; k < 3; k = k + 1 {
      s = s + a[r * 3 + k] * b[k * 3 + c]
    }
    s
  })
}

///|
fn gamut_to_xyz(g : Gamut) -> FixedArray[Float] {
  match g {
    Gamut::SRGBPrimaries => mat_srgb_to_xyz
    Gamut::P3Primaries => mat_p3_to_xyz
    Gamut::Rec2020Primaries => mat_rec2020_to_xyz
  }
}

///|
fn gamut_from_xyz(g : Gamut) -> FixedArray[Float] {
  match g {
    Gamut::SRGBPrimaries => mat_xyz_to_srgb
    Gamut::P3Primaries => mat_xyz_to_p3
    Gamut::Rec2020Primaries => mat_xyz_to_rec2020
  }
}

///|
/// Linear-light primaries conversion `from` -> `to`. Identity when the gamuts
/// match.
pub fn gamut_convert_linear(
  from : Gamut,
  to : Gamut,
  r : Float,
  g : Float,
  b : Float,
) -> (Float, Float, Float) {
  if from == to {
    return (r, g, b)
  }
  let m = mat3_mul(gamut_from_xyz(to), gamut_to_xyz(from))
  (
    m[0] * r + m[1] * g + m[2] * b,
    m[3] * r + m[4] * g + m[5] * b,
    m[6] * r + m[7] * g + m[8] * b,
  )
}

///|
/// Full space-to-space conversion (transfer function + gamut). Returns the
/// converted channels in `to`'s encoding. Alpha is untouched by colour spaces.
pub fn ColorSpace::convert_rgb(
  self : ColorSpace,
  from : ColorSpace,
  r : Float,
  g : Float,
  b : Float,
) -> (Float, Float, Float) {
  if from == self {
    return (r, g, b)
  }
  let (lr, lg, lb) = from.decode_to_linear(r, g, b)
  let (gr, gg, gb) = gamut_convert_linear(from.primaries(), self.primaries(), lr, lg, lb)
  let (er, eg, eb) = self.encode_from_linear(gr, gg, gb)
  if self.is_extended() {
    (er, eg, eb)
  } else {
    (
      @tmath.clamp_f(er, (0.0 : Float), (1.0 : Float)),
      @tmath.clamp_f(eg, (0.0 : Float), (1.0 : Float)),
      @tmath.clamp_f(eb, (0.0 : Float), (1.0 : Float)),
    )
  }
}

// --------------------------------------------------------------------------- //
// Oklab / Oklch (Björn Ottosson's reference constants)
// --------------------------------------------------------------------------- //

///|
let mat_oklab_m1 : FixedArray[Float] = f9([
  // linear sRGB -> LMS
  0.4122214708, 0.5363325363, 0.0514459929, 0.2119034982, 0.6806995451, 0.1073969566, 0.0883024619, 0.2817188376, 0.6299787005,
])

///|
let mat_oklab_m2 : FixedArray[Float] = f9([
  // LMS' -> Lab
  0.2104542553, 0.7936177850, -0.0040720468, 1.9779984951, -2.4285922050, 0.4505937099, 0.0259040371, 0.7827717662, -0.8086757660,
])

///|
let mat_oklab_m2_inv : FixedArray[Float] = f9([
  // Lab -> LMS'
  1.0, 0.3963377774, 0.2158037573, 1.0, -0.1055613458, -0.0638541728, 1.0, -0.0894841775, -1.2914855480,
])

///|
let mat_oklab_m1_inv : FixedArray[Float] = f9([
  // LMS -> linear sRGB
  4.0767416621, -3.3077115913, 0.2309699292, -1.2684380046, 2.6097574011, -0.3413193965, -0.0041960865, -0.7034186146, 1.7076147010,
])

///|
fn cbrt_approx(x : Float) -> Float {
  if x == (0.0 : Float) {
    return (0.0 : Float)
  }
  let neg = x < (0.0 : Float)
  let ax = if neg { -x } else { x }
  let r = @tmath.pow(ax, (1.0 : Float) / (3.0 : Float))
  if neg { -r } else { r }
}

///|
/// Linear sRGB -> Oklab. Input is *linear light* sRGB (may exceed [0, 1]).
pub fn linear_srgb_to_oklab(r : Float, g : Float, b : Float) -> (Float, Float, Float) {
  let l = mat_oklab_m1[0] * r + mat_oklab_m1[1] * g + mat_oklab_m1[2] * b
  let m = mat_oklab_m1[3] * r + mat_oklab_m1[4] * g + mat_oklab_m1[5] * b
  let s = mat_oklab_m1[6] * r + mat_oklab_m1[7] * g + mat_oklab_m1[8] * b
  let lp = cbrt_approx(l)
  let mp = cbrt_approx(m)
  let sp = cbrt_approx(s)
  (
    mat_oklab_m2[0] * lp + mat_oklab_m2[1] * mp + mat_oklab_m2[2] * sp,
    mat_oklab_m2[3] * lp + mat_oklab_m2[4] * mp + mat_oklab_m2[5] * sp,
    mat_oklab_m2[6] * lp + mat_oklab_m2[7] * mp + mat_oklab_m2[8] * sp,
  )
}

///|
/// Oklab -> linear sRGB.
pub fn oklab_to_linear_srgb(l : Float, a : Float, b : Float) -> (Float, Float, Float) {
  let lp = mat_oklab_m2_inv[0] * l + mat_oklab_m2_inv[1] * a + mat_oklab_m2_inv[2] * b
  let mp = mat_oklab_m2_inv[3] * l + mat_oklab_m2_inv[4] * a + mat_oklab_m2_inv[5] * b
  let sp = mat_oklab_m2_inv[6] * l + mat_oklab_m2_inv[7] * a + mat_oklab_m2_inv[8] * b
  let l3 = lp * lp * lp
  let m3 = mp * mp * mp
  let s3 = sp * sp * sp
  (
    mat_oklab_m1_inv[0] * l3 + mat_oklab_m1_inv[1] * m3 + mat_oklab_m1_inv[2] * s3,
    mat_oklab_m1_inv[3] * l3 + mat_oklab_m1_inv[4] * m3 + mat_oklab_m1_inv[5] * s3,
    mat_oklab_m1_inv[6] * l3 + mat_oklab_m1_inv[7] * m3 + mat_oklab_m1_inv[8] * s3,
  )
}

///|
const TAU : Float = 6.283185307179586

///|
/// Oklab -> Oklch (L unchanged, C = chroma, h = hue in radians [0, 2π)).
pub fn oklab_to_oklch(l : Float, a : Float, b : Float) -> (Float, Float, Float) {
  let c = @tmath.sqrt(a * a + b * b)
  let mut h = @tmath.atan2(b, a)
  if h < (0.0 : Float) {
    h = h + TAU
  }
  if h >= TAU {
    h = h - TAU
  }
  (l, c, h)
}

///|
/// Oklch -> Oklab.
pub fn oklch_to_oklab(l : Float, c : Float, h : Float) -> (Float, Float, Float) {
  (l, c * @tmath.cos(h), c * @tmath.sin(h))
}

// --------------------------------------------------------------------------- //
// Gradient interpolation
// --------------------------------------------------------------------------- //

///|
/// Interpolate two straight-alpha sRGB colours in the requested space.
///
/// `dest` is only consulted by `GradientColorSpace::Destination`, where the
/// interpolation degenerates to plain sRGB channel lerp (the historical
/// behaviour and what a `Destination`-tagged gradient asks for when the
/// target is sRGB).
pub fn GradientColorSpace::interpolate(
  self : GradientColorSpace,
  dest : ColorSpace,
  r0 : Float,
  g0 : Float,
  b0 : Float,
  a0 : Float,
  r1 : Float,
  g1 : Float,
  b1 : Float,
  a1 : Float,
  t : Float,
) -> (Float, Float, Float, Float) {
  // `dest` is consulted once wide-gamut destinations are wired into the
  // renderer (M3 commit 3): Destination-space stops interpolate in the
  // target's own encoding. The CPU reference keeps the sRGB path for now.
  let _ = dest
  let k = @tmath.clamp_f(t, (0.0 : Float), (1.0 : Float))
  let a = a0 + (a1 - a0) * k
  match self {
    GradientColorSpace::Destination | GradientColorSpace::SRGB =>
      (
        r0 + (r1 - r0) * k,
        g0 + (g1 - g0) * k,
        b0 + (b1 - b0) * k,
        a,
      )
    GradientColorSpace::SRGBLinear => {
      let (l0r, l0g, l0b) = (srgb_channel_to_linear(r0), srgb_channel_to_linear(g0), srgb_channel_to_linear(b0))
      let (l1r, l1g, l1b) = (srgb_channel_to_linear(r1), srgb_channel_to_linear(g1), srgb_channel_to_linear(b1))
      let (er, eg, eb) = (
        linear_channel_to_srgb(l0r + (l1r - l0r) * k),
        linear_channel_to_srgb(l0g + (l1g - l0g) * k),
        linear_channel_to_srgb(l0b + (l1b - l0b) * k),
      )
      (er, eg, eb, a)
    }
    GradientColorSpace::Oklab => {
      let (l0r, l0g, l0b) = (srgb_channel_to_linear(r0), srgb_channel_to_linear(g0), srgb_channel_to_linear(b0))
      let (l1r, l1g, l1b) = (srgb_channel_to_linear(r1), srgb_channel_to_linear(g1), srgb_channel_to_linear(b1))
      let (l0, a0c, b0c) = linear_srgb_to_oklab(l0r, l0g, l0b)
      let (l1, a1c, b1c) = linear_srgb_to_oklab(l1r, l1g, l1b)
      let (lr, lg, lb) = oklab_to_linear_srgb(
        l0 + (l1 - l0) * k,
        a0c + (a1c - a0c) * k,
        b0c + (b1c - b0c) * k,
      )
      let (er, eg, eb) = (linear_channel_to_srgb(lr), linear_channel_to_srgb(lg), linear_channel_to_srgb(lb))
      (er, eg, eb, a)
    }
    GradientColorSpace::Oklch => {
      let (l0r, l0g, l0b) = (srgb_channel_to_linear(r0), srgb_channel_to_linear(g0), srgb_channel_to_linear(b0))
      let (l1r, l1g, l1b) = (srgb_channel_to_linear(r1), srgb_channel_to_linear(g1), srgb_channel_to_linear(b1))
      let (l0, a0c, b0c) = linear_srgb_to_oklab(l0r, l0g, l0b)
      let (l1, a1c, b1c) = linear_srgb_to_oklab(l1r, l1g, l1b)
      let (ll0, c0, h0) = oklab_to_oklch(l0, a0c, b0c)
      let (ll1, c1, h1) = oklab_to_oklch(l1, a1c, b1c)
      // Achromatic endpoints inherit the other stop's hue so greys do not
      // inject a random hue direction into the sweep.
      let eps = (0.00001 : Float)
      let (hf, cf) = if c0 < eps {
        (h1, c1 * k)
      } else if c1 < eps {
        (h0, c0 * ((1.0 : Float) - k))
      } else {
        // Shortest-arc hue interpolation.
        let mut dh = h1 - h0
        while dh > (3.141592653589793 : Float) {
          dh = dh - TAU
        }
        while dh < (-3.141592653589793 : Float) {
          dh = dh + TAU
        }
        (h0 + dh * k, c0 + (c1 - c0) * k)
      }
      let (l, aa, bb) = oklch_to_oklab(ll0 + (ll1 - ll0) * k, cf, hf)
      let (lr, lg, lb) = oklab_to_linear_srgb(l, aa, bb)
      let (er, eg, eb) = (linear_channel_to_srgb(lr), linear_channel_to_srgb(lg), linear_channel_to_srgb(lb))
      (er, eg, eb, a)
    }
  }
}

///|
/// Interpolate two `Color` values. Convenience wrapper over `interpolate`.
pub fn GradientColorSpace::interpolate_color(
  self : GradientColorSpace,
  dest : ColorSpace,
  c0 : Color,
  c1 : Color,
  t : Float,
) -> Color {
  let (r, g, b, a) = self.interpolate(
    dest,
    c0.r,
    c0.g,
    c0.b,
    c0.a,
    c1.r,
    c1.g,
    c1.b,
    c1.a,
    t,
  )
  Color::rgba(r, g, b, a)
}
