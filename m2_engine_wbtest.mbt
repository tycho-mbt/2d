// White-box coverage for the M2 vector/path engine surface: projective
// transforms, conics, SVG I/O, path effects, robust booleans, analytic-AA
// meshes, curve patches, and the geometry cache.

///|
test "matrix3 carries a projective row and round-trips" {
  let t = Matrix3::translate((10.0 : Float), (0.0 : Float))
  assert_true(t.is_affine())
  assert_false(t.has_perspective())
  let m = Matrix3::{
    a: (1.0 : Float),
    c: (0.0 : Float),
    tx: (0.0 : Float),
    b: (0.0 : Float),
    d: (1.0 : Float),
    ty: (0.0 : Float),
    p0: (0.001 : Float),
    p1: (0.0 : Float),
    p2: (1.0 : Float),
  }
  assert_true(m.has_perspective())
  // x' = x / (1 + 0.001 x)
  let p = m.map_point(Point::new((100.0 : Float), (5.0 : Float)))
  assert_true(p.x > (90.0 : Float) && p.x < (91.0 : Float))
  let (hx, _, w) = m.map_point_homogeneous(Point::new((100.0 : Float), (0.0 : Float)))
  assert_true(w > (1.09 : Float) && w < (1.11 : Float))
  assert_true(hx > (99.0 : Float))
  let inv = m.invert().unwrap()
  let round = inv.map_point(p)
  assert_true((round.x - (100.0 : Float)).abs() < (0.01 : Float))
  // Affine matrices keep their old exact behaviour through concat/invert.
  let a = Matrix3::translate((100.0 : Float), (50.0 : Float)).concat(
    Matrix3::scale((2.0 : Float), (3.0 : Float)),
  )
  assert_eq(a.map_point(Point::new((5.0 : Float), (10.0 : Float))), Point::new((110.0 : Float), (80.0 : Float)))
  assert_eq(a.is_axis_aligned(), true)
  let aff = Matrix3::affine(
    (2.0 : Float),
    (0.0 : Float),
    (1.0 : Float),
    (0.0 : Float),
    (3.0 : Float),
    (4.0 : Float),
  )
  assert_true(aff.is_affine())
}

///|
test "matrix3::from_perspective picks the w row out of a mat4" {
  let m = @tmath.Mat4::from_translation(
    @tmath.Vec3::new((4.0 : Float), (5.0 : Float), (0.0 : Float)),
  )
  let flat = Matrix3::from_perspective(m)
  assert_true(flat.is_affine())
  assert_eq(flat.map_point(Point::new((1.0 : Float), (1.0 : Float))), Point::new((5.0 : Float), (6.0 : Float)))
}

///|
test "conic segments stay on the rational curve and subdivide cleanly" {
  let p0 = Point::new((0.0 : Float), (0.0 : Float))
  let p1 = Point::new((5.0 : Float), (10.0 : Float))
  let p2 = Point::new((10.0 : Float), (0.0 : Float))
  let w = (0.70710678 : Float) // quarter circle
  // Endpoints and the t = 0.5 midpoint match the closed form.
  assert_eq(conic_eval(p0, p1, p2, w, (0.0 : Float)), p0)
  assert_eq(conic_eval(p0, p1, p2, w, (1.0 : Float)), p2)
  let mid = conic_eval(p0, p1, p2, w, (0.5 : Float))
  let denom = (2.0 : Float) + (2.0 : Float) * w
  let expect_x = (p0.x + (2.0 : Float) * w * p1.x + p2.x) / denom
  assert_true((mid.x - expect_x).abs() < (1.0e-4 : Float))
  // The quad chain is continuous, starts/ends on the conic, and each span's
  // t = 0.5 sample lands exactly on the rational curve.
  let quads = conic_to_quads(p0, p1, p2, w, tolerance=(0.1 : Float))
  assert_eq(quads.length(), wang_conic_segments(p0, p1, p2, w, (0.1 : Float)))
  assert_eq(quads[0].0, p0)
  assert_eq(quads[quads.length() - 1].2, p2)
  let nq = quads.length()
  for i = 0; i < nq; i = i + 1 {
    if i > 0 {
      assert_eq(quads[i].0, quads[i - 1].2)
    }
    let mid_quad = quads[i].0.lerp(quads[i].1, (0.5 : Float)).lerp(
      quads[i].1.lerp(quads[i].2, (0.5 : Float)),
      (0.5 : Float),
    )
    let tm = (Float::from_int(i + 1) - (0.5 : Float)) / Float::from_int(nq)
    let exact = conic_eval(p0, p1, p2, w, tm)
    assert_true(mid_quad.distance_to(exact) < (1.0e-3 : Float))
  }
  // Wang's formula: tighter tolerance and heavier weight both need more spans.
  let coarse = wang_conic_segments(p0, p1, p2, w, (1.0 : Float))
  let fine = wang_conic_segments(p0, p1, p2, w, (0.01 : Float))
  assert_true(fine >= coarse)
  assert_true(wang_quad_segments(p0, p1, p2, (0.01 : Float)) >= wang_quad_segments(p0, p1, p2, (1.0 : Float)))
}

