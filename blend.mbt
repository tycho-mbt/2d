// The full 29-mode W3C/Skia/Impeller blend-mode set plus its two execution
// paths (M3, design doc sections 3.2 / 4.2).
//
// Two-tier strategy (Impeller `AdvancedBlendContents`):
//   * 14 Porter-Duff modes map onto RHI `BlendState` and run inside the main
//     pass with zero extra cost;
//   * the remaining 15 separable / HSL modes are computed by the programmable
//     `advanced_blend` pass, which snapshots the destination first.
//
// The CPU reference `blend_premul` implements the exact W3C Compositing and
// Blending Level 1 equations and backs the golden-image tests; the advanced
// blend fragment shader mirrors it term by term.

///|
#derive(Eq, Debug)
pub(all) enum BlendMode2D {
  // Porter-Duff (14)
  SrcOver
  Src
  Dst
  DstOver
  SrcIn
  DstIn
  SrcOut
  DstOut
  SrcAtop
  DstAtop
  Xor
  Plus
  Multiply
  Screen
  Darken
  Lighten
  Clear
  // -- M3 additions: separable (7) + Modulate + HSL (4) --
  Overlay
  ColorDodge
  ColorBurn
  HardLight
  SoftLight
  Difference
  Exclusion
  Modulate
  Hue
  Saturation
  Color
  Luminosity
}

///|
/// Stable dense index (used by pipeline caches and the draw-order scheduler).
pub fn BlendMode2D::index(self : BlendMode2D) -> Int {
  match self {
    SrcOver => 0
    Src => 1
    Dst => 2
    DstOver => 3
    SrcIn => 4
    DstIn => 5
    SrcOut => 6
    DstOut => 7
    SrcAtop => 8
    DstAtop => 9
    Xor => 10
    Plus => 11
    Multiply => 12
    Screen => 13
    Darken => 14
    Lighten => 15
    Clear => 16
    Overlay => 17
    ColorDodge => 18
    ColorBurn => 19
    HardLight => 20
    SoftLight => 21
    Difference => 22
    Exclusion => 23
    Modulate => 24
    Hue => 25
    Saturation => 26
    Color => 27
    Luminosity => 28
  }
}

///|
/// Total number of blend modes (29).
pub const BLEND_MODES : Int = 29

///|
/// True when the mode can be expressed exactly by RHI fixed-function blending.
/// The remaining 15 modes route through the programmable advanced-blend pass.
pub fn BlendMode2D::is_hardware_blended(self : BlendMode2D) -> Bool {
  match self {
    Clear => true
    Src => true
    Dst => true
    SrcOver => true
    DstOver => true
    SrcIn => true
    DstIn => true
    SrcOut => true
    DstOut => true
    SrcAtop => true
    DstAtop => true
    Xor => true
    Plus => true
    Modulate => true
    _ => false
  }
}

///|
pub fn BlendMode2D::to_rhi(self : BlendMode2D) -> @rhi.BlendMode {
  match self {
    SrcOver => @rhi.BlendMode::Premultiplied
    Src => @rhi.BlendMode::Opaque
    Dst => @rhi.BlendMode::Opaque
    DstOver => @rhi.BlendMode::Premultiplied
    SrcIn => @rhi.BlendMode::SrcIn
    DstIn => @rhi.BlendMode::DstIn
    SrcOut => @rhi.BlendMode::Premultiplied
    DstOut => @rhi.BlendMode::Premultiplied
    SrcAtop => @rhi.BlendMode::Premultiplied
    DstAtop => @rhi.BlendMode::Premultiplied
    Xor => @rhi.BlendMode::Premultiplied
    Plus => @rhi.BlendMode::Additive
    Modulate => @rhi.BlendMode::Multiply
    Multiply => @rhi.BlendMode::Multiply
    Screen => @rhi.BlendMode::Additive
    Darken => @rhi.BlendMode::Opaque
    Lighten => @rhi.BlendMode::Opaque
    // Advanced modes have no fixed-function spelling; the renderer routes
    // them through the advanced-blend pass before a pipeline is chosen. The
    // fallback keeps the mapping total.
    _ => @rhi.BlendMode::Premultiplied
  }
}

