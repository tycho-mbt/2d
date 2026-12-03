// Composable `ImageFilter` DAG (M3, design doc section 3.4 / 4.3).
//
// Filters are nodes in a directed acyclic graph, modelled after Skia
// `SkImageFilters` and Impeller `FilterContents`. Every node can reference an
// upstream `FilterInput`; the leaves pull from the layer's rendered content
// (`SourceGraphic`) or a backdrop snapshot (`Backdrop`).
//
// The DAG carries two coverage derivations, mirroring Impeller
// `FilterContents::GetCoverage` and Skia's `SkRect` layer-space mapping:
//   * `output_bounds` (forward): the region a filter writes given the input's
//     content bounds — used to size offscreen targets;
//   * `input_bounds` (reverse): the smallest input region needed to produce a
//     requested output region — used to avoid sampling work for pixels that
//     will be cropped or clipped away anyway.

///|
/// Upstream source of a filter node's pixels.
#derive(Eq, Debug)
pub(all) enum FilterInput {
  SourceGraphic // the current layer's rendered content
  Backdrop // backdrop snapshot (for save_backdrop_layer)
  Filter(ImageFilter) // upstream filter node (forms the DAG)
}

///|
#derive(Eq, Debug)
pub(all) enum ImageFilter {
  Blur(Float, Float, TileMode, FilterInput?)
  DropShadow(Float, Float, Float, Float, Color, Bool, FilterInput?) // shadow_only flag
  ColorFilterNode(ColorFilter, FilterInput?)
  Offset(Float, Float, FilterInput?)
  MatrixTransform(Matrix3, @rhi.Filter, FilterInput?)
  Dilate(Float, Float, FilterInput?) // morphological dilation (max filter)
  Erode(Float, Float, FilterInput?) // morphological erosion (min filter)
  Blend(BlendMode2D, FilterInput, FilterInput) // two-input blend
  Arithmetic(Float, Float, Float, Float, Bool, FilterInput, FilterInput) // k1*i1*i2 + k2*i1 + k3*i2 + k4
  Crop(Rect, TileMode, FilterInput?) // clip and fill per TileMode
  Compose(ImageFilter, ImageFilter) // sugar for outer(inner)
}

// --------------------------------------------------------------------------- //
// Constructors
// --------------------------------------------------------------------------- //

///|
pub fn ImageFilter::blur(
  sx : Float,
  sy : Float,
  tile? : TileMode = TileMode::Clamp,
  input? : FilterInput,
) -> ImageFilter {
  ImageFilter::Blur(sx, sy, tile, input)
}

///|
pub fn ImageFilter::drop_shadow(
  dx : Float,
  dy : Float,
  sx : Float,
  sy : Float,
  color : Color,
  shadow_only? : Bool = false,
  input? : FilterInput,
) -> ImageFilter {
  ImageFilter::DropShadow(dx, dy, sx, sy, color, shadow_only, input)
}

///|
pub fn ImageFilter::color_filter(cf : ColorFilter, input? : FilterInput) -> ImageFilter {
  ImageFilter::ColorFilterNode(cf, input)
}

///|
/// Back-compat spelling for the pre-DAG `ColorMatrix` node.
pub fn ImageFilter::color_matrix(m : FixedArray[Float], input? : FilterInput) -> ImageFilter {
  ImageFilter::ColorFilterNode(ColorFilter::Matrix(m), input)
}

///|
pub fn ImageFilter::offset(dx : Float, dy : Float, input? : FilterInput) -> ImageFilter {
  ImageFilter::Offset(dx, dy, input)
}

///|
pub fn ImageFilter::dilate(rx : Float, ry : Float, input? : FilterInput) -> ImageFilter {
  ImageFilter::Dilate(rx, ry, input)
}

///|
pub fn ImageFilter::erode(rx : Float, ry : Float, input? : FilterInput) -> ImageFilter {
  ImageFilter::Erode(rx, ry, input)
}

///|
/// Resolve an optional upstream reference into a `FilterInput`.
pub fn FilterInput::resolve(input? : FilterInput) -> FilterInput {
  match input {
    Some(f) => f
    None => FilterInput::SourceGraphic
  }
}

// --------------------------------------------------------------------------- //
// Coverage propagation
// --------------------------------------------------------------------------- //

///|
/// Gaussian tail reach: 3 sigma covers > 99.7% of the kernel energy, matching
/// the downsampled blur chain's sampling horizon.
fn blur_reach(sx : Float, sy : Float) -> Float {
  (3.0 : Float) * @tmath.max_f(sx, sy)
}

///|
/// Forward propagation: region the filter actually writes, given the input
/// content occupies `input`. Empty input yields an empty output.
pub fn ImageFilter::output_bounds(self : ImageFilter, input : Rect) -> Rect {
  if input.is_empty() {
    return Rect::zero()
  }
  match self {
    Blur(sx, sy, _, _) => input.inflate_xy(blur_reach(sx, sy), blur_reach(sx, sy))
    DropShadow(dx, dy, sx, sy, _, shadow_only, _) => {
      let shadow = input.offset(dx, dy).inflate_xy(blur_reach(sx, sy), blur_reach(sx, sy))
      if shadow_only {
        shadow
      } else {
        input.union(shadow)
      }
    }
    ColorFilterNode(_, _) => input
    Offset(dx, dy, _) => input.offset(dx, dy)
    MatrixTransform(m, _, _) => map_rect_aabb(m, input)
    Dilate(rx, ry, _) => input.inflate_xy(rx, ry)
    Erode(rx, ry, _) => input.inset_xy(rx, ry)
    Blend(_, a, b) => filter_input_output_bounds(a, input).union(filter_input_output_bounds(b, input))
    Arithmetic(_, _, _, _, _, a, b) =>
      filter_input_output_bounds(a, input).union(filter_input_output_bounds(b, input))
    Crop(rect, _, _) => input.intersect(rect)
    Compose(outer, inner) => outer.output_bounds(inner.output_bounds(input))
  }
}

