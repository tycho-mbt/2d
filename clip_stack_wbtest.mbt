// Clip stack: nested Intersect / Difference bookkeeping and restore fidelity.

///|
fn wb_viewport() -> Rect {
  Rect::new((0.0 : Float), (0.0 : Float), (100.0 : Float), (100.0 : Float))
}

///|
test "clip stack intersects, differences and restores" {
  let s = ClipStack::new(wb_viewport())
  assert_eq(s.current_bounds(), wb_viewport())
  assert_eq(s.active_scissor(), wb_viewport())
  assert_eq(s.depth(), 0)

  let _ = s.clip_rect(Rect::new((10.0 : Float), (10.0 : Float), (50.0 : Float), (50.0 : Float)))
  assert_eq(s.current_bounds(), Rect::new((10.0 : Float), (10.0 : Float), (50.0 : Float), (50.0 : Float)))
  assert_eq(s.active_scissor(), Rect::new((10.0 : Float), (10.0 : Float), (50.0 : Float), (50.0 : Float)))
  assert_eq(s.depth(), 0)

  // Difference removes area but never narrows the conservative bound, and it
  // costs a stencil level.
  let _ = s.clip_rect(
    Rect::new((20.0 : Float), (20.0 : Float), (10.0 : Float), (10.0 : Float)),
    op=ClipOp::Difference,
  )
  assert_eq(s.current_bounds(), Rect::new((10.0 : Float), (10.0 : Float), (50.0 : Float), (50.0 : Float)))
  assert_eq(s.depth(), 1)
  assert_true(s.requires_stencil())
  assert_eq(s.element_count(), 2)
}

///|
test "clip stack save restore unwinds nested clips exactly" {
  let s = ClipStack::new(wb_viewport())
  let _ = s.clip_rect(Rect::new((5.0 : Float), (5.0 : Float), (90.0 : Float), (90.0 : Float)))
  s.save()
  let _ = s.clip_rect(Rect::new((20.0 : Float), (20.0 : Float), (20.0 : Float), (20.0 : Float)))
  assert_eq(s.current_bounds(), Rect::new((20.0 : Float), (20.0 : Float), (20.0 : Float), (20.0 : Float)))
  s.save()
  let _ = s.clip_rect(
    Rect::new((25.0 : Float), (25.0 : Float), (5.0 : Float), (5.0 : Float)),
    op=ClipOp::Difference,
  )
  assert_eq(s.depth(), 1)
  s.restore()
  assert_eq(s.current_bounds(), Rect::new((20.0 : Float), (20.0 : Float), (20.0 : Float), (20.0 : Float)))
  assert_eq(s.depth(), 0)
  assert_eq(s.element_count(), 2)
  s.restore()
  assert_eq(s.current_bounds(), Rect::new((5.0 : Float), (5.0 : Float), (90.0 : Float), (90.0 : Float)))
  assert_eq(s.element_count(), 1)
}

///|
test "analytic rrect clips stay off the stencil path" {
  let s = ClipStack::new(wb_viewport())
  let rr = RRect::uniform(
    Rect::new((10.0 : Float), (10.0 : Float), (40.0 : Float), (40.0 : Float)),
    (6.0 : Float),
  )
  let rec = s.clip_rrect(rr)
  assert_true(rec.analytic_eligible)
  assert_eq(s.depth(), 0)
  assert_eq(s.analytic_levels(), 1)
  assert_true(s.analytic_rrect() is Some(_))
  // The hardware scissor is *not* narrowed by an analytic clip.
  assert_eq(s.active_scissor(), wb_viewport())

  s.save()
  let path = PathBuilder::new().add_circle((30.0 : Float), (30.0 : Float), (8.0 : Float)).build()
  let _ = s.clip_path(path)
  assert_eq(s.depth(), 1)
  assert_true(s.analytic_rrect() is None)
  s.restore()
  assert_eq(s.depth(), 0)
  assert_true(s.analytic_rrect() is Some(_))
}

///|
test "rotated or elliptical rrect clips fall back to the stencil path" {
  let s = ClipStack::new(wb_viewport())
  let rr = RRect::uniform(
    Rect::new((10.0 : Float), (10.0 : Float), (40.0 : Float), (40.0 : Float)),
    (6.0 : Float),
  )
  let rotated = Matrix3::rotate((0.3 : Float))
  let rec = s.clip_rrect(rr, xf=rotated)
  assert_true(!rec.analytic_eligible)
  assert_eq(s.depth(), 1)

  let s2 = ClipStack::new(wb_viewport())
  let elliptical = RRect::per_corner_xy(
    Rect::new((0.0 : Float), (0.0 : Float), (40.0 : Float), (40.0 : Float)),
    (4.0 : Float), (9.0 : Float), (4.0 : Float), (9.0 : Float),
    (4.0 : Float), (9.0 : Float), (4.0 : Float), (9.0 : Float),
  )
  let rec2 = s2.clip_rrect(elliptical)
  assert_true(!rec2.analytic_eligible)
  assert_eq(s2.depth(), 1)
}

///|
test "clipping past the viewport reports an empty region" {
  let s = ClipStack::new(wb_viewport())
  let _ = s.clip_rect(Rect::new((500.0 : Float), (500.0 : Float), (10.0 : Float), (10.0 : Float)))
  assert_true(s.is_empty())
}