///|
// Explicit blend equations for modes the preset `BlendMode` values do not
// cover. `None` means the preset is exact.
pub fn BlendMode2D::to_blend_state(self : BlendMode2D) -> @rhi.BlendState? {
  let one = @rhi.BlendFactor::One
  let zero = @rhi.BlendFactor::Zero
  let sa = @rhi.BlendFactor::SrcAlpha
  let osa = @rhi.BlendFactor::OneMinusSrcAlpha
  let da = @rhi.BlendFactor::DstAlpha
  let oda = @rhi.BlendFactor::OneMinusDstAlpha
  match self {
    SrcOver => None
    Src => None
    Dst => Some(@rhi.BlendState::new(zero, one, zero, one))
    DstOver => Some(@rhi.BlendState::new(oda, one, oda, one))
    SrcIn => None
    DstIn => None
    SrcOut => Some(@rhi.BlendState::new(oda, zero, oda, zero))
    DstOut => Some(@rhi.BlendState::new(zero, osa, zero, osa))
    SrcAtop => Some(@rhi.BlendState::new(da, osa, da, osa))
    DstAtop => Some(@rhi.BlendState::new(oda, sa, oda, sa))
    Xor => Some(@rhi.BlendState::new(oda, osa, oda, osa))
    Plus => Some(@rhi.BlendState::new(one, one, one, one))
    Modulate => None
    Multiply => None
    // Clear is the only all-zero-factor preset; spell it explicitly so the
    // fixed-function path never has to interpret the preset.
    Clear => Some(@rhi.BlendState::new(zero, zero, zero, zero))
    Screen => Some(
      @rhi.BlendState::new(
        @rhi.BlendFactor::OneMinusDstColor,
        one,
        one,
        osa,
      ),
    )
    Darken => Some(
      @rhi.BlendState::new(one, one, one, osa, color_op=@rhi.BlendOp::Min),
    )
    Lighten => Some(
      @rhi.BlendState::new(one, one, one, osa, color_op=@rhi.BlendOp::Max),
    )
    _ => None
  }
}

// --------------------------------------------------------------------------- //
// CPU reference model (W3C Compositing and Blending Level 1)
// --------------------------------------------------------------------------- //

///|
fn blend_multiply(cb : Float, cs : Float) -> Float {
  cs * cb
}

///|
fn blend_screen(cb : Float, cs : Float) -> Float {
  cs + cb - cs * cb
}

///|
fn blend_overlay(cb : Float, cs : Float) -> Float {
  // Overlay(Cb, Cs) = HardLight(Cs, Cb).
  blend_hard_light(cs, cb)
}

///|
fn blend_hard_light(cb : Float, cs : Float) -> Float {
  if cs <= (0.5 : Float) {
    blend_multiply(cb, cs * (2.0 : Float))
  } else {
    blend_screen(cb, cs * (2.0 : Float) - (1.0 : Float))
  }
}

///|
fn blend_soft_light_d(cb : Float) -> Float {
  if cb <= (0.25 : Float) {
    ((16.0 : Float) * cb - (12.0 : Float)) * cb * cb + (4.0 : Float) * cb
  } else {
    @tmath.sqrt(cb)
  }
}

///|
fn blend_soft_light(cb : Float, cs : Float) -> Float {
  if cs <= (0.5 : Float) {
    cb - ((1.0 : Float) - (2.0 : Float) * cs) * cb * ((1.0 : Float) - cb)
  } else {
    cb + ((2.0 : Float) * cs - (1.0 : Float)) * (blend_soft_light_d(cb) - cb)
  }
}

///|
fn blend_color_dodge(cb : Float, cs : Float) -> Float {
  if cb == (0.0 : Float) {
    (0.0 : Float)
  } else if cs >= (1.0 : Float) {
    (1.0 : Float)
  } else {
    @tmath.min_f((1.0 : Float), cb / ((1.0 : Float) - cs))
  }
}

///|
fn blend_color_burn(cb : Float, cs : Float) -> Float {
  if cb >= (1.0 : Float) {
    (1.0 : Float)
  } else if cs <= (0.0 : Float) {
    (0.0 : Float)
  } else {
    (1.0 : Float) - @tmath.min_f((1.0 : Float), ((1.0 : Float) - cb) / cs)
  }
}

///|
fn blend_difference(cb : Float, cs : Float) -> Float {
  @tmath.abs_f(cb - cs)
}

///|
fn blend_exclusion(cb : Float, cs : Float) -> Float {
  cb + cs - (2.0 : Float) * cb * cs
}

///|
fn w3c_lum(c : (Float, Float, Float)) -> Float {
  c.0 * (0.3 : Float) + c.1 * (0.59 : Float) + c.2 * (0.11 : Float)
}

///|
fn w3c_clip_color(c : (Float, Float, Float)) -> (Float, Float, Float) {
  let l = w3c_lum(c)
  let n = @tmath.min_f(c.0, @tmath.min_f(c.1, c.2))
  let x = @tmath.max_f(c.0, @tmath.max_f(c.1, c.2))
  if n < (0.0 : Float) {
    (
      l + (c.0 - l) * l / (l - n),
      l + (c.1 - l) * l / (l - n),
      l + (c.2 - l) * l / (l - n),
    )
  } else if x > (1.0 : Float) {
    (
      l + (c.0 - l) * ((1.0 : Float) - l) / (x - l),
      l + (c.1 - l) * ((1.0 : Float) - l) / (x - l),
      l + (c.2 - l) * ((1.0 : Float) - l) / (x - l),
    )
  } else {
    c
  }
}

