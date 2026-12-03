// Declarative 2D Canvas recording into an immutable DisplayList (inspired by SkCanvas).

///|
priv struct CanvasSaveEntry {
  transform : Matrix3
}

///|
pub struct Canvas {
  priv builder : DisplayListBuilder
  priv stack : Array[CanvasSaveEntry]
  priv mut cur_transform : Matrix3
  priv mut bounds : Rect
}

///|
pub fn Canvas::new() -> Canvas {
  {
    builder: DisplayListBuilder::new(),
    stack: [],
    cur_transform: Matrix3::identity(),
    bounds: Rect::zero(),
  }
}

///|
fn Canvas::expand_bounds(self : Canvas, local_rect : Rect) -> Unit {
  if local_rect.is_empty() {
    return
  }
  let mapped = self.cur_transform.map_rect(local_rect)
  self.bounds = self.bounds.union(mapped)
}

///|
// Record one op. `local_rect` is the op's extent in the current user space; it is
// mapped to device space both for the list bounds and for the R-Tree entry.
fn Canvas::emit(self : Canvas, op : DrawOp, local_rect : Rect) -> Unit {
  let device = if local_rect.is_empty() {
    Rect::zero()
  } else {
    self.cur_transform.map_rect(local_rect)
  }
  self.expand_bounds(local_rect)
  self.builder.push(op, device)
}

///|
pub fn Canvas::save_count(self : Canvas) -> Int {
  self.stack.length() + 1
}

///|
pub fn Canvas::save(self : Canvas) -> Int {
  let prev = self.save_count()
  self.stack.push({ transform: self.cur_transform })
  self.builder.push(DrawOp::Save, Rect::zero())
  prev
}

///|
pub fn Canvas::save_layer(
  self : Canvas,
  bounds? : Rect,
  paint? : Paint = Paint::new(),
) -> Int {
  let prev = self.save_count()
  self.stack.push({ transform: self.cur_transform })
  let local_rect = match bounds {
    Some(b) => b
    None => Rect::zero()
  }
  self.builder.push(DrawOp::SaveLayer(bounds, paint), self.cur_transform.map_rect(local_rect))
  if !local_rect.is_empty() {
    self.expand_bounds(local_rect)
  }
  prev
}

///|
pub fn Canvas::save_backdrop_layer(
  self : Canvas,
  bounds : Rect,
  filter : ImageFilter,
) -> Int {
  let prev = self.save_count()
  self.stack.push({ transform: self.cur_transform })
  self.emit(DrawOp::SaveBackdropLayer(bounds, filter), bounds)
  prev
}

///|
pub fn Canvas::restore(self : Canvas) -> Unit {
  match self.stack.pop() {
    Some(entry) => {
      self.cur_transform = entry.transform
      self.builder.push(DrawOp::Restore, Rect::zero())
    }
    None => ()
  }
}

///|
/// Runs `f` inside an automatically paired `save()` / `restore()`.
pub fn Canvas::with_save(self : Canvas, f : (Canvas) -> Unit) -> Unit {
  let _ = self.save()
  f(self)
  self.restore()
}

///|
/// Runs `f` inside an automatically paired `save_layer()` / `restore()`.
pub fn Canvas::with_layer(
  self : Canvas,
  bounds? : Rect,
  paint? : Paint = Paint::new(),
  f : (Canvas) -> Unit,
) -> Unit {
  let _ = self.save_layer(bounds?=bounds, paint=paint)
  f(self)
  self.restore()
}

///|
pub fn Canvas::restore_to_count(self : Canvas, target_count : Int) -> Unit {
  let target = if target_count < 1 { 1 } else { target_count }
  while self.save_count() > target {
    self.restore()
  }
}

///|
pub fn Canvas::concat(self : Canvas, mat : Matrix3) -> Unit {
  self.cur_transform = self.cur_transform.concat(mat)
  self.builder.push(DrawOp::Concat(mat), Rect::zero())
}

///|
pub fn Canvas::translate(self : Canvas, dx : Float, dy : Float) -> Unit {
  self.concat(Matrix3::translate(dx, dy))
}

///|
pub fn Canvas::scale(self : Canvas, sx : Float, sy : Float) -> Unit {
  self.concat(Matrix3::scale(sx, sy))
}