///|
test "path builder keeps conics as conics and flattens by weight" {
  let p = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .conic_to((5.0 : Float), (10.0 : Float), (10.0 : Float), (0.0 : Float), (0.70710678 : Float))
    .close()
    .build()
  assert_eq(p.verb_count(), 3)
  assert_eq(p.verb_at(1), PathVerb::Conic)
  assert_true(p.verb_weight(1) < (0.8 : Float))
  let contours = flatten_path_contours(p, Matrix3::identity(), tolerance=(0.05 : Float))
  assert_eq(contours.length(), 1)
  let pts = contours[0].0
  assert_true(pts.length() > 6)
  // Every flattened point must be close to the analytic conic: check that the
  // arc bows towards the control point but never past it.
  let mut max_y = (0.0 : Float)
  for q in pts {
    if q.y > max_y {
      max_y = q.y
    }
  }
  assert_true(max_y > (3.0 : Float) && max_y < (5.0 : Float))
  // Copying a path through a builder preserves the weight.
  let copy = PathBuilder::new().add_path(p).build()
  assert_eq(copy.verb_at(1), PathVerb::Conic)
  assert_eq(copy.verb_weight(1), p.verb_weight(1))
}

///|
test "convexity classifies rects, circles, stars and open paths" {
  let rect = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  assert_true(rect.is_convex())
  let circle = PathBuilder::new().add_circle((0.0 : Float), (0.0 : Float), (5.0 : Float)).build()
  assert_true(circle.is_convex())
  // Five-point star: turning direction flips at every inner vertex.
  let star = PathBuilder::new()
  for i = 0; i < 10; i = i + 1 {
    let ang = Float::from_int(i) * (0.62831853 : Float)
    let r = if i % 2 == 0 { (10.0 : Float) } else { (4.0 : Float) }
    let x = r * @tmath.cos(ang)
    let y = r * @tmath.sin(ang)
    if i == 0 {
      let _ = star.move_to(x, y)
    } else {
      let _ = star.line_to(x, y)
    }
  }
  let star_path = star.close().build()
  assert_eq(star_path.convexity(), PathConvexity::Concave)
  assert_false(star_path.is_convex())
  let open = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .build()
  assert_eq(open.convexity(), PathConvexity::Unknown)
  // Two disjoint convex pieces are not a convex region.
  let two = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (4.0 : Float), (4.0 : Float)))
    .add_rect(Rect::new((10.0 : Float), (10.0 : Float), (4.0 : Float), (4.0 : Float)))
    .build()
  assert_eq(two.convexity(), PathConvexity::Concave)
}

///|
test "svg round-trip keeps geometry and supports arcs" {
  let src = "M 0 0 L 10 0 Q 15 5 10 10 C 8 15 2 15 0 10 Z"
  let p = Path::from_svg(src).unwrap()
  assert_eq(p.verb_count(), 5)
  let again = Path::from_svg(p.to_svg()).unwrap()
  let b0 = p.compute_tight_bounds()
  let b1 = again.compute_tight_bounds()
  assert_true((b0.x - b1.x).abs() < (1.0e-3 : Float))
  assert_true((b0.width - b1.width).abs() < (1.0e-3 : Float))
  assert_true((b0.height - b1.height).abs() < (1.0e-3 : Float))
  // Relative commands, implicit line-tos, and a packed arc.
  let rel = Path::from_svg("m 0 0 10 0 0 10 z").unwrap()
  assert_true(rel.contains((5.0 : Float), (5.0 : Float)))
  let arc = Path::from_svg("M 0 5 A 5 5 0 0 1 10 5").unwrap()
  assert_true(arc.verb_count() >= 2)
  let ab = arc.compute_tight_bounds()
  assert_true(ab.width > (9.0 : Float) && ab.width < (11.0 : Float))
  assert_true(ab.height > (4.0 : Float) && ab.height < (6.0 : Float))
  // Arc flags may be packed against the following number.
  let packed = Path::from_svg("M 0 5 A 5 5 0 0110 5").unwrap()
  let pb = packed.compute_tight_bounds()
  assert_true(pb.width > (9.0 : Float) && pb.width < (11.0 : Float))
  assert_true(Path::from_svg("   ") is None)
  assert_true(Path::from_svg("nonsense") is None)
}