///|
/// Forward propagation for an `FilterInput` reference.
pub fn FilterInput::output_bounds(self : FilterInput, input : Rect) -> Rect {
  match self {
    FilterInput::SourceGraphic | FilterInput::Backdrop => input
    FilterInput::Filter(f) => f.output_bounds(input)
  }
}

///|
fn filter_input_output_bounds(fi : FilterInput, input : Rect) -> Rect {
  fi.output_bounds(input)
}

///|
/// Reverse propagation: smallest input region needed so the filter can fill
/// `output`. An empty result means the output is entirely outside the filter's
/// support and the node can be skipped.
pub fn ImageFilter::input_bounds(self : ImageFilter, output : Rect) -> Rect {
  if output.is_empty() {
    return Rect::zero()
  }
  match self {
    Blur(sx, sy, _, _) => output.inflate_xy(blur_reach(sx, sy), blur_reach(sx, sy))
    DropShadow(dx, dy, sx, sy, _, shadow_only, _) => {
      // The shadow's blurred source lives at (output - offset), the content at
      // `output` itself.
      let needed = output.offset(-dx, -dy).inflate_xy(blur_reach(sx, sy), blur_reach(sx, sy))
      if shadow_only {
        needed
      } else {
        output.union(needed)
      }
    }
    ColorFilterNode(_, _) => output
    Offset(dx, dy, _) => output.offset(-dx, -dy)
    MatrixTransform(m, _, _) => {
      match m.invert() {
        Some(inv) => map_rect_aabb(inv, output)
        None => unbounded_rect()
      }
    }
    Dilate(rx, ry, _) => output.inflate_xy(rx, ry)
    Erode(rx, ry, _) => output.inflate_xy(rx, ry)
    Blend(_, a, b) => filter_input_input_bounds(a, output).union(filter_input_input_bounds(b, output))
    Arithmetic(_, _, _, _, _, a, b) =>
      filter_input_input_bounds(a, output).union(filter_input_input_bounds(b, output))
    Crop(rect, _, _) => output.intersect(rect)
    Compose(outer, inner) => inner.input_bounds(outer.input_bounds(output))
  }
}

///|
/// Reverse propagation for an `FilterInput` reference.
pub fn FilterInput::input_bounds(self : FilterInput, output : Rect) -> Rect {
  match self {
    FilterInput::SourceGraphic | FilterInput::Backdrop => output
    FilterInput::Filter(f) => f.input_bounds(output)
  }
}

///|
fn filter_input_input_bounds(fi : FilterInput, output : Rect) -> Rect {
  fi.input_bounds(output)
}

///|
/// Conservative axis-aligned bound of a transformed rect (maps the four
/// corners; correct for affine + perspective maps, conservative for none).
pub fn map_rect_aabb(m : Matrix3, r : Rect) -> Rect {
  if r.is_empty() {
    return Rect::zero()
  }
  let p0 = m.map_point({ x: r.x, y: r.y })
  let p1 = m.map_point({ x: r.right(), y: r.y })
  let p2 = m.map_point({ x: r.x, y: r.bottom() })
  let p3 = m.map_point({ x: r.right(), y: r.bottom() })
  let x0 = @tmath.min_f(@tmath.min_f(p0.x, p1.x), @tmath.min_f(p2.x, p3.x))
  let y0 = @tmath.min_f(@tmath.min_f(p0.y, p1.y), @tmath.min_f(p2.y, p3.y))
  let x1 = @tmath.max_f(@tmath.max_f(p0.x, p1.x), @tmath.max_f(p2.x, p3.x))
  let y1 = @tmath.max_f(@tmath.max_f(p0.y, p1.y), @tmath.max_f(p2.y, p3.y))
  Rect::from_ltrb(x0, y0, x1, y1)
}

// --------------------------------------------------------------------------- //
// Introspection helpers
// --------------------------------------------------------------------------- //

///|
/// How far outside its input's bounds a *simple* filter writes. Nodes whose
/// extent genuinely depends on their inputs (MatrixTransform, Blend,
/// Arithmetic) return 0 here — callers must use `output_bounds` for those.
pub fn ImageFilter::reach(self : ImageFilter) -> Float {
  match self {
    Blur(sx, sy, _, _) => blur_reach(sx, sy)
    DropShadow(dx, dy, sx, sy, _, _, _) =>
      @tmath.max_f(@tmath.abs_f(dx), @tmath.abs_f(dy)) + blur_reach(sx, sy)
    Dilate(rx, ry, _) => @tmath.max_f(rx, ry)
    Offset(dx, dy, _) => @tmath.max_f(@tmath.abs_f(dx), @tmath.abs_f(dy))
    _ => (0.0 : Float)
  }
}

///|
/// True when the filter never moves pixels (pure colour rewrite). Such filters
/// need no coverage slack and can fuse into the source draw.
pub fn ImageFilter::is_color_only(self : ImageFilter) -> Bool {
  match self {
    ColorFilterNode(_, _) => true
    Compose(outer, inner) => outer.is_color_only() && inner.is_color_only()
    _ => false
  }
}

///|
/// Flatten `Compose` chains into an evaluation order (outermost first).
pub fn ImageFilter::flatten(self : ImageFilter) -> Array[ImageFilter] {
  let out : Array[ImageFilter] = []
  let mut cur = self
  let mut steps = 0
  while steps < 64 {
    steps = steps + 1
    match cur {
      Compose(outer, inner) => {
        out.push(outer)
        cur = inner
      }
      _ => {
        out.push(cur)
        break
      }
    }
  }
  out
}
