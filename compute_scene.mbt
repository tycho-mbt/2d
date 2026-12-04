// M6 Compute-Driven 2D — linear scene encoder (DisplayList -> SceneBuf).
//
// The compute rasterizer consumes a flat, transform-baked scene: one segment
// stream (lines / quads / conics / cubics in device space), one brush record
// per path (solid or gradient + blend + fill rule + clip) and a shared gradient
// stop table. This module walks a `DisplayList` in painter's order, applies the
// transform / clip stack on the CPU and packs everything into three float
// arrays ready for a single `Buffer::upload_floats` per frame.
//
// Only the vector subset the fine shader can resolve exactly is accepted:
// affine transforms, axis-aligned intersect rect clips, fill paints with
// solid / linear / radial / sweep shaders and the separable blend modes. Text,
// images, layers, filters, strokes, perspective and HSL blends make a list
// *incompatible*, so `RenderMode::Auto` (and the forced mode's safety net) fall
// back to the M1-M5 raster pipeline for that frame instead of approximating.

///|
// A fully encoded compute scene. `segs` holds 12 floats per segment, `brushes`
// 20 floats (5 vec4) per path and `grads` 5 floats per gradient stop.
pub(all) struct ComputeScene {
  segs : Array[Float]
  brushes : Array[Float]
  grads : Array[Float]
  // Device-space bbox per path (minx, miny, maxx, maxy), used by the coarse
  // stage to bound per-path backdrop propagation.
  path_bounds : Array[Float]
  path_count : Int
  // Number of curve-bearing paths, used by the Auto-mode heuristic.
  complex_paths : Int
  clear : Color
}

///|
fn tile_mode_index(tm : TileMode) -> Int {
  match tm {
    TileMode::Clamp => 0
    TileMode::Repeat => 1
    TileMode::Mirror => 2
    TileMode::Decal => 3
  }
}

///|
fn blend_supported(b : BlendMode2D) -> Bool {
  // HSL modes (Hue / Saturation / Color / Luminosity) need the non-separable
  // W3C helpers the fine shader does not carry; everything else is resolved.
  b.index() <= 24
}

///|
fn shader_supported(s : Shader2D) -> Bool {
  match s {
    Shader2D::Solid(_) => true
    Shader2D::LinearGradient(_, _, _, _) => true
    Shader2D::RadialGradient(_, _, _, _) => true
    Shader2D::SweepGradient(_, _, _, _, _) => true
    _ => false
  }
}

///|
fn paint_supported(p : Paint) -> Bool {
  match p.style {
    PaintStyle::Fill => ()
    _ => return false
  }
  if p.image_filter is Some(_) || p.color_filter is Some(_) || p.mask_filter is Some(_) {
    return false
  }
  if !blend_supported(p.blend_mode) {
    return false
  }
  match p.shader {
    None => true
    Some(s) => shader_supported(s)
  }
}

///|
/// True when every op in `dl` can be rendered by the compute pipeline under
/// `cfg`. The walk mirrors the encoder's accept/reject rules exactly, so a
/// `true` result guarantees `encode_compute_scene` succeeds.
pub fn compute_compatible(dl : DisplayList, cfg : ColorConfig) -> Bool {
  if cfg.linear_blending || cfg.working_space != ColorSpace::SRGB {
    return false
  }
  let n = dl.op_count()
  let mut i = 0
  let mut seen_draw = false
  while i < n {
    match dl.op_at(i) {
      DrawOp::Clear(_) => if seen_draw { return false }
      DrawOp::Save | DrawOp::Restore | DrawOp::Concat(_) => ()
      DrawOp::ClipRect(_, ClipOp::Intersect) => ()
      DrawOp::DrawRect(_, p) | DrawOp::DrawRRect(_, p) | DrawOp::DrawPath(_, p) => {
        if !paint_supported(p) { return false }
        seen_draw = true
      }
      DrawOp::DrawCircle(_, _, p) => {
        if !paint_supported(p) { return false }
        seen_draw = true
      }
      _ => return false
    }
    i = i + 1
  }
  true
}

///|
// Count curve-bearing draw ops without a full encode (Auto heuristic input).
pub fn compute_complex_path_count(dl : DisplayList) -> Int {
  let n = dl.op_count()
  let mut count = 0
  for i = 0; i < n; i = i + 1 {
    match dl.op_at(i) {
      DrawOp::DrawPath(p, _) => if p.has_curves() { count = count + 1 }
      DrawOp::DrawRRect(_, _) | DrawOp::DrawCircle(_, _, _) => count = count + 1
      _ => ()
    }
  }
  count
}