///|
test "path effects: dash, corner, trim, discrete, stamp and compose" {
  let line = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((100.0 : Float), (0.0 : Float))
    .build()
  let dashed = PathEffect::Dash([(10.0 : Float), (10.0 : Float)], (0.0 : Float)).apply(line)
  let dm = dashed.measure()
  assert_true(dm.length() > (45.0 : Float) && dm.length() < (55.0 : Float))
  // Corner rounding inserts a quad per sharp vertex.
  let corner = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((20.0 : Float), (0.0 : Float))
    .line_to((20.0 : Float), (20.0 : Float))
    .close()
    .build()
  let rounded = PathEffect::Corner((4.0 : Float)).apply(corner)
  let has_quad = {
    let mut found = false
    for i = 0; i < rounded.verb_count(); i = i + 1 {
      if rounded.verb_at(i) == PathVerb::Quad {
        found = true
      }
    }
    found
  }
  assert_true(has_quad)
  // Trim keeps the requested fraction of the length.
  let half = PathEffect::Trim((0.0 : Float), (0.5 : Float), false).apply(line)
  let hm = half.measure()
  assert_true(hm.length() > (48.0 : Float) && hm.length() < (52.0 : Float))
  let inverted = PathEffect::Trim((0.25 : Float), (0.5 : Float), true).apply(line)
  let im = inverted.measure()
  assert_true(im.length() > (70.0 : Float) && im.length() < (80.0 : Float))
  // Discrete jitters deterministically: same seed, same geometry.
  let d1 = PathEffect::Discrete((10.0 : Float), (1.0 : Float), (7 : UInt)).apply(line)
  let d2 = PathEffect::Discrete((10.0 : Float), (1.0 : Float), (7 : UInt)).apply(line)
  assert_eq(d1.to_svg(), d2.to_svg())
  assert_true(d1.bounds().height > (0.0 : Float))
  // Stamping a dot along the line covers the whole run.
  let dot = PathBuilder::new().add_circle((0.0 : Float), (0.0 : Float), (1.0 : Float)).build()
  let stamped = PathEffect::Path1D(dot, (20.0 : Float), (0.0 : Float), Path1DStyle::Rotate).apply(line)
  let sb = stamped.bounds()
  assert_true(sb.width > (95.0 : Float))
  assert_true(sb.height > (1.0 : Float))
  // Compose and Sum both produce non-empty geometry with a stable bound.
  let composed = PathEffect::Compose(
    PathEffect::Corner((2.0 : Float)),
    PathEffect::Trim((0.0 : Float), (0.5 : Float), false),
  ).apply(corner)
  assert_true(composed.verb_count() >= 3)
  let sum = PathEffect::Sum(
    PathEffect::Trim((0.0 : Float), (0.5 : Float), false),
    PathEffect::Trim((0.5 : Float), (1.0 : Float), false),
  ).apply(line)
  assert_true(sum.bounds().width > (99.0 : Float))
  assert_true(PathEffect::Discrete((10.0 : Float), (2.0 : Float), (1 : UInt)).expansion() >= (2.0 : Float))
}

