// Compact DisplayList: encoder/decoder round-trip, R-Tree damage recall, and
// storage-footprint checks for the flat op stream.

///|
fn wb_bytes_equal(a : Bytes, b : Bytes) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i = 0; i < a.length(); i = i + 1 {
    if a[i] != b[i] {
      return false
    }
  }
  true
}

///|
fn wb_record_everything() -> Canvas {
  let c = Canvas::new()
  let red = Color::rgba((1.0 : Float), (0.0 : Float), (0.0 : Float), (1.0 : Float))
  let paint = Paint::fill(red)
  let img = Image2D::from_bytes(2, 2, Bytes::make(16, (255 : Byte)))
  c.clear(red)
  let _ = c.save()
  c.translate((3.0 : Float), (4.0 : Float))
  c.rotate((0.5 : Float))
  c.clip_rect(Rect::new((1.0 : Float), (2.0 : Float), (30.0 : Float), (40.0 : Float)))
  c.clip_rrect(RRect::uniform(Rect::new((1.0 : Float), (2.0 : Float), (20.0 : Float), (10.0 : Float)), (3.0 : Float)))
  let clip_path = PathBuilder::new().add_circle((5.0 : Float), (5.0 : Float), (4.0 : Float)).build()
  c.clip_path(clip_path, op=ClipOp::Difference)
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (12.0 : Float), (8.0 : Float)), paint)
  c.draw_rrect(RRect::per_corner_xy(
    Rect::new((0.0 : Float), (0.0 : Float), (12.0 : Float), (8.0 : Float)),
    (2.0 : Float), (3.0 : Float), (2.0 : Float), (3.0 : Float),
    (2.0 : Float), (3.0 : Float), (2.0 : Float), (3.0 : Float),
  ), paint)
  c.draw_circle(Point::new((6.0 : Float), (6.0 : Float)), (5.0 : Float), paint)
  c.draw_line(Point::new((0.0 : Float), (0.0 : Float)), Point::new((9.0 : Float), (9.0 : Float)), paint)
  c.draw_rrect_shadow(
    RRect::uniform(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), (2.0 : Float)),
    BoxShadow::new(red, dx=(1.0 : Float), dy=(2.0 : Float), blur=(3.0 : Float), spread=(1.0 : Float)),
  )
  let p = PathBuilder::new().add_circle((8.0 : Float), (8.0 : Float), (6.0 : Float)).build()
  c.draw_path(p, Paint::stroke(red, (2.0 : Float)))
  c.draw_image_rect(
    img,
    Rect::new((0.0 : Float), (0.0 : Float), (2.0 : Float), (2.0 : Float)),
    Rect::new((0.0 : Float), (0.0 : Float), (4.0 : Float), (4.0 : Float)),
    paint~,
  )
  c.draw_vertices(
    [
      Vertex2D::new((0.0 : Float), (0.0 : Float), u=(0.0 : Float), v=(0.0 : Float)),
      Vertex2D::new((4.0 : Float), (0.0 : Float), u=(1.0 : Float), v=(0.0 : Float)),
      Vertex2D::new((0.0 : Float), (4.0 : Float), u=(0.0 : Float), v=(1.0 : Float)),
    ],
    [0, 1, 2],
    paint~,
    image=img,
  )
  let para = ParagraphBuilder::new()
    .add_text("ab", style=TextStyle::new(font_size=(8.0 : Float)))
    .build()
  c.draw_paragraph(para, Point::new((1.0 : Float), (1.0 : Float)))
  c.draw_text_on_path(para, p, paint, offset=(2.0 : Float))
  let inner = Canvas::new()
  inner.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (3.0 : Float), (3.0 : Float)), paint)
  c.draw_display_list(inner.finish())
  let _ = c.save_backdrop_layer(
    Rect::new((0.0 : Float), (0.0 : Float), (20.0 : Float), (20.0 : Float)),
    ImageFilter::Blur((2.0 : Float), (2.0 : Float), TileMode::Clamp, None),
  )
  c.restore()
  let _ = c.save_layer(
    bounds=Rect::new((0.0 : Float), (0.0 : Float), (8.0 : Float), (8.0 : Float)),
    paint=Paint::new(color=Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), (0.5 : Float))),
  )
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (8.0 : Float), (8.0 : Float)), paint)
  c.restore()
  c.restore()
  c
}