///|
fn w3c_set_lum(c : (Float, Float, Float), l : Float) -> (Float, Float, Float) {
  let d = l - w3c_lum(c)
  let c2 = (c.0 + d, c.1 + d, c.2 + d)
  w3c_clip_color(c2)
}

///|
fn w3c_sat(c : (Float, Float, Float)) -> Float {
  @tmath.max_f(c.0, @tmath.max_f(c.1, c.2)) - @tmath.min_f(c.0, @tmath.min_f(c.1, c.2))
}

///|
fn w3c_set_sat(c : (Float, Float, Float), s : Float) -> (Float, Float, Float) {
  // Sort the channels and rebuild them around the mid channel.
  let mid = @tmath.max_f(@tmath.min_f(c.0, c.1), @tmath.min_f(@tmath.max_f(c.0, c.1), c.2))
  let mx = @tmath.max_f(@tmath.max_f(c.0, c.1), c.2)
  let mn = @tmath.min_f(@tmath.min_f(c.0, c.1), c.2)
  if mx > mn {
    let mid2 = (mid - mn) * s / (mx - mn)
    let mx2 = s
    let mn2 = (0.0 : Float)
    let r = if c.0 == mx {
      mx2
    } else if c.0 == mn {
      mn2
    } else {
      mid2
    }
    let g = if c.1 == mx {
      mx2
    } else if c.1 == mn {
      mn2
    } else {
      mid2
    }
    let b = if c.2 == mx {
      mx2
    } else if c.2 == mn {
      mn2
    } else {
      mid2
    }
    (r, g, b)
  } else {
    (0.0, 0.0, 0.0)
  }
}

///|
fn blend_hue(cb : (Float, Float, Float), cs : (Float, Float, Float)) -> (Float, Float, Float) {
  w3c_set_lum(w3c_set_sat(cs, w3c_sat(cb)), w3c_lum(cb))
}

///|
fn blend_saturation(cb : (Float, Float, Float), cs : (Float, Float, Float)) -> (Float, Float, Float) {
  w3c_set_lum(w3c_set_sat(cb, w3c_sat(cs)), w3c_lum(cb))
}

///|
fn blend_color_mode(cb : (Float, Float, Float), cs : (Float, Float, Float)) -> (Float, Float, Float) {
  w3c_set_lum(cs, w3c_lum(cb))
}

///|
fn blend_luminosity(cb : (Float, Float, Float), cs : (Float, Float, Float)) -> (Float, Float, Float) {
  w3c_set_lum(cb, w3c_lum(cs))
}

///|
/// Separable / HSL blend function in the *straight-alpha* (unpremultiplied)
/// domain, per W3C Compositing and Blending Level 1.
pub fn BlendMode2D::blend_function(self : BlendMode2D, cb : (Float, Float, Float), cs : (Float, Float, Float)) -> (Float, Float, Float) {
  match self {
    Multiply => (blend_multiply(cb.0, cs.0), blend_multiply(cb.1, cs.1), blend_multiply(cb.2, cs.2))
    Screen => (blend_screen(cb.0, cs.0), blend_screen(cb.1, cs.1), blend_screen(cb.2, cs.2))
    Overlay => (blend_overlay(cb.0, cs.0), blend_overlay(cb.1, cs.1), blend_overlay(cb.2, cs.2))
    Darken => (@tmath.min_f(cb.0, cs.0), @tmath.min_f(cb.1, cs.1), @tmath.min_f(cb.2, cs.2))
    Lighten => (@tmath.max_f(cb.0, cs.0), @tmath.max_f(cb.1, cs.1), @tmath.max_f(cb.2, cs.2))
    ColorDodge => (
      blend_color_dodge(cb.0, cs.0),
      blend_color_dodge(cb.1, cs.1),
      blend_color_dodge(cb.2, cs.2),
    )
    ColorBurn => (
      blend_color_burn(cb.0, cs.0),
      blend_color_burn(cb.1, cs.1),
      blend_color_burn(cb.2, cs.2),
    )
    HardLight => (
      blend_hard_light(cb.0, cs.0),
      blend_hard_light(cb.1, cs.1),
      blend_hard_light(cb.2, cs.2),
    )
    SoftLight => (
      blend_soft_light(cb.0, cs.0),
      blend_soft_light(cb.1, cs.1),
      blend_soft_light(cb.2, cs.2),
    )
    Difference => (blend_difference(cb.0, cs.0), blend_difference(cb.1, cs.1), blend_difference(cb.2, cs.2))
    Exclusion => (blend_exclusion(cb.0, cs.0), blend_exclusion(cb.1, cs.1), blend_exclusion(cb.2, cs.2))
    Hue => blend_hue(cb, cs)
    Saturation => blend_saturation(cb, cs)
    Color => blend_color_mode(cb, cs)
    Luminosity => blend_luminosity(cb, cs)
    _ => cs
  }
}