///|
test "boolean ops build holes, disjoint pieces and reverse difference" {
  let big = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let small = PathBuilder::new()
    .add_rect(Rect::new((3.0 : Float), (3.0 : Float), (4.0 : Float), (4.0 : Float)))
    .build()
  let holed = big.op(small, PathOp::Difference).unwrap()
  assert_true(holed.contains((1.0 : Float), (1.0 : Float)))
  assert_false(holed.contains((5.0 : Float), (5.0 : Float)))
  assert_false(holed.has_self_intersection())
  assert_eq(holed.fill_rule(), FillRule::NonZero)
  // `small` is fully inside `big`, so B - A is empty.
  let rev = big.op(small, PathOp::ReverseDifference).unwrap()
  assert_eq(rev.verb_count(), 0)
  // Disjoint union keeps both islands.
  let far = PathBuilder::new()
    .add_rect(Rect::new((40.0 : Float), (40.0 : Float), (5.0 : Float), (5.0 : Float)))
    .build()
  let islands = big.op(far, PathOp::Union).unwrap()
  assert_true(islands.contains((2.0 : Float), (2.0 : Float)))
  assert_true(islands.contains((42.0 : Float), (42.0 : Float)))
  assert_false(islands.contains((20.0 : Float), (20.0 : Float)))
  // B - A with a disjoint B keeps B and drops A.
  let rev2 = big.op(far, PathOp::ReverseDifference).unwrap()
  assert_true(rev2.contains((42.0 : Float), (42.0 : Float)))
  assert_false(rev2.contains((2.0 : Float), (2.0 : Float)))
  // Curved operands go through the same engine.
  let disc = PathBuilder::new().add_circle((5.0 : Float), (5.0 : Float), (4.0 : Float)).build()
  let clipped = big.op(disc, PathOp::Intersect).unwrap()
  assert_true(clipped.contains((5.0 : Float), (5.0 : Float)))
  assert_false(clipped.contains((9.5 : Float), (5.0 : Float)))
}

///|
test "simplify removes self-intersections from a bowtie" {
  let bowtie = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (10.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .line_to((0.0 : Float), (10.0 : Float))
    .close()
    .build()
  assert_true(bowtie.has_self_intersection())
  let simple = bowtie.simplify().unwrap()
  assert_false(simple.has_self_intersection())
  // The two triangles stay filled; the empty left/right wedges stay empty.
  assert_true(simple.contains((2.0 : Float), (5.0 : Float)))
  assert_true(simple.contains((8.0 : Float), (5.0 : Float)))
  assert_false(simple.contains((2.0 : Float), (2.0 : Float)))
  let wind = bowtie.as_winding().unwrap()
  assert_eq(wind.fill_rule(), FillRule::NonZero)
  assert_false(wind.has_self_intersection())
}

///|
test "convex analytic-AA mesh has a coverage ring around the shape" {
  let rect = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let mesh = tessellate_convex_aa(rect, Matrix3::identity()).unwrap()
  assert_eq(mesh.vertex_count(), 1 + 4 + 4)
  assert_eq(mesh.triangle_count(), 4 + 8)
  assert_eq(mesh.fringe_vertices, 4)
  assert_true(mesh.bounds.x < (0.0 : Float))
  assert_true(mesh.bounds.right() > (10.0 : Float))
  // Interior vertices carry coverage 1, the outer ring 0.
  let mut cov1 = 0
  let mut cov0 = 0
  for i = 0; i < mesh.vertex_count(); i = i + 1 {
    let c = mesh.vertices[i * 4 + 2]
    if c == (1.0 : Float) {
      cov1 = cov1 + 1
    } else if c == (0.0 : Float) {
      cov0 = cov0 + 1
    }
  }
  assert_eq(cov1, 5)
  assert_eq(cov0, 4)
  // A concave path is rejected so the caller falls back to Fast-Path B.
  let star = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .line_to((5.0 : Float), (5.0 : Float))
    .line_to((10.0 : Float), (10.0 : Float))
    .line_to((0.0 : Float), (10.0 : Float))
    .close()
    .build()
  assert_true(tessellate_convex_aa(star, Matrix3::identity()) is None)
  // A very thin shape must not produce a self-inverted interior.
  let sliver = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (100.0 : Float), (0.2 : Float)))
    .build()
  assert_true(tessellate_convex_aa(sliver, Matrix3::identity()) is Some(_))
}