///|
pub fn Canvas::rotate(self : Canvas, radians : Float) -> Unit {
  self.concat(Matrix3::rotate(radians))
}

///|
pub fn Canvas::clip_rect(
  self : Canvas,
  rect : Rect,
  op? : ClipOp = ClipOp::Intersect,
) -> Unit {
  self.builder.push(DrawOp::ClipRect(rect, op), Rect::zero())
}

///|
pub fn Canvas::clip_rrect(
  self : Canvas,
  rrect : RRect,
  op? : ClipOp = ClipOp::Intersect,
) -> Unit {
  self.builder.push(DrawOp::ClipRRect(rrect, op), Rect::zero())
}

///|
pub fn Canvas::clip_path(
  self : Canvas,
  path : Path,
  op? : ClipOp = ClipOp::Intersect,
) -> Unit {
  self.builder.push(DrawOp::ClipPath(path, op), Rect::zero())
}

///|
pub fn Canvas::clear(self : Canvas, color : Color) -> Unit {
  self.emit(DrawOp::Clear(color), unbounded_rect())
}

///|
// Paint-level filters apply per draw: wrap the draw in a single-op layer so
// the layer composite performs the blur/color-matrix. Returns the paint to use
// for the inner draw and whether a matching restore is required.
//
// `inline_ok` marks draws whose shading runs through the Tier-1 prim pipeline
// (rect / rrect / circle / line / image / glyph): an affine-only color filter
// there is applied *inline* in the fragment stage (M3, design doc 4.4) and no
// layer is needed. Path-based draws keep the layer wrap.
fn Canvas::begin_filtered(
  self : Canvas,
  bounds : Rect,
  paint : Paint,
  inline_ok? : Bool = false,
) -> (Paint, Bool) {
  let cf_inline = match (paint.color_filter, paint.mask_filter, paint.image_filter) {
    (Some(cf), None, None) => cf.is_inline_capable()
    _ => false
  }
  if inline_ok && cf_inline {
    return (paint, false)
  }
  let has = match (paint.color_filter, paint.mask_filter) {
    (None, None) => false
    _ => true
  }
  if !has {
    return (paint, false)
  }
  self.expand_bounds(bounds)
  let _ = self.save_layer(bounds=bounds, paint=paint)
  ({ ..paint, color_filter: None, mask_filter: None }, true)
}

///|
fn Canvas::end_filtered(self : Canvas, layered : Bool) -> Unit {
  if layered {
    self.restore()
  }
}

///|
pub fn Canvas::draw_rect(self : Canvas, rect : Rect, paint : Paint) -> Unit {
  let (p, layered) = self.begin_filtered(rect, paint, inline_ok=true)
  self.emit(DrawOp::DrawRect(rect, p), rect)
  self.end_filtered(layered)
}

///|
pub fn Canvas::draw_rrect(self : Canvas, rrect : RRect, paint : Paint) -> Unit {
  let pad = if paint.style == PaintStyle::Fill {
    (0.0 : Float)
  } else {
    paint.stroke_width * (0.5 : Float)
  }
  let bounds = rrect.rect.inflate(pad)
  let (p, layered) = self.begin_filtered(bounds, paint, inline_ok=true)
  self.emit(DrawOp::DrawRRect(rrect, p), rrect.rect)
  self.end_filtered(layered)
}

///|
pub fn Canvas::draw_circle(
  self : Canvas,
  center : Point,
  radius : Float,
  paint : Paint,
) -> Unit {
  let d = radius * (2.0 : Float)
  let bounds = Rect::new(center.x - radius, center.y - radius, d, d)
  let (p, layered) = self.begin_filtered(bounds, paint, inline_ok=true)
  self.emit(DrawOp::DrawCircle(center, radius, p), bounds)
  self.end_filtered(layered)
}

///|
pub fn Canvas::draw_line(
  self : Canvas,
  p0 : Point,
  p1 : Point,
  paint : Paint,
) -> Unit {
  let pad = paint.stroke_width * (0.5 : Float)
  let r = Rect::from_ltrb(
    @tmath.min_f(p0.x, p1.x) - pad,
    @tmath.min_f(p0.y, p1.y) - pad,
    @tmath.max_f(p0.x, p1.x) + pad,
    @tmath.max_f(p0.y, p1.y) + pad,
  )
  let (p, layered) = self.begin_filtered(r, paint, inline_ok=true)
  self.emit(DrawOp::DrawLine(p0, p1, p), r)
  self.end_filtered(layered)
}

///|
pub fn Canvas::draw_rrect_shadow(
  self : Canvas,
  rrect : RRect,
  shadow : BoxShadow,
) -> Unit {
  let pad = shadow.blur + shadow.spread
  self.emit(
    DrawOp::DrawRRectShadow(rrect, shadow.dx, shadow.dy, shadow.blur, shadow.spread, shadow.color),
    rrect.rect.offset(shadow.dx, shadow.dy).inflate(pad),
  )
}

///|
pub fn Canvas::draw_path(self : Canvas, path : Path, paint : Paint) -> Unit {
  // Path effects rewrite geometry once, at record time, so the display list
  // only ever holds final geometry and replay stays trivially cheap.
  let (geom, expanded, resolved) = match paint.path_effect {
    Some(effect) => (
      effect.apply(path),
      effect.expansion(),
      { ..paint, path_effect: None },
    )
    None => (path, (0.0 : Float), paint)
  }
  let pad = if resolved.style == PaintStyle::Fill {
    (0.0 : Float)
  } else {
    resolved.stroke_width * (0.5 : Float)
  }
  let bounds = geom.bounds().inflate(pad + expanded)
  let (p, layered) = self.begin_filtered(bounds, resolved)
  self.emit(DrawOp::DrawPath(geom, p), bounds)
  self.end_filtered(layered)
}

///|
// Drop shadow for an arbitrary path: offset the path, draw it into a layer,
// and blur the layer on composite. `spread` grows the shape before blurring,
// matching `draw_rrect_shadow`.
pub fn Canvas::draw_path_shadow(
  self : Canvas,
  path : Path,
  shadow : BoxShadow,
) -> Unit {
  let shadow_path = path.translated(shadow.dx, shadow.dy)
  // A positive spread grows the silhouette before blurring. Paths have no
  // shader-side growth, so the fill is paired with a stroke of twice the spread
  // that overlaps the outline.
  let paint = Paint::fill(shadow.color)
  let grow = shadow.spread > (0.0 : Float)
  let grow_paint = Paint::new(
    color=shadow.color,
    style=PaintStyle::Stroke,
    stroke_width=shadow.spread * (2.0 : Float),
  )
  if shadow.blur <= (0.0 : Float) {
    self.draw_path(shadow_path, paint)
    if grow {
      self.draw_path(shadow_path, grow_paint)
    }
    return
  }
  let b = shadow_path.bounds().inflate(shadow.blur + shadow.spread + (2.0 : Float))
  self.expand_bounds(b)
  let _ = self.save_layer(
    bounds=b,
    paint=Paint::new(mask_filter=MaskFilter::blur(shadow.blur, shadow.blur)),
  )
  self.draw_path(shadow_path, paint)
  if grow {
    self.draw_path(shadow_path, grow_paint)
  }
  self.restore()
}

///|
pub fn Canvas::draw_oval(self : Canvas, rect : Rect, paint : Paint) -> Unit {
  let p = PathBuilder::new().add_oval(rect).build()
  self.draw_path(p, paint)
}

///|
pub fn Canvas::draw_arc(
  self : Canvas,
  rect : Rect,
  start_degrees : Float,
  sweep_degrees : Float,
  paint : Paint,
) -> Unit {
  let pb = PathBuilder::new()
  let _ = pb.arc_to(rect, start_degrees, sweep_degrees, force_move=true)
  if @tmath.abs_f(sweep_degrees) >= (359.999 : Float) {
    let _ = pb.close()
  }
  self.draw_path(pb.build(), paint)
}

///|
// Draw the ring between two rounded rects. Fill uses an EvenOdd path; stroke
// draws both contours.
pub fn Canvas::draw_drrect(
  self : Canvas,
  outer : RRect,
  inner : RRect,
  paint : Paint,
) -> Unit {
  if paint.style == PaintStyle::Fill || paint.style == PaintStyle::StrokeAndFill {
    let p = PathBuilder::new()
      .add_rrect(outer)
      .add_rrect(inner)
      .build(fill_rule=FillRule::EvenOdd)
    self.draw_path(p, { ..paint, style: PaintStyle::Fill })
  }
  if paint.style == PaintStyle::Stroke || paint.style == PaintStyle::StrokeAndFill {
    let sp = { ..paint, style: PaintStyle::Stroke }
    self.draw_rrect(outer, sp)
    if !inner.rect.is_empty() {
      self.draw_rrect(inner, sp)
    }
  }
}

///|
pub fn Canvas::draw_points(
  self : Canvas,
  points : Array[Point],
  paint : Paint,
) -> Unit {
  let r = @tmath.max_f(paint.stroke_width * (0.5 : Float), (0.5 : Float))
  for p in points {
    self.draw_circle(p, r, paint)
  }
}

///|
pub fn Canvas::draw_dashed_path(
  self : Canvas,
  path : Path,
  pattern : Array[Float],
  phase : Float,
  paint : Paint,
) -> Unit {
  self.draw_path(path.dashed(pattern, phase~), paint)
}

///|
pub fn Canvas::draw_image(
  self : Canvas,
  image : Image2D,
  pos : Point,
  paint? : Paint = Paint::new(),
) -> Unit {
  let src = Rect::new(
    (0.0 : Float),
    (0.0 : Float),
    Float::from_int(image.width),
    Float::from_int(image.height),
  )
  let dst = Rect::new(
    pos.x,
    pos.y,
    Float::from_int(image.width),
    Float::from_int(image.height),
  )
  self.draw_image_rect(image, src, dst, paint~)
}

///|
pub fn Canvas::draw_image_rect(
  self : Canvas,
  image : Image2D,
  src : Rect,
  dst : Rect,
  paint? : Paint = Paint::new(),
) -> Unit {
  let (p, layered) = self.begin_filtered(dst, paint, inline_ok=true)
  self.emit(DrawOp::DrawImage(image, src, dst, p), dst)
  self.end_filtered(layered)
}

///|
// Emit many sub-rects of one image as a single indexed mesh (one draw).
fn Canvas::draw_image_quads(
  self : Canvas,
  image : Image2D,
  quads : Array[(Rect, Rect)],
  paint : Paint,
) -> Unit {
  if quads.length() == 0 {
    return
  }
  let iw = Float::from_int(image.width)
  let ih = Float::from_int(image.height)
  if iw <= (0.0 : Float) || ih <= (0.0 : Float) {
    return
  }
  let verts : Array[Vertex2D] = []
  let idx : Array[Int] = []
  for q in quads {
    let src = q.0
    let dst = q.1
    if dst.width <= (0.0 : Float) || dst.height <= (0.0 : Float) {
      continue
    }
    let u0 = src.x / iw
    let v0 = src.y / ih
    let u1 = src.right() / iw
    let v1 = src.bottom() / ih
    let base = verts.length()
    verts.push(Vertex2D::new(dst.x, dst.y, u=u0, v=v0))
    verts.push(Vertex2D::new(dst.right(), dst.y, u=u1, v=v0))
    verts.push(Vertex2D::new(dst.right(), dst.bottom(), u=u1, v=v1))
    verts.push(Vertex2D::new(dst.x, dst.bottom(), u=u0, v=v1))
    idx.push(base)
    idx.push(base + 1)
    idx.push(base + 2)
    idx.push(base)
    idx.push(base + 2)
    idx.push(base + 3)
  }
  if verts.length() == 0 {
    return
  }
  self.draw_vertices(verts, idx, paint~, image=image)
}

///|
// Nine-patch: corners keep their source size, edges stretch, center scales.
pub fn Canvas::draw_nine_patch(
  self : Canvas,
  image : Image2D,
  center_src : Rect,
  dst : Rect,
  paint? : Paint = Paint::new(),
) -> Unit {
  let iw = Float::from_int(image.width)
  let ih = Float::from_int(image.height)
  let l = @tmath.clamp_f(center_src.x, (0.0 : Float), iw)
  let t = @tmath.clamp_f(center_src.y, (0.0 : Float), ih)
  let r = iw - @tmath.clamp_f(center_src.right(), (0.0 : Float), iw)
  let b = ih - @tmath.clamp_f(center_src.bottom(), (0.0 : Float), ih)
  let sx : Array[Float] = [(0.0 : Float), l, iw - r, iw]
  let sy : Array[Float] = [(0.0 : Float), t, ih - b, ih]
  let dx : Array[Float] = [dst.x, dst.x + l, dst.right() - r, dst.right()]
  let dy : Array[Float] = [dst.y, dst.y + t, dst.bottom() - b, dst.bottom()]
  let quads : Array[(Rect, Rect)] = []
  for row = 0; row < 3; row = row + 1 {
    for col = 0; col < 3; col = col + 1 {
      let sw = sx[col + 1] - sx[col]
      let sh = sy[row + 1] - sy[row]
      let dw = dx[col + 1] - dx[col]
      let dh = dy[row + 1] - dy[row]
      if sw > (0.0 : Float) &&
        sh > (0.0 : Float) &&
        dw > (0.0 : Float) &&
        dh > (0.0 : Float) {
        quads.push((
          Rect::new(sx[col], sy[row], sw, sh),
          Rect::new(dx[col], dy[row], dw, dh),
        ))
      }
    }
  }
  self.draw_image_quads(image, quads, paint)
}

///|
// Draw many sub-rects of one image as a single indexed mesh.
pub fn Canvas::draw_atlas(
  self : Canvas,
  image : Image2D,
  entries : Array[(Rect, Rect)],
  paint? : Paint = Paint::new(),
) -> Unit {
  self.draw_image_quads(image, entries, paint)
}

///|
// Draw an indexed triangle mesh. Vertex positions are in local_rect space and
// transformed by the current matrix; `image` (optional) is sampled with the
// per-vertex UVs in [0, 1] and multiplied by the vertex color.
pub fn Canvas::draw_vertices(
  self : Canvas,
  vertices : Array[Vertex2D],
  indices : Array[Int],
  paint? : Paint = Paint::new(),
  image? : Image2D,
) -> Unit {
  if vertices.length() == 0 {
    return
  }
  let mut has = false
  let mut min_x = (0.0 : Float)
  let mut min_y = (0.0 : Float)
  let mut max_x = (0.0 : Float)
  let mut max_y = (0.0 : Float)
  for v in vertices {
    let p = self.cur_transform.map_point({ x: v.x, y: v.y })
    if !has {
      has = true
      min_x = p.x
      max_x = p.x
      min_y = p.y
      max_y = p.y
    } else {
      if p.x < min_x {
        min_x = p.x
      }
      if p.x > max_x {
        max_x = p.x
      }
      if p.y < min_y {
        min_y = p.y
      }
      if p.y > max_y {
        max_y = p.y
      }
    }
  }
  if !has {
    return
  }
  let bounds = Rect::from_ltrb(min_x, min_y, max_x, max_y)
  let (p, layered) = self.begin_filtered(bounds, paint)
  self.emit(DrawOp::DrawVertices(vertices, indices, p, image), bounds)
  self.end_filtered(layered)
}

///|
pub fn Canvas::draw_paragraph(
  self : Canvas,
  paragraph : Paragraph,
  pos : Point,
) -> Unit {
  // Layout before measuring: the recorded bounds feed the R-Tree and the pass
  // coverage, so they must not be zero just because the caller deferred layout.
  // The renderer would otherwise lay the paragraph out at the same width.
  if !paragraph.laid_out {
    paragraph.layout((1.0e9 : Float))
  }
  let bounds = Rect::new(pos.x, pos.y, paragraph.width(), paragraph.height())
  self.emit(DrawOp::DrawParagraph(paragraph, pos), bounds)
}

///|
///|
pub fn Canvas::draw_text_on_path(
  self : Canvas,
  paragraph : Paragraph,
  path : Path,
  paint : Paint,
  offset? : Float = (0.0 : Float),
) -> Unit {
  if !paragraph.laid_out {
    paragraph.layout((1.0e9 : Float))
  }
  self.emit(
    DrawOp::DrawTextOnPath(paragraph, path, paint, offset),
    path.bounds().inflate(paragraph.height() + paragraph.width()),
  )
}

///|
pub fn Canvas::draw_display_list(self : Canvas, dl : DisplayList) -> Unit {
  if dl.op_count() == 0 {
    return
  }
  let bounds = dl.bounds()
  self.emit(DrawOp::DrawDisplayList(dl), bounds)
}

///|
pub fn Canvas::finish(self : Canvas) -> DisplayList {
  self.builder.finish(self.bounds)
}