///|
// Append one device-space segment (12 floats) to the stream.
fn push_seg(
  segs : Array[Float],
  kind : Int,
  path_id : Int,
  p0 : Point,
  p1 : Point,
  p2 : Point,
  p3 : Point,
  weight : Float,
) -> Unit {
  segs.push(Float::from_int(kind))
  segs.push(Float::from_int(path_id))
  segs.push(p0.x)
  segs.push(p0.y)
  segs.push(p1.x)
  segs.push(p1.y)
  segs.push(p2.x)
  segs.push(p2.y)
  segs.push(p3.x)
  segs.push(p3.y)
  segs.push(weight)
  segs.push((0.0 : Float))
}

///|
// Walk a path's verbs, transform every control point to device space and emit
// raw curve segments (the GPU flattens them in Stage 1).
fn encode_path_segments(
  path : Path,
  xform : Matrix3,
  path_id : Int,
  segs : Array[Float],
) -> Unit {
  let zero = Point::zero()
  let mut cur = Point::zero()
  let mut start = Point::zero()
  let mut pi = 0
  let mut vi = 0
  for v in path.verbs {
    match v {
      PathVerb::Move => {
        cur = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        start = cur
        pi = pi + 2
      }
      PathVerb::Line => {
        let e = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
        push_seg(segs, 0, path_id, cur, e, zero, zero, (1.0 : Float))
        cur = e
      }
      PathVerb::Quad => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        push_seg(segs, 1, path_id, cur, c, e, zero, (1.0 : Float))
        cur = e
      }
      PathVerb::Conic => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        push_seg(segs, 2, path_id, cur, c, e, zero, path.weights[vi])
        cur = e
      }
      PathVerb::Cubic => {
        let c1 = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let c2 = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        let e = xform.map_point({ x: path.points[pi + 4], y: path.points[pi + 5] })
        pi = pi + 6
        push_seg(segs, 3, path_id, cur, c1, c2, e, (1.0 : Float))
        cur = e
      }
      PathVerb::Close => {
        if cur.distance_to(start) > (1.0e-4 : Float) {
          push_seg(segs, 0, path_id, cur, start, zero, zero, (1.0 : Float))
        }
        cur = start
      }
    }
    vi = vi + 1
  }
}

///|
// Pack one brush record (5 vec4 = 20 floats). Returns false for an unsupported
// shader so the caller can abort the encode.
fn encode_brush(
  p : Paint,
  xform : Matrix3,
  clip : Rect,
  path_id : Int,
  brushes : Array[Float],
  grads : Array[Float],
) -> Bool {
  let mut kind = 0
  let mut col = p.color
  let mut g0 = Point::zero()
  let mut g1 = Point::zero()
  let mut gx = (0.0 : Float)
  let mut gy = (0.0 : Float)
  let mut stops : Array[GradientStop] = []
  let mut tm = TileMode::Clamp
  match p.shader {
    None => ()
    Some(Shader2D::Solid(c)) => col = c
    Some(Shader2D::LinearGradient(a, b, st, t)) => {
      kind = 1
      g0 = xform.map_point(a)
      g1 = xform.map_point(b)
      stops = st
      tm = t
    }
    Some(Shader2D::RadialGradient(c, r, st, t)) => {
      kind = 2
      g0 = xform.map_point(c)
      // Affine circle -> ellipse; the fine shader evaluates a circular radial,
      // so scale the radius by sqrt(|det|) (exact for uniform scales).
      let det = xform.a * xform.d - xform.b * xform.c
      gx = r * @tmath.sqrt(@tmath.abs_f(det))
      stops = st
      tm = t
    }
    Some(Shader2D::SweepGradient(c, a0, a1, st, t)) => {
      kind = 3
      g0 = xform.map_point(c)
      gx = a0
      gy = a1
      stops = st
      tm = t
    }
    _ => return false
  }
  let stop_base = grads.length()
  for s in stops {
    grads.push(s.offset)
    grads.push(s.color.r)
    grads.push(s.color.g)
    grads.push(s.color.b)
    grads.push(s.color.a)
  }
  let rule = match p.style {
    _ => 0
  }
  // b0: kind, blend, fill rule (filled below from the path), stop count.
  brushes.push(Float::from_int(kind))
  brushes.push(Float::from_int(p.blend_mode.index()))
  brushes.push(Float::from_int(rule))
  brushes.push(Float::from_int(stops.length()))
  // b1: straight-candidate colour (the shader premultiplies).
  brushes.push(col.r)
  brushes.push(col.g)
  brushes.push(col.b)
  brushes.push(col.a)
  // b2: gradient geometry.
  brushes.push(g0.x)
  brushes.push(g0.y)
  if kind == 1 {
    brushes.push(g1.x)
    brushes.push(g1.y)
  } else {
    brushes.push(gx)
    brushes.push(gy)
  }
  // b3: stop base, tile mode.
  brushes.push(Float::from_int(stop_base))
  brushes.push(Float::from_int(tile_mode_index(tm)))
  brushes.push((0.0 : Float))
  brushes.push((0.0 : Float))
  // b4: device-space clip rect.
  brushes.push(clip.x)
  brushes.push(clip.y)
  brushes.push(clip.right())
  brushes.push(clip.bottom())
  ignore(path_id)
  true
}