///|
/// Reference compositor. Inputs are premultiplied sRGB colours; the output is
/// the premultiplied result of compositing `src` onto `dst`.
///
/// The 14 Porter-Duff / `Plus` / `Modulate` modes use their exact premultiplied
/// equations (matching the hardware fast path); the 15 advanced modes run the
/// W3C unpremul -> blend -> premul source-over composite.
pub fn BlendMode2D::blend_premul(self : BlendMode2D, src : Color, dst : Color) -> Color {
  let sa = src.a
  let da = dst.a
  let out : (Float, Float, Float, Float) = match self {
    Clear => (0.0, 0.0, 0.0, 0.0)
    Src => (src.r, src.g, src.b, sa)
    Dst => (dst.r, dst.g, dst.b, da)
    SrcOver => (
      src.r + dst.r * ((1.0 : Float) - sa),
      src.g + dst.g * ((1.0 : Float) - sa),
      src.b + dst.b * ((1.0 : Float) - sa),
      sa + da * ((1.0 : Float) - sa),
    )
    DstOver => (
      dst.r + src.r * ((1.0 : Float) - da),
      dst.g + src.g * ((1.0 : Float) - da),
      dst.b + src.b * ((1.0 : Float) - da),
      da + sa * ((1.0 : Float) - da),
    )
    SrcIn => (src.r * da, src.g * da, src.b * da, sa * da)
    DstIn => (dst.r * sa, dst.g * sa, dst.b * sa, sa * da)
    SrcOut => (
      src.r * ((1.0 : Float) - da),
      src.g * ((1.0 : Float) - da),
      src.b * ((1.0 : Float) - da),
      sa * ((1.0 : Float) - da),
    )
    DstOut => (
      dst.r * ((1.0 : Float) - sa),
      dst.g * ((1.0 : Float) - sa),
      dst.b * ((1.0 : Float) - sa),
      da * ((1.0 : Float) - sa),
    )
    SrcAtop => (
      src.r * da + dst.r * ((1.0 : Float) - sa),
      src.g * da + dst.g * ((1.0 : Float) - sa),
      src.b * da + dst.b * ((1.0 : Float) - sa),
      da,
    )
    DstAtop => (
      dst.r * sa + src.r * ((1.0 : Float) - da),
      dst.g * sa + src.g * ((1.0 : Float) - da),
      dst.b * sa + src.b * ((1.0 : Float) - da),
      sa,
    )
    Xor => (
      src.r * ((1.0 : Float) - da) + dst.r * ((1.0 : Float) - sa),
      src.g * ((1.0 : Float) - da) + dst.g * ((1.0 : Float) - sa),
      src.b * ((1.0 : Float) - da) + dst.b * ((1.0 : Float) - sa),
      sa * ((1.0 : Float) - da) + da * ((1.0 : Float) - sa),
    )
    Plus => (
      @tmath.min_f((1.0 : Float), src.r + dst.r),
      @tmath.min_f((1.0 : Float), src.g + dst.g),
      @tmath.min_f((1.0 : Float), src.b + dst.b),
      @tmath.min_f((1.0 : Float), sa + da),
    )
    Modulate => (src.r * dst.r, src.g * dst.g, src.b * dst.b, sa * da)
    _ => {
      // W3C: unpremul, blend, premul source-over composite.
      let cs : (Float, Float, Float) = if sa > (0.00001 : Float) {
        (src.r / sa, src.g / sa, src.b / sa)
      } else {
        (0.0, 0.0, 0.0)
      }
      let cb : (Float, Float, Float) = if da > (0.00001 : Float) {
        (dst.r / da, dst.g / da, dst.b / da)
      } else {
        (0.0, 0.0, 0.0)
      }
      let b = self.blend_function(cb, cs)
      let ao = sa + da * ((1.0 : Float) - sa)
      let co0 = sa * da * b.0 + sa * ((1.0 : Float) - da) * cs.0 + ((1.0 : Float) - sa) * da * cb.0
      let co1 = sa * da * b.1 + sa * ((1.0 : Float) - da) * cs.1 + ((1.0 : Float) - sa) * da * cb.1
      let co2 = sa * da * b.2 + sa * ((1.0 : Float) - da) * cs.2 + ((1.0 : Float) - sa) * da * cb.2
      (co0, co1, co2, ao)
    }
  }
  Color::rgba(out.0, out.1, out.2, out.3)
}