///|
test "display list compact stream round-trips through decode and re-encode" {
  let dl = wb_record_everything().finish()
  assert_eq(dl.op_count(), 24)
  // Every op decodes to the same opcode it was encoded with.
  let names : Array[String] = []
  for i = 0; i < dl.op_count(); i = i + 1 {
    names.push(dl.op_name_at(i))
  }
  assert_eq(names[0], "Clear")
  assert_eq(names[1], "Save")
  assert_eq(names[20], "SaveLayer")
  // Re-encode the decoded stream: the byte stream must be identical.
  let rebuilder = DisplayListBuilder::new()
  for i = 0; i < dl.op_count(); i = i + 1 {
    rebuilder.push(dl.op_at(i), dl.op_bounds_at(i))
  }
  let dl2 = rebuilder.finish(dl.bounds())
  assert_eq(dl2.op_count(), dl.op_count())
  assert_true(wb_bytes_equal(dl.op_stream, dl2.op_stream))
  assert_eq(dl.stream_bytes(), dl2.stream_bytes())
  assert_eq(dl.bounds(), dl2.bounds())
}

///|
test "display list decodes payloads faithfully" {
  let dl = wb_record_everything().finish()
  match dl.op_at(7) {
    DrawOp::DrawRect(r, paint) => {
      assert_eq(r, Rect::new((0.0 : Float), (0.0 : Float), (12.0 : Float), (8.0 : Float)))
      assert_eq(paint.color.r, (1.0 : Float))
      assert_eq(paint.color.a, (1.0 : Float))
    }
    _ => fail("op 7 should be DrawRect")
  }
  match dl.op_at(8) {
    DrawOp::DrawRRect(rr, _) => {
      assert_eq(rr.tl, (2.0 : Float))
      assert_eq(rr.tl_y, (3.0 : Float))
      assert_eq(rr.br_y, (3.0 : Float))
    }
    _ => fail("op 8 should be DrawRRect")
  }
  match dl.op_at(9) {
    DrawOp::DrawCircle(center, radius, _) => {
      assert_eq(center.x, (6.0 : Float))
      assert_eq(radius, (5.0 : Float))
    }
    _ => fail("op 9 should be DrawCircle")
  }
  match dl.op_at(11) {
    DrawOp::DrawRRectShadow(_, dx, dy, blur, spread, _) => {
      assert_eq(dx, (1.0 : Float))
      assert_eq(dy, (2.0 : Float))
      assert_eq(blur, (3.0 : Float))
      assert_eq(spread, (1.0 : Float))
    }
    _ => fail("op 11 should be DrawRRectShadow")
  }
  match dl.op_at(13) {
    DrawOp::DrawImage(_, src, dst, _) => {
      assert_eq(src.width, (2.0 : Float))
      assert_eq(dst.width, (4.0 : Float))
    }
    _ => fail("op 13 should be DrawImage")
  }
  match dl.op_at(14) {
    DrawOp::DrawVertices(verts, idx, _, image) => {
      assert_eq(verts.length(), 3)
      assert_eq(idx.length(), 3)
      assert_true(image is Some(_))
    }
    _ => fail("op 14 should be DrawVertices")
  }
  match dl.op_at(17) {
    DrawOp::DrawDisplayList(sub) => assert_eq(sub.op_count(), 1)
    _ => fail("op 17 should be DrawDisplayList")
  }
  match dl.op_at(20) {
    DrawOp::SaveLayer(bounds, paint) => {
      assert_true(bounds is Some(_))
      assert_eq(paint.color.a, (0.5 : Float))
    }
    _ => fail("op 20 should be SaveLayer")
  }
}

///|
test "display list meta summaries drive the offscreen decision" {
  let dl = wb_record_everything().finish()
  let meta = dl.meta()
  assert_true(meta.has_save_layer)
  assert_true(meta.has_backdrop_filter)
  assert_true(meta.has_path)
  assert_true(meta.has_clip_rrect)
  assert_true(meta.has_difference_clip)
  assert_true(meta.has_clear)
  assert_true(dl.needs_offscreen())

  let c = Canvas::new()
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (4.0 : Float), (4.0 : Float)), Paint::fill(Color::white()))
  c.clip_rect(Rect::new((0.0 : Float), (0.0 : Float), (2.0 : Float), (2.0 : Float)))
  let simple = c.finish()
  assert_true(!simple.meta().has_clip_rrect)
  assert_true(!simple.needs_offscreen())
  assert_true(simple.meta().can_apply_group_opacity)

  // Two overlapping rects cannot take a folded group opacity.
  let c2 = Canvas::new()
  let p = Paint::fill(Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), (0.5 : Float)))
  c2.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), p)
  c2.draw_rect(Rect::new((5.0 : Float), (5.0 : Float), (10.0 : Float), (10.0 : Float)), p)
  assert_true(!c2.finish().meta().can_apply_group_opacity)
}

///|
test "R-Tree damage query has 100% recall against a brute-force scan" {
  let c = Canvas::new()
  let n = 200
  for i = 0; i < n; i = i + 1 {
    let x = Float::from_int(i % 20) * (30.0 : Float)
    let y = Float::from_int(i / 20) * (20.0 : Float)
    c.draw_rect(
      Rect::new(x, y, (10.0 : Float), (8.0 : Float)),
      Paint::fill(Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), (1.0 : Float))),
    )
  }
  let dl = c.finish()
  // Lists of this size get a real tree; small ones fall back to a scan.
  assert_true(dl.rtree_node_count() > 1)

  let queries : Array[Rect] = [
    Rect::new((0.0 : Float), (0.0 : Float), (5.0 : Float), (5.0 : Float)),
    Rect::new((25.0 : Float), (15.0 : Float), (30.0 : Float), (30.0 : Float)),
    Rect::new((-100.0 : Float), (-100.0 : Float), (1000.0 : Float), (1000.0 : Float)),
    Rect::new((1000.0 : Float), (1000.0 : Float), (10.0 : Float), (10.0 : Float)),
    Rect::new((119.0 : Float), (0.0 : Float), (2.0 : Float), (200.0 : Float)),
  ]
  for q in queries {
    let got = dl.query_damage(q)
    let want : Array[Int] = []
    for i = 0; i < dl.op_count(); i = i + 1 {
      let b = dl.op_bounds_at(i)
      if !b.is_empty() && !b.intersect(q).is_empty() {
        want.push(i)
      }
    }
    assert_eq(got.length(), want.length())
    for k = 0; k < want.length(); k = k + 1 {
      let mut hit = false
      for g in got {
        if g == want[k] {
          hit = true
          break
        }
      }
      assert_true(hit)
    }
  }
}

///|
test "small display lists skip the R-Tree but keep full recall" {
  let c = Canvas::new()
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), Paint::fill(Color::white()))
  c.draw_rect(Rect::new((100.0 : Float), (100.0 : Float), (10.0 : Float), (10.0 : Float)), Paint::fill(Color::white()))
  let dl = c.finish()
  let hits = dl.query_damage(Rect::new((5.0 : Float), (5.0 : Float), (1.0 : Float), (1.0 : Float)))
  assert_eq(hits.length(), 1)
  assert_eq(hits[0], 0)
  let none = dl.query_damage(Rect::new((50.0 : Float), (50.0 : Float), (1.0 : Float), (1.0 : Float)))
  assert_eq(none.length(), 0)
}