///|
test "curve patches and middle-out indices cover every curved verb" {
  let path = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .cubic_to((0.0 : Float), (20.0 : Float), (20.0 : Float), (20.0 : Float), (20.0 : Float), (0.0 : Float))
    .quad_to((10.0 : Float), (-10.0 : Float), (0.0 : Float), (0.0 : Float))
    .close()
    .build()
  let patches = pack_curve_patches(path, Matrix3::identity())
  assert_eq(patches.length(), 2)
  assert_eq(patches[0].kind, 2)
  assert_eq(patches[1].kind, 0)
  let floats = pack_curve_patch_floats(patches)
  assert_eq(floats.length(), 24)
  // Index templates: a full ribbon covers every span exactly once...
  let ribbon = curve_patch_ribbon_indices(4)
  assert_eq(ribbon.length(), 4 * 6)
  // ...and a middle-out prefix is still a valid (coarser) ribbon.
  let lod = middle_out_indices(4)
  assert_eq(lod.length(), 3 * 12)
  for idx in ribbon {
    assert_true(idx >= 0 && idx < 10)
  }
  for idx in lod {
    assert_true(idx >= 0 && idx < 10)
  }
}

///|
test "fill patches fan every verb from the contour anchor" {
  let path = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .quad_to((15.0 : Float), (5.0 : Float), (10.0 : Float), (10.0 : Float))
    .line_to((0.0 : Float), (10.0 : Float))
    .close()
    .build()
  let patches = pack_fill_patches(path, Matrix3::identity())
  // line, quad, line and the closing chord -- nothing is skipped, otherwise the
  // contour would not close in the stencil pass.
  assert_eq(patches.length(), 4)
  for p in patches {
    assert_eq(p.anchor.x, (0.0 : Float))
    assert_eq(p.anchor.y, (0.0 : Float))
  }
  // The closing patch ends where the contour started.
  let closing = patches[3]
  assert_eq(closing.p3.x, (0.0 : Float))
  assert_eq(closing.p3.y, (0.0 : Float))
  // A quad is degree-elevated into a cubic: kind 0, weight 1, and both handles
  // at 2/3 towards the quadratic control point (x = 10 + 5 * 2/3).
  assert_eq(patches[1].kind, 0)
  assert_eq(patches[1].weight, (1.0 : Float))
  assert_true(patches[1].p0.x == (10.0 : Float))
  assert_true(patches[1].p1.x > (13.2 : Float) && patches[1].p1.x < (13.5 : Float))
  assert_true(patches[1].p1.y > (3.2 : Float) && patches[1].p1.y < (3.5 : Float))
  assert_true(patches[1].p2.x > (13.2 : Float) && patches[1].p2.x < (13.5 : Float))
  assert_true(patches[1].p2.y > (6.5 : Float) && patches[1].p2.y < (6.8 : Float))
  // Instances are 12 floats: 8 control-point floats, weight/kind, anchor.
  let floats = pack_fill_patch_floats(patches)
  assert_eq(floats.length(), 4 * fill_patch_float_count())
  assert_eq(floats.length(), 48)
  assert_eq(floats[8], (1.0 : Float))
  assert_eq(floats[9], (0.0 : Float))
}

///|
test "fill-patch template pairs an anchor with consecutive curve samples" {
  let full = fill_patch_template(4)
  // 4 template slots, 3 vertices each, 2 floats per vertex.
  assert_eq(full.length(), 4 * 3 * 2)
  assert_eq(fill_patch_template_vertices(4), 12)
  for i = 0; i < 4; i = i + 1 {
    let base = i * 6
    // role 0 marks the anchor, which the shader reads from the instance.
    assert_eq(full[base + 1], (0.0 : Float))
    assert_eq(full[base + 3], (1.0 : Float))
    assert_eq(full[base + 5], (1.0 : Float))
    // Samples are consecutive *integer* indices; the push constant maps them
    // onto [0, 1] for the span count of the draw, so a prefix of `spans`
    // triplets always covers exactly t = [0, 1].
    assert_eq(full[base + 2], Float::from_int(i))
    assert_eq(full[base + 4], Float::from_int(i + 1))
  }
  // Degenerate input still yields one span instead of an empty stream.
  assert_eq(fill_patch_template(0).length(), 6)
  // The full-capacity template ends at sample index = max_spans.
  let max_tpl = fill_patch_template(fill_patch_max_spans())
  assert_eq(
    max_tpl.length(),
    fill_patch_max_spans() * 3 * 2,
  )
  assert_eq(
    max_tpl[max_tpl.length() - 2],
    Float::from_int(fill_patch_max_spans()),
  )
  // Wang's formula clamps the batch to the template capacity.
  let wide = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .cubic_to(
      (0.0 : Float),
      (400.0 : Float),
      (400.0 : Float),
      (400.0 : Float),
      (400.0 : Float),
      (0.0 : Float),
    )
    .build()
  let patches = pack_fill_patches(wide, Matrix3::identity())
  let spans = fill_patch_spans(patches, tolerance=(0.01 : Float))
  assert_true(spans > 1)
  assert_true(spans <= fill_patch_max_spans())
}

///|
test "hairline and stroke meshes pick the right routing flags" {
  let line = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .build()
  let hair = tessellate_hairline(line, Matrix3::identity())
  assert_eq(hair.length(), 12)
  let thick = Paint::stroke(Color::white(), (4.0 : Float))
  let mesh = tessellate_stroke_aa(line, Matrix3::identity(), thick)
  assert_false(mesh.hairline)
  assert_false(mesh.needs_stencil_dedup)
  assert_true(mesh.vertices.length() > 0)
  let translucent = Paint::stroke(Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), (0.5 : Float)), (4.0 : Float))
  assert_true(tessellate_stroke_aa(line, Matrix3::identity(), translucent).needs_stencil_dedup)
  let zero = Paint::stroke(Color::white(), (0.0 : Float))
  assert_true(tessellate_stroke_aa(line, Matrix3::identity(), zero).hairline)
}

///|
test "geometry cache keys, hits, and evicts by recency" {
  let cache = PathGeometryCache::new(max_entries=2)
  let path = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let paint = Paint::fill(Color::white())
  let k1 = PathCacheKey::for_draw(path, paint, (1.0 : Float), AaMode::AnalyticAA)
  let k2 = PathCacheKey::for_draw(path, paint, (4.0 : Float), AaMode::AnalyticAA)
  let k3 = PathCacheKey::for_draw(
    path,
    Paint::stroke(Color::white(), (2.0 : Float)),
    (1.0 : Float),
    AaMode::StencilCurvePatch,
  )
  assert_false(k1.same(k2))
  assert_false(k1.same(k3))
  assert_true(k1.hash() != k2.hash())
  cache.begin_frame(1)
  assert_true(cache.get(k1) is None)
  cache.insert(PathGeometryEntry::new(k1, 0, 4, 0, 6, path.bounds()))
  cache.begin_frame(2)
  assert_true(cache.get(k1) is Some(_))
  assert_eq(cache.hits(), 1)
  assert_eq(cache.misses(), 1)
  cache.insert(PathGeometryEntry::new(k2, 64, 4, 12, 6, path.bounds()))
  cache.begin_frame(3)
  assert_true(cache.get(k2) is Some(_))
  cache.insert(PathGeometryEntry::new(k3, 128, 8, 24, 12, path.bounds()))
  // Capacity is 2 and k1 was last touched in frame 2: it is the eviction.
  assert_eq(cache.entry_count(), 2)
  assert_true(cache.get(k1) is None)
  assert_true(cache.get(k3) is Some(_))
  assert_true(cache.bytes_used() > 0)
  assert_true(cache.hit_rate() > (0.0 : Float))
  cache.clear()
  assert_eq(cache.entry_count(), 0)
  assert_eq(cache.bytes_used(), 0)
  // Scale buckets are coarse on purpose: small zoom steps share geometry.
  assert_eq(scale_bucket((1.0 : Float)), scale_bucket((1.1 : Float)))
  assert_true(scale_bucket((2.0 : Float)) > scale_bucket((1.0 : Float)))
}

///|
test "router sends convex fills, general fills and strokes down different paths" {
  let rect = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let fill = Paint::fill(Color::white())
  assert_eq(route_path(rect, fill).route, PathRoute::ConvexAnalyticAa)
  assert_eq(route_path(rect, fill, clip_complex=true).route, PathRoute::CurveTessellation)
  assert_eq(route_path(rect, Paint::stroke(Color::white(), (2.0 : Float))).route, PathRoute::StrokeExpand)
  let star = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .line_to((10.0 : Float), (0.0 : Float))
    .line_to((5.0 : Float), (5.0 : Float))
    .line_to((10.0 : Float), (10.0 : Float))
    .line_to((0.0 : Float), (10.0 : Float))
    .close()
    .build()
  assert_eq(route_path(star, fill).route, PathRoute::CurveTessellation)
  // The decision applies the effect chain before routing.
  let dashed_paint = Paint::new(
    style=PaintStyle::Stroke,
    path_effect=PathEffect::Dash([(4.0 : Float), (2.0 : Float)], (0.0 : Float)),
  )
  let decision = route_path(rect, dashed_paint)
  assert_eq(decision.route, PathRoute::StrokeExpand)
  assert_false(decision.path.is_convex())
  assert_eq(PathRoute::ConvexAnalyticAa.aa_mode(true), AaMode::AnalyticAA)
  assert_eq(PathRoute::StrokeExpand.aa_mode(false), AaMode::None_)
}