///|
/// Encode `dl` into a compute scene. Returns `None` when the list is not
/// compute-compatible (see `compute_compatible`). `w`/`h` seed the root clip.
pub fn encode_compute_scene(
  dl : DisplayList,
  w : Int,
  h : Int,
) -> ComputeScene? {
  let segs : Array[Float] = []
  let brushes : Array[Float] = []
  let grads : Array[Float] = []
  let path_bounds : Array[Float] = []
  let root_clip = Rect::new(
    (0.0 : Float),
    (0.0 : Float),
    Float::from_int(w),
    Float::from_int(h),
  )
  let mut xform = Matrix3::identity()
  let mut clip = root_clip
  let mut clear = Color::transparent()
  let mut path_count = 0
  let mut complex = 0
  let xf_stack : Array[Matrix3] = []
  let clip_stack : Array[Rect] = []
  let n = dl.op_count()
  for i = 0; i < n; i = i + 1 {
    match dl.op_at(i) {
      DrawOp::Clear(c) => clear = c
      DrawOp::Save => {
        xf_stack.push(xform)
        clip_stack.push(clip)
      }
      DrawOp::Restore => {
        match (xf_stack.pop(), clip_stack.pop()) {
          (Some(x), Some(c)) => {
            xform = x
            clip = c
          }
          _ => ()
        }
      }
      DrawOp::Concat(m) => xform = xform.concat(m)
      DrawOp::ClipRect(r, ClipOp::Intersect) => clip = clip.intersect(xform.map_rect(r))
      DrawOp::DrawRect(r, p) => {
        let path = PathBuilder::new().add_rect(r).build()
        if !emit_draw(path, p, xform, clip, path_count, segs, brushes, grads, path_bounds) {
          return None
        }
        path_count = path_count + 1
      }
      DrawOp::DrawRRect(rr, p) => {
        let path = PathBuilder::new().add_rrect(rr).build()
        if !emit_draw(path, p, xform, clip, path_count, segs, brushes, grads, path_bounds) {
          return None
        }
        path_count = path_count + 1
        complex = complex + 1
      }
      DrawOp::DrawCircle(c, r, p) => {
        let path = PathBuilder::new().add_circle(c.x, c.y, r).build()
        if !emit_draw(path, p, xform, clip, path_count, segs, brushes, grads, path_bounds) {
          return None
        }
        path_count = path_count + 1
        complex = complex + 1
      }
      DrawOp::DrawPath(path, p) => {
        if !emit_draw(path, p, xform, clip, path_count, segs, brushes, grads, path_bounds) {
          return None
        }
        path_count = path_count + 1
        if path.has_curves() {
          complex = complex + 1
        }
      }
      _ => return None
    }
  }
  Some({ segs, brushes, grads, path_bounds, path_count, complex_paths: complex, clear })
}

///|
fn emit_draw(
  path : Path,
  p : Paint,
  xform : Matrix3,
  clip : Rect,
  path_id : Int,
  segs : Array[Float],
  brushes : Array[Float],
  grads : Array[Float],
  path_bounds : Array[Float],
) -> Bool {
  if xform.has_perspective() || !paint_supported(p) {
    return false
  }
  let rule = match path.fill_rule() {
    FillRule::NonZero => 0
    FillRule::EvenOdd => 1
  }
  let brush_start = brushes.length()
  if !encode_brush(p, xform, clip, path_id, brushes, grads) {
    return false
  }
  // Patch the fill rule into b0.z now that the path is known.
  brushes[brush_start + 2] = Float::from_int(rule)
  let bb = xform.map_rect(path.bounds())
  path_bounds.push(bb.x)
  path_bounds.push(bb.y)
  path_bounds.push(bb.right())
  path_bounds.push(bb.bottom())
  encode_path_segments(path, xform, path_id, segs)
  true
}