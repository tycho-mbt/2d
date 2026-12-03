// DisplayList immutable draw op stream (inspired by Flutter DisplayList / SkPicture).
//
// Storage is a compact SoA layout instead of an array of enum values: one byte
// per opcode followed by 32-bit payload words that index into side tables
// (floats / paints / paths / images / paragraphs / sub-lists). Ops that carry a
// device-space rectangle are additionally indexed by a static R-Tree (STR bulk
// load) once the list grows past 64 ops, so a damage rect can ask for the small
// set of ops that actually touch it instead of scanning the whole stream.
//
// `Canvas` remains the only producer; `DisplayList` is immutable and the public
// surface (`bounds`, `op_count`, `needs_offscreen`) is unchanged.

///|
#derive(Eq, Debug)
pub(all) enum ClipOp {
  Intersect
  Difference
}

///|
#derive(Eq, Debug)
pub(all) struct Vertex2D {
  x : Float
  y : Float
  u : Float
  v : Float
  color : Color
}

///|
pub fn Vertex2D::new(
  x : Float,
  y : Float,
  u? : Float = (0.0 : Float),
  v? : Float = (0.0 : Float),
  color? : Color = Color::white(),
) -> Vertex2D {
  { x, y, u, v, color }
}

///|
pub(all) enum DrawOp {
  Clear(Color)
  Save
  Restore
  SaveLayer(Rect?, Paint)
  SaveBackdropLayer(Rect, ImageFilter)
  Concat(Matrix3)
  ClipRect(Rect, ClipOp)
  ClipRRect(RRect, ClipOp)
  ClipPath(Path, ClipOp)
  DrawRect(Rect, Paint)
  DrawRRect(RRect, Paint)
  DrawCircle(Point, Float, Paint)
  DrawLine(Point, Point, Paint)
  DrawRRectShadow(RRect, Float, Float, Float, Float, Color)
  DrawPath(Path, Paint)
  DrawImage(Image2D, Rect, Rect, Paint)
  DrawVertices(Array[Vertex2D], Array[Int], Paint, Image2D?)
  DrawParagraph(Paragraph, Point)
  DrawTextOnPath(Paragraph, Path, Paint, Float)
  DrawDisplayList(DisplayList)
}

///|
/// Compact opcode written as the first byte of each stream record.
/// `opcode_byte` fixes the wire value; the numeric order is part of the format.
pub(all) enum OpCode {
  Clear
  Save
  Restore
  SaveLayer
  SaveBackdropLayer
  Concat
  ClipRect
  ClipRRect
  ClipPath
  DrawRect
  DrawRRect
  DrawCircle
  DrawLine
  DrawRRectShadow
  DrawPath
  DrawImage
  DrawVertices
  DrawParagraph
  DrawTextOnPath
  DrawDisplayList
}

///|
/// Metadata summarising a display list, so the pass builder can decide what to
/// do without decoding every op.
pub(all) struct DisplayListMeta {
  mut op_count : Int
  mut has_save_layer : Bool
  mut has_backdrop_filter : Bool
  mut has_complex_clip : Bool
  mut has_non_src_over_blend : Bool
  mut can_apply_group_opacity : Bool
  mut has_path : Bool
  mut has_clip_rrect : Bool
  mut has_difference_clip : Bool
  mut has_clear : Bool
}

///|
/// Static R-Tree node. Leaves point into `rtree_items` (op indices), inner nodes
/// point at a contiguous range of other nodes.
priv struct RTreeNode {
  bounds : Rect
  first_child : Int
  child_count : Int
  is_leaf : Bool
}

///|
pub struct DisplayList {
  priv op_stream : Bytes
  priv floats : FixedArray[Float]
  priv paints : FixedArray[Paint]
  priv paths : FixedArray[Path]
  priv images : FixedArray[Image2D]
  priv paragraphs : FixedArray[Paragraph]
  priv sub_lists : FixedArray[DisplayList]
  priv filters : FixedArray[ImageFilter]
  priv vert_tables : FixedArray[Array[Vertex2D]]
  priv index_tables : FixedArray[Array[Int]]
  priv op_offsets : FixedArray[Int]
  priv op_bounds : FixedArray[Rect]
  priv rtree : FixedArray[RTreeNode]
  priv rtree_items : FixedArray[Int]
  priv meta : DisplayListMeta
  priv id : Int
  bounds : Rect
}

///|
// Op monotonic ids, used by the renderer to key cached pass graphs.
let g_next_display_list_id : Ref[Int] = Ref(1)

///|
fn alloc_display_list_id() -> Int {
  let id = g_next_display_list_id.val
  g_next_display_list_id.val = id + 1
  id
}

///|
fn imin(a : Int, b : Int) -> Int {
  if a < b {
    a
  } else {
    b
  }
}

///|
// Conservative "covers the whole target" rectangle used for ops with no finite
// geometry (`Clear`) so a damage query never misses them.
fn unbounded_rect() -> Rect {
  Rect::from_ltrb((-1.0e9 : Float), (-1.0e9 : Float), (1.0e9 : Float), (1.0e9 : Float))
}

// --------------------------------------------------------------------------- //
// Encoding primitives
// --------------------------------------------------------------------------- //

///|
fn opcode_byte(c : OpCode) -> Int {
  match c {
    OpCode::Clear => 0
    OpCode::Save => 1
    OpCode::Restore => 2
    OpCode::SaveLayer => 3
    OpCode::SaveBackdropLayer => 4
    OpCode::Concat => 5
    OpCode::ClipRect => 6
    OpCode::ClipRRect => 7
    OpCode::ClipPath => 8
    OpCode::DrawRect => 9
    OpCode::DrawRRect => 10
    OpCode::DrawCircle => 11
    OpCode::DrawLine => 12
    OpCode::DrawRRectShadow => 13
    OpCode::DrawPath => 14
    OpCode::DrawImage => 15
    OpCode::DrawVertices => 16
    OpCode::DrawParagraph => 17
    OpCode::DrawTextOnPath => 18
    OpCode::DrawDisplayList => 19
  }
}

///|
fn opcode_name(c : OpCode) -> String {
  match c {
    OpCode::Clear => "Clear"
    OpCode::Save => "Save"
    OpCode::Restore => "Restore"
    OpCode::SaveLayer => "SaveLayer"
    OpCode::SaveBackdropLayer => "SaveBackdropLayer"
    OpCode::Concat => "Concat"
    OpCode::ClipRect => "ClipRect"
    OpCode::ClipRRect => "ClipRRect"
    OpCode::ClipPath => "ClipPath"
    OpCode::DrawRect => "DrawRect"
    OpCode::DrawRRect => "DrawRRect"
    OpCode::DrawCircle => "DrawCircle"
    OpCode::DrawLine => "DrawLine"
    OpCode::DrawRRectShadow => "DrawRRectShadow"
    OpCode::DrawPath => "DrawPath"
    OpCode::DrawImage => "DrawImage"
    OpCode::DrawVertices => "DrawVertices"
    OpCode::DrawParagraph => "DrawParagraph"
    OpCode::DrawTextOnPath => "DrawTextOnPath"
    OpCode::DrawDisplayList => "DrawDisplayList"
  }
}

///|
fn write_u32(buf : Array[Byte], v : Int) -> Unit {
  buf.push((v & 0xFF).to_byte())
  buf.push(((v >> 8) & 0xFF).to_byte())
  buf.push(((v >> 16) & 0xFF).to_byte())
  buf.push(((v >> 24) & 0xFF).to_byte())
}

///|
fn read_u32(buf : Bytes, off : Int) -> Int {
  buf[off].to_int() |
  (buf[off + 1].to_int() << 8) |
  (buf[off + 2].to_int() << 16) |
  (buf[off + 3].to_int() << 24)
}

// --------------------------------------------------------------------------- //
// Builder (encoder)
// --------------------------------------------------------------------------- //

///|
/// Incremental encoder used by `Canvas`. Side tables are append-only and paths /
/// images are de-duplicated by their stable renderer ids.
pub struct DisplayListBuilder {
  priv stream : Array[Byte]
  priv floats : Array[Float]
  priv paints : Array[Paint]
  priv paths : Array[Path]
  priv images : Array[Image2D]
  priv paragraphs : Array[Paragraph]
  priv sub_lists : Array[DisplayList]
  priv filters : Array[ImageFilter]
  priv vert_tables : Array[Array[Vertex2D]]
  priv index_tables : Array[Array[Int]]
  priv op_offsets : Array[Int]
  priv op_bounds : Array[Rect]
  priv path_slots : Map[UInt64, Int]
  priv image_slots : Map[Int, Int]
  priv meta : DisplayListMeta
}

///|
pub fn DisplayListBuilder::new() -> DisplayListBuilder {
  {
    stream: [],
    floats: [],
    paints: [],
    paths: [],
    images: [],
    paragraphs: [],
    sub_lists: [],
    filters: [],
    vert_tables: [],
    index_tables: [],
    op_offsets: [],
    op_bounds: [],
    path_slots: Map([]),
    image_slots: Map([]),
    meta: {
      op_count: 0,
      has_save_layer: false,
      has_backdrop_filter: false,
      has_complex_clip: false,
      has_non_src_over_blend: false,
      can_apply_group_opacity: true,
      has_path: false,
      has_clip_rrect: false,
      has_difference_clip: false,
      has_clear: false,
    },
  }
}

///|
pub fn DisplayListBuilder::op_count(self : DisplayListBuilder) -> Int {
  self.op_offsets.length()
}

///|
fn DisplayListBuilder::add_floats(self : DisplayListBuilder, values : Array[Float]) -> Int {
  let off = self.floats.length()
  for v in values {
    self.floats.push(v)
  }
  off
}

///|
fn DisplayListBuilder::add_rect(self : DisplayListBuilder, r : Rect) -> Int {
  self.add_floats([r.x, r.y, r.width, r.height])
}

///|
fn DisplayListBuilder::add_rrect(self : DisplayListBuilder, rr : RRect) -> Int {
  self.add_floats([
    rr.rect.x, rr.rect.y, rr.rect.width, rr.rect.height,
    rr.tl, rr.tl_y, rr.tr, rr.tr_y, rr.br, rr.br_y, rr.bl, rr.bl_y,
  ])
}

///|
fn DisplayListBuilder::add_color(self : DisplayListBuilder, c : Color) -> Int {
  self.add_floats([c.r, c.g, c.b, c.a])
}

///|
fn DisplayListBuilder::add_paint(self : DisplayListBuilder, p : Paint) -> Int {
  let idx = self.paints.length()
  self.paints.push(p)
  if p.blend_mode != BlendMode2D::SrcOver {
    self.meta.has_non_src_over_blend = true
  }
  idx
}

///|
fn DisplayListBuilder::add_path(self : DisplayListBuilder, p : Path) -> Int {
  match self.path_slots.get(p.id()) {
    Some(slot) => slot
    None => {
      let slot = self.paths.length()
      self.paths.push(p)
      self.path_slots[p.id()] = slot
      slot
    }
  }
}

///|
fn DisplayListBuilder::add_image(self : DisplayListBuilder, img : Image2D) -> Int {
  match self.image_slots.get(img.id()) {
    Some(slot) => slot
    None => {
      let slot = self.images.length()
      self.images.push(img)
      self.image_slots[img.id()] = slot
      slot
    }
  }
}

///|
fn DisplayListBuilder::add_paragraph(self : DisplayListBuilder, p : Paragraph) -> Int {
  let slot = self.paragraphs.length()
  self.paragraphs.push(p)
  slot
}

///|
fn DisplayListBuilder::add_filter(self : DisplayListBuilder, f : ImageFilter) -> Int {
  let slot = self.filters.length()
  self.filters.push(f)
  slot
}

///|
fn DisplayListBuilder::add_sub_list(self : DisplayListBuilder, dl : DisplayList) -> Int {
  let slot = self.sub_lists.length()
  self.sub_lists.push(dl)
  // A nested list is replayed inline, so its capabilities are ours too.
  let sub = dl.meta()
  if sub.has_save_layer {
    self.meta.has_save_layer = true
  }
  if sub.has_backdrop_filter {
    self.meta.has_backdrop_filter = true
  }
  if sub.has_path {
    self.meta.has_path = true
  }
  if sub.has_clip_rrect {
    self.meta.has_clip_rrect = true
  }
  if sub.has_complex_clip {
    self.meta.has_complex_clip = true
  }
  if sub.has_difference_clip {
    self.meta.has_difference_clip = true
  }
  slot
}

///|
/// Append one op. `device_bounds` is the conservative device-space extent used
/// by the R-Tree; pass an empty rect for pure state ops.
pub fn DisplayListBuilder::push(
  self : DisplayListBuilder,
  op : DrawOp,
  device_bounds : Rect,
) -> Unit {
  self.op_offsets.push(self.stream.length())
  self.op_bounds.push(device_bounds)
  self.meta.op_count = self.meta.op_count + 1
  let code = match op {
    DrawOp::Clear(_) => OpCode::Clear
    DrawOp::Save => OpCode::Save
    DrawOp::Restore => OpCode::Restore
    DrawOp::SaveLayer(_, _) => OpCode::SaveLayer
    DrawOp::SaveBackdropLayer(_, _) => OpCode::SaveBackdropLayer
    DrawOp::Concat(_) => OpCode::Concat
    DrawOp::ClipRect(_, _) => OpCode::ClipRect
    DrawOp::ClipRRect(_, _) => OpCode::ClipRRect
    DrawOp::ClipPath(_, _) => OpCode::ClipPath
    DrawOp::DrawRect(_, _) => OpCode::DrawRect
    DrawOp::DrawRRect(_, _) => OpCode::DrawRRect
    DrawOp::DrawCircle(_, _, _) => OpCode::DrawCircle
    DrawOp::DrawLine(_, _, _) => OpCode::DrawLine
    DrawOp::DrawRRectShadow(_, _, _, _, _, _) => OpCode::DrawRRectShadow
    DrawOp::DrawPath(_, _) => OpCode::DrawPath
    DrawOp::DrawImage(_, _, _, _) => OpCode::DrawImage
    DrawOp::DrawVertices(_, _, _, _) => OpCode::DrawVertices
    DrawOp::DrawParagraph(_, _) => OpCode::DrawParagraph
    DrawOp::DrawTextOnPath(_, _, _, _) => OpCode::DrawTextOnPath
    DrawOp::DrawDisplayList(_) => OpCode::DrawDisplayList
  }
  self.stream.push(opcode_byte(code).to_byte())
  match op {
    DrawOp::Clear(c) => {
      write_u32(self.stream, self.add_color(c))
      self.meta.has_clear = true
    }
    DrawOp::Save => ()
    DrawOp::Restore => ()
    DrawOp::SaveLayer(bounds, paint) => {
      write_u32(self.stream, match bounds {
        Some(_) => 1
        None => 0
      })
      write_u32(self.stream, match bounds {
        Some(b) => self.add_rect(b)
        None => 0
      })
      write_u32(self.stream, self.add_paint(paint))
      self.meta.has_save_layer = true
    }
    DrawOp::SaveBackdropLayer(bounds, filter) => {
      write_u32(self.stream, self.add_rect(bounds))
      write_u32(self.stream, self.add_filter(filter))
      self.meta.has_backdrop_filter = true
    }
    DrawOp::Concat(m) => {
      write_u32(self.stream, self.add_floats([m.a, m.b, m.c, m.d, m.tx, m.ty]))
    }
    DrawOp::ClipRect(r, op) => {
      write_u32(self.stream, self.add_rect(r))
      write_u32(self.stream, if op == ClipOp::Intersect { 0 } else { 1 })
      // A plain rect clip is folded into the hardware scissor / per-instance
      // clip rect, so only `Difference` forces the offscreen path.
      if op == ClipOp::Difference {
        self.meta.has_difference_clip = true
      }
    }
    DrawOp::ClipRRect(rr, op) => {
      write_u32(self.stream, self.add_rrect(rr))
      write_u32(self.stream, if op == ClipOp::Intersect { 0 } else { 1 })
      self.meta.has_clip_rrect = true
      if op == ClipOp::Difference {
        self.meta.has_difference_clip = true
      }
    }
    DrawOp::ClipPath(p, op) => {
      write_u32(self.stream, self.add_path(p))
      write_u32(self.stream, if op == ClipOp::Intersect { 0 } else { 1 })
      self.meta.has_complex_clip = true
      if op == ClipOp::Difference {
        self.meta.has_difference_clip = true
      }
    }
    DrawOp::DrawRect(r, paint) => {
      write_u32(self.stream, self.add_rect(r))
      write_u32(self.stream, self.add_paint(paint))
    }
    DrawOp::DrawRRect(rr, paint) => {
      write_u32(self.stream, self.add_rrect(rr))
      write_u32(self.stream, self.add_paint(paint))
    }
    DrawOp::DrawCircle(center, radius, paint) => {
      write_u32(self.stream, self.add_floats([center.x, center.y, radius]))
      write_u32(self.stream, self.add_paint(paint))
    }
    DrawOp::DrawLine(p0, p1, paint) => {
      write_u32(self.stream, self.add_floats([p0.x, p0.y, p1.x, p1.y]))
      write_u32(self.stream, self.add_paint(paint))
    }
    DrawOp::DrawRRectShadow(rr, dx, dy, blur, spread, col) => {
      write_u32(
        self.stream,
        self.add_floats([
          rr.rect.x, rr.rect.y, rr.rect.width, rr.rect.height,
          rr.tl, rr.tl_y, rr.tr, rr.tr_y, rr.br, rr.br_y, rr.bl, rr.bl_y,
          dx, dy, blur, spread, col.r, col.g, col.b, col.a,
        ]),
      )
    }
    DrawOp::DrawPath(p, paint) => {
      write_u32(self.stream, self.add_path(p))
      write_u32(self.stream, self.add_paint(paint))
      self.meta.has_path = true
    }
    DrawOp::DrawImage(img, src, dst, paint) => {
      write_u32(self.stream, self.add_image(img))
      write_u32(
        self.stream,
        self.add_floats([src.x, src.y, src.width, src.height, dst.x, dst.y, dst.width, dst.height]),
      )
      write_u32(self.stream, self.add_paint(paint))
    }
    DrawOp::DrawVertices(verts, indices, paint, image) => {
      let vslot = self.vert_tables.length()
      self.vert_tables.push(verts)
      let islot = self.index_tables.length()
      self.index_tables.push(indices)
      write_u32(self.stream, vslot)
      write_u32(self.stream, islot)
      write_u32(self.stream, self.add_paint(paint))
      write_u32(self.stream, match image {
        Some(img) => self.add_image(img)
        None => -1
      })
    }
    DrawOp::DrawParagraph(para, pos) => {
      write_u32(self.stream, self.add_paragraph(para))
      write_u32(self.stream, self.add_floats([pos.x, pos.y]))
    }
    DrawOp::DrawTextOnPath(para, path, paint, offset) => {
      write_u32(self.stream, self.add_paragraph(para))
      write_u32(self.stream, self.add_path(path))
      write_u32(self.stream, self.add_paint(paint))
      write_u32(self.stream, self.add_floats([offset]))
    }
    DrawOp::DrawDisplayList(sub) => write_u32(self.stream, self.add_sub_list(sub))
  }
}

///|
/// Freeze the recorded stream into an immutable `DisplayList`.
pub fn DisplayListBuilder::finish(
  self : DisplayListBuilder,
  bounds : Rect,
) -> DisplayList {
  let n = self.op_offsets.length()
  let op_bounds = FixedArray::from_array(self.op_bounds[:])
  let (rtree, rtree_items) = build_static_rtree(op_bounds)
  let draw_bounds : Array[Rect] = []
  for i = 0; i < n; i = i + 1 {
    let b = op_bounds[i]
    if !b.is_empty() {
      draw_bounds.push(b)
    }
  }
  let meta = {
    ..self.meta,
    can_apply_group_opacity: rects_pairwise_disjoint(draw_bounds),
  }
  {
    op_stream: Bytes::from_array(self.stream[:]),
    floats: FixedArray::from_array(self.floats[:]),
    paints: FixedArray::from_array(self.paints[:]),
    paths: FixedArray::from_array(self.paths[:]),
    images: FixedArray::from_array(self.images[:]),
    paragraphs: FixedArray::from_array(self.paragraphs[:]),
    sub_lists: FixedArray::from_array(self.sub_lists[:]),
    filters: FixedArray::from_array(self.filters[:]),
    vert_tables: FixedArray::from_array(self.vert_tables[:]),
    index_tables: FixedArray::from_array(self.index_tables[:]),
    op_offsets: FixedArray::from_array(self.op_offsets[:]),
    op_bounds,
    rtree,
    rtree_items,
    meta,
    id: alloc_display_list_id(),
    bounds,
  }
}

// --------------------------------------------------------------------------- //
// Decoding
// --------------------------------------------------------------------------- //

///|
fn DisplayList::rect_at(self : DisplayList, off : Int) -> Rect {
  Rect::new(self.floats[off], self.floats[off + 1], self.floats[off + 2], self.floats[off + 3])
}

///|
fn DisplayList::rrect_at(self : DisplayList, off : Int) -> RRect {
  {
    rect: self.rect_at(off),
    tl: self.floats[off + 4],
    tl_y: self.floats[off + 5],
    tr: self.floats[off + 6],
    tr_y: self.floats[off + 7],
    br: self.floats[off + 8],
    br_y: self.floats[off + 9],
    bl: self.floats[off + 10],
    bl_y: self.floats[off + 11],
  }
}

///|
fn DisplayList::color_at(self : DisplayList, off : Int) -> Color {
  Color::rgba(
    self.floats[off],
    self.floats[off + 1],
    self.floats[off + 2],
    self.floats[off + 3],
  )
}

///|
/// Decode op `index`. State ops carry no geometry; draw ops rebuild the payload
/// from the side tables by reference (paths, images and paragraphs are shared).
pub fn DisplayList::op_at(self : DisplayList, index : Int) -> DrawOp {
  let off = self.op_offsets[index]
  let p = off + 1
  let tag = self.op_stream[off].to_int()
  if tag == 0 {
    return DrawOp::Clear(self.color_at(read_u32(self.op_stream, p)))
  } else if tag == 1 {
    return DrawOp::Save
  } else if tag == 2 {
    return DrawOp::Restore
  } else if tag == 3 {
    let flags = read_u32(self.op_stream, p)
    let foff = read_u32(self.op_stream, p + 4)
    let paint = self.paints[read_u32(self.op_stream, p + 8)]
    let bounds = if flags == 1 { Some(self.rect_at(foff)) } else { None }
    return DrawOp::SaveLayer(bounds, paint)
  } else if tag == 4 {
    let bounds = self.rect_at(read_u32(self.op_stream, p))
    let filter = self.filters[read_u32(self.op_stream, p + 4)]
    return DrawOp::SaveBackdropLayer(bounds, filter)
  } else if tag == 5 {
    let o = read_u32(self.op_stream, p)
    return DrawOp::Concat({
      a: self.floats[o],
      b: self.floats[o + 1],
      c: self.floats[o + 2],
      d: self.floats[o + 3],
      tx: self.floats[o + 4],
      ty: self.floats[o + 5],
      p0: (0.0 : Float),
      p1: (0.0 : Float),
      p2: (1.0 : Float),
    })
  } else if tag == 6 {
    let rect = self.rect_at(read_u32(self.op_stream, p))
    let op = if read_u32(self.op_stream, p + 4) == 0 {
      ClipOp::Intersect
    } else {
      ClipOp::Difference
    }
    return DrawOp::ClipRect(rect, op)
  } else if tag == 7 {
    let rr = self.rrect_at(read_u32(self.op_stream, p))
    let op = if read_u32(self.op_stream, p + 4) == 0 {
      ClipOp::Intersect
    } else {
      ClipOp::Difference
    }
    return DrawOp::ClipRRect(rr, op)
  } else if tag == 8 {
    let path = self.paths[read_u32(self.op_stream, p)]
    let op = if read_u32(self.op_stream, p + 4) == 0 {
      ClipOp::Intersect
    } else {
      ClipOp::Difference
    }
    return DrawOp::ClipPath(path, op)
  } else if tag == 9 {
    let rect = self.rect_at(read_u32(self.op_stream, p))
    return DrawOp::DrawRect(rect, self.paints[read_u32(self.op_stream, p + 4)])
  } else if tag == 10 {
    let rr = self.rrect_at(read_u32(self.op_stream, p))
    return DrawOp::DrawRRect(rr, self.paints[read_u32(self.op_stream, p + 4)])
  } else if tag == 11 {
    let o = read_u32(self.op_stream, p)
    return DrawOp::DrawCircle(
      Point::new(self.floats[o], self.floats[o + 1]),
      self.floats[o + 2],
      self.paints[read_u32(self.op_stream, p + 4)],
    )
  } else if tag == 12 {
    let o = read_u32(self.op_stream, p)
    return DrawOp::DrawLine(
      Point::new(self.floats[o], self.floats[o + 1]),
      Point::new(self.floats[o + 2], self.floats[o + 3]),
      self.paints[read_u32(self.op_stream, p + 4)],
    )
  } else if tag == 13 {
    let o = read_u32(self.op_stream, p)
    return DrawOp::DrawRRectShadow(
      self.rrect_at(o),
      self.floats[o + 12],
      self.floats[o + 13],
      self.floats[o + 14],
      self.floats[o + 15],
      Color::rgba(
        self.floats[o + 16],
        self.floats[o + 17],
        self.floats[o + 18],
        self.floats[o + 19],
      ),
    )
  } else if tag == 14 {
    return DrawOp::DrawPath(
      self.paths[read_u32(self.op_stream, p)],
      self.paints[read_u32(self.op_stream, p + 4)],
    )
  } else if tag == 15 {
    let img = self.images[read_u32(self.op_stream, p)]
    let o = read_u32(self.op_stream, p + 4)
    let src = self.rect_at(o)
    let dst = self.rect_at(o + 4)
    return DrawOp::DrawImage(img, src, dst, self.paints[read_u32(self.op_stream, p + 8)])
  } else if tag == 16 {
    let verts = self.vert_tables[read_u32(self.op_stream, p)]
    let indices = self.index_tables[read_u32(self.op_stream, p + 4)]
    let paint = self.paints[read_u32(self.op_stream, p + 8)]
    let islot = read_u32(self.op_stream, p + 12)
    let image = if islot < 0 { None } else { Some(self.images[islot]) }
    return DrawOp::DrawVertices(verts, indices, paint, image)
  } else if tag == 17 {
    let para = self.paragraphs[read_u32(self.op_stream, p)]
    let o = read_u32(self.op_stream, p + 4)
    return DrawOp::DrawParagraph(para, Point::new(self.floats[o], self.floats[o + 1]))
  } else if tag == 18 {
    let para = self.paragraphs[read_u32(self.op_stream, p)]
    let path = self.paths[read_u32(self.op_stream, p + 4)]
    let paint = self.paints[read_u32(self.op_stream, p + 8)]
    let o = read_u32(self.op_stream, p + 12)
    return DrawOp::DrawTextOnPath(para, path, paint, self.floats[o])
  } else {
    return DrawOp::DrawDisplayList(self.sub_lists[read_u32(self.op_stream, p)])
  }
}

///|
/// Opcode of op `index`, without materialising the payload.
pub fn DisplayList::op_code_at(self : DisplayList, index : Int) -> OpCode {
  match self.op_stream[self.op_offsets[index]].to_int() {
    0 => OpCode::Clear
    1 => OpCode::Save
    2 => OpCode::Restore
    3 => OpCode::SaveLayer
    4 => OpCode::SaveBackdropLayer
    5 => OpCode::Concat
    6 => OpCode::ClipRect
    7 => OpCode::ClipRRect
    8 => OpCode::ClipPath
    9 => OpCode::DrawRect
    10 => OpCode::DrawRRect
    11 => OpCode::DrawCircle
    12 => OpCode::DrawLine
    13 => OpCode::DrawRRectShadow
    14 => OpCode::DrawPath
    15 => OpCode::DrawImage
    16 => OpCode::DrawVertices
    17 => OpCode::DrawParagraph
    18 => OpCode::DrawTextOnPath
    _ => OpCode::DrawDisplayList
  }
}

///|
/// Human-readable opcode name, for tests and debug overlays.
pub fn DisplayList::op_name_at(self : DisplayList, index : Int) -> String {
  opcode_name(self.op_code_at(index))
}

///|
/// Conservative device-space bounds recorded for op `index`.
pub fn DisplayList::op_bounds_at(self : DisplayList, index : Int) -> Rect {
  self.op_bounds[index]
}

///|
pub fn DisplayList::id(self : DisplayList) -> Int {
  self.id
}

///|
/// Size of the encoded op stream in bytes, for memory-footprint tests.
pub fn DisplayList::stream_bytes(self : DisplayList) -> Int {
  self.op_stream.length()
}

///|
pub fn DisplayList::op_count(self : DisplayList) -> Int {
  self.meta.op_count
}

///|
pub fn DisplayList::bounds(self : DisplayList) -> Rect {
  self.bounds
}

///|
pub fn DisplayList::meta(self : DisplayList) -> DisplayListMeta {
  self.meta
}

///|
pub fn DisplayList::sub_list_count(self : DisplayList) -> Int {
  self.sub_lists.length()
}

///|
// True when replaying this display list requires an offscreen color target:
// group/backdrop layers need a texture to composite, and path rendering uses an
// offscreen MSAA target for anti-aliasing plus a source texture for filters.
// Stencil-only clips and Tier-1 primitives can render straight into a swapchain
// pass that carries a depth/stencil attachment.
pub fn DisplayList::needs_offscreen(self : DisplayList) -> Bool {
  self.meta.has_save_layer ||
  self.meta.has_backdrop_filter ||
  self.meta.has_path ||
  self.meta.has_clip_rrect ||
  self.meta.has_complex_clip ||
  self.meta.has_difference_clip
}

// --------------------------------------------------------------------------- //
// Static R-Tree (STR bulk load) + damage queries
// --------------------------------------------------------------------------- //

///|
// True when no two non-empty rectangles share area. Uses a sweep over x with an
// active set, which is O(n log n) for the scatter-gather layouts UI produces.
fn rects_pairwise_disjoint(rects : Array[Rect]) -> Bool {
  let n = rects.length()
  if n <= 1 {
    return true
  }
  if n > 4096 {
    // Too large to prove cheaply; assume overlap (conservative for callers).
    return false
  }
  let order = Array::makei(n, fn(i) { i })
  sort_indices_by(
    order,
    fn(a, b) {
      let ra = rects[a]
      let rb = rects[b]
      if ra.x != rb.x {
        ra.x < rb.x
      } else {
        ra.right() < rb.right()
      }
    },
  )
  let active : Array[Int] = []
  for k = 0; k < n; k = k + 1 {
    let idx = order[k]
    let r = rects[idx]
    if r.is_empty() {
      continue
    }
    // Drop boxes that end before this one starts.
    let mut w = 0
    for a = 0; a < active.length(); a = a + 1 {
      let other = rects[active[a]]
      if other.right() > r.x {
        active[w] = active[a]
        w = w + 1
      }
    }
    while active.length() > w {
      let _ = active.pop()
    }
    for a in active {
      let other = rects[a]
      if other.y < r.bottom() && r.y < other.bottom() {
        return false
      }
    }
    active.push(idx)
  }
  true
}

///|
fn sort_indices_by(order : Array[Int], less : (Int, Int) -> Bool) -> Unit {
  // Bottom-up merge sort: stable, no reliance on a core sort API.
  let n = order.length()
  if n <= 1 {
    return
  }
  let tmp = Array::make(n, 0)
  let mut width = 1
  while width < n {
    let mut i = 0
    while i < n {
      let mid = imin(i + width, n)
      let end = imin(i + 2 * width, n)
      let mut a = i
      let mut b = mid
      let mut k = i
      while a < mid && b < end {
        if less(order[b], order[a]) {
          tmp[k] = order[b]
          b = b + 1
        } else {
          tmp[k] = order[a]
          a = a + 1
        }
        k = k + 1
      }
      while a < mid {
        tmp[k] = order[a]
        a = a + 1
        k = k + 1
      }
      while b < end {
        tmp[k] = order[b]
        b = b + 1
        k = k + 1
      }
      i = end
    }
    for j = 0; j < n; j = j + 1 {
      order[j] = tmp[j]
    }
    width = width * 2
  }
}

///|
// STR bulk load. Leaves hold at most `RTreeLeafCap` entries; the tree is built
// bottom-up so queries never recurse deeper than a handful of levels.
const RTREE_LEAF_CAP : Int = 8

///|
fn build_static_rtree(
  op_bounds : FixedArray[Rect],
) -> (FixedArray[RTreeNode], FixedArray[Int]) {
  let items : Array[Int] = []
  for i = 0; i < op_bounds.length(); i = i + 1 {
    if !op_bounds[i].is_empty() {
      items.push(i)
    }
  }
  if items.length() == 0 {
    return (FixedArray::make(0, { bounds: Rect::zero(), first_child: 0, child_count: 0, is_leaf: true }), FixedArray::make(0, 0))
  }
  let nodes : Array[RTreeNode] = []
  let leaves : Array[Int] = [] // node indices of the current level
  let sorted : Array[Int] = []
  for it in items {
    sorted.push(it)
  }
  sort_indices_by(
    sorted,
    fn(a, b) {
      let ra = op_bounds[a]
      let rb = op_bounds[b]
      let ca = ra.x + ra.width * (0.5 : Float)
      let cb = rb.x + rb.width * (0.5 : Float)
      if ca != cb {
        ca < cb
      } else {
        a < b
      }
    },
  )
  // Vertical slices, then horizontal runs inside each slice (classic STR).
  let slice = RTREE_LEAF_CAP * 8
  let mut start = 0
  while start < sorted.length() {
    let slice_end = imin(start + slice, sorted.length())
    let run : Array[Int] = []
    for j = start; j < slice_end; j = j + 1 {
      run.push(sorted[j])
    }
    sort_indices_by(
      run,
      fn(a, b) {
        let ra = op_bounds[a]
        let rb = op_bounds[b]
        let ca = ra.y + ra.height * (0.5 : Float)
        let cb = rb.y + rb.height * (0.5 : Float)
        if ca != cb {
          ca < cb
        } else {
          a < b
        }
      },
    )
    for j = 0; j < run.length(); j = j + 1 {
      sorted[start + j] = run[j]
    }
    start = slice_end
  }
  let leaf_items : Array[Int] = []
  let mut i = 0
  while i < sorted.length() {
    let end = imin(i + RTREE_LEAF_CAP, sorted.length())
    let first = leaf_items.length()
    let mut b = op_bounds[sorted[i]]
    for j = i; j < end; j = j + 1 {
      leaf_items.push(sorted[j])
      b = b.union(op_bounds[sorted[j]])
    }
    nodes.push({ bounds: b, first_child: first, child_count: end - i, is_leaf: true })
    leaves.push(nodes.length() - 1)
    i = end
  }
  let mut level = leaves
  while level.length() > 1 {
    let parents : Array[Int] = []
    let mut k = 0
    while k < level.length() {
      let end = imin(k + RTREE_LEAF_CAP, level.length())
      let first = level[k]
      let mut b = nodes[level[k]].bounds
      for j = k; j < end; j = j + 1 {
        b = b.union(nodes[level[j]].bounds)
      }
      nodes.push({ bounds: b, first_child: first, child_count: end - k, is_leaf: false })
      parents.push(nodes.length() - 1)
      k = end
    }
    level = parents
  }
  (FixedArray::from_array(nodes[:]), FixedArray::from_array(leaf_items[:]))
}

///|
// Collect op indices whose recorded bounds intersect `rect`. Falls back to a
// linear scan for small lists (no tree) so recall is always 100%.
pub fn DisplayList::query_damage(self : DisplayList, rect : Rect) -> Array[Int] {
  let out : Array[Int] = []
  if rect.is_empty() {
    return out
  }
  if self.rtree.length() == 0 {
    for i = 0; i < self.op_bounds.length(); i = i + 1 {
      let b = self.op_bounds[i]
      if !b.is_empty() && !b.intersect(rect).is_empty() {
        out.push(i)
      }
    }
    return out
  }
  let stack : Array[Int] = [self.rtree.length() - 1]
  while stack.length() > 0 {
    let ni = stack.pop().unwrap()
    let node = self.rtree[ni]
    if node.bounds.intersect(rect).is_empty() {
      continue
    }
    if node.is_leaf {
      for k = 0; k < node.child_count; k = k + 1 {
        let op = self.rtree_items[node.first_child + k]
        if !self.op_bounds[op].intersect(rect).is_empty() {
          out.push(op)
        }
      }
    } else {
      for k = 0; k < node.child_count; k = k + 1 {
        stack.push(node.first_child + k)
      }
    }
  }
  out
}

///|
/// Number of nodes in the static R-Tree (0 when the list is too small).
pub fn DisplayList::rtree_node_count(self : DisplayList) -> Int {
  self.rtree.length()
}