///|
test "conic flattening refines with zoom instead of showing facets" {
  let arc = PathBuilder::new()
    .move_to((0.0 : Float), (0.0 : Float))
    .conic_to((40.0 : Float), (60.0 : Float), (80.0 : Float), (0.0 : Float), (0.9 : Float))
    .build()
  let at1x = flatten_path_contours(arc, Matrix3::identity(), tolerance=(0.25 : Float))
  let at8x = flatten_path_contours(
    arc,
    Matrix3::identity().concat(Matrix3::scale((8.0 : Float), (8.0 : Float))),
    tolerance=(0.25 : Float),
  )
  assert_eq(at1x.length(), 1)
  assert_eq(at8x.length(), 1)
  assert_true(at8x[0].0.length() > at1x[0].0.length() * 2)
  // A projective transform must still flatten to finite points.
  let m = Matrix3::{
    a: (1.0 : Float),
    c: (0.0 : Float),
    tx: (0.0 : Float),
    b: (0.0 : Float),
    d: (1.0 : Float),
    ty: (0.0 : Float),
    p0: (0.002 : Float),
    p1: (0.0 : Float),
    p2: (1.0 : Float),
  }
  let projected = flatten_path_contours(arc, m, tolerance=(0.25 : Float))
  for p in projected[0].0 {
    assert_false(p.x.is_nan())
    assert_false(p.y.is_nan())
  }
}

///|
test "svg parsing terminates on stray numbers after a close" {
  let p = Path::from_svg("M 0 0 L 10 0 L 10 10 Z 5 5").unwrap()
  assert_eq(p.verb_count(), 4)
  assert_true(p.contains((5.0 : Float), (5.0 : Float)))
}

///|
test "boolean ops handle operands that share an edge exactly" {
  let left = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let right = PathBuilder::new()
    .add_rect(Rect::new((10.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)))
    .build()
  let union = left.op(right, PathOp::Union).unwrap()
  assert_true(union.contains((5.0 : Float), (5.0 : Float)))
  assert_true(union.contains((15.0 : Float), (5.0 : Float)))
  assert_false(union.contains((20.0 : Float), (5.0 : Float)))
  let ub = union.bounds()
  assert_true((ub.width - (20.0 : Float)).abs() < (1.0e-3 : Float))
  // Touching but not overlapping: the difference is just the left half.
  let diff = left.op(right, PathOp::Difference).unwrap()
  assert_true(diff.contains((5.0 : Float), (5.0 : Float)))
  assert_false(diff.contains((15.0 : Float), (5.0 : Float)))
  let inter = left.op(right, PathOp::Intersect).unwrap()
  assert_eq(inter.verb_count(), 0)
}

///|
test "simplify keeps the fill rule while as_winding normalizes to NonZero" {
  let ring = PathBuilder::new()
    .add_circle((0.0 : Float), (0.0 : Float), (20.0 : Float))
    .add_circle((0.0 : Float), (0.0 : Float), (10.0 : Float))
    .build(fill_rule=FillRule::EvenOdd)
  let kept = ring.simplify().unwrap()
  assert_eq(kept.fill_rule(), FillRule::EvenOdd)
  assert_true(kept.contains((15.0 : Float), (0.0 : Float)))
  assert_false(kept.contains((0.0 : Float), (0.0 : Float)))
  let wound = ring.as_winding().unwrap()
  assert_eq(wound.fill_rule(), FillRule::NonZero)
  assert_true(wound.contains((15.0 : Float), (0.0 : Float)))
  assert_false(wound.contains((0.0 : Float), (0.0 : Float)))
}
