// Boolean ops are verified against their own definition: a sample grid is
// classified by the operands (`Path::contains`) and by the result, and the two
// must agree everywhere. Samples that land within a pixel of an operand's
// boundary are skipped, because there a polygonal result may legitimately fall
// on either side.

///|
fn consistency_star(cx : Float, cy : Float, r : Float, spokes : Int) -> Path {
  let pb = PathBuilder::new()
  let r_in = r * (0.45 : Float)
  for k = 0; k < spokes * 2; k = k + 1 {
    let ang = (3.141592653589793 : Float) * Float::from_int(k) / Float::from_int(spokes) +
      (0.2 : Float)
    let rr = if k % 2 == 0 { r } else { r_in }
    let x = cx + rr * @tmath.cos(ang)
    let y = cy + rr * @tmath.sin(ang)
    let _ = if k == 0 {
      pb.move_to(x, y)
    } else {
      pb.line_to(x, y)
    }
  }
  pb.close().build()
}

///|
fn consistency_near_boundary(paths : Array[Path], x : Float, y : Float, slop : Float) -> Bool {
  for p in paths {
    let contours = flatten_path_contours(p, Matrix3::identity(), tolerance=(0.2 : Float))
    for pair in contours {
      let pts = pair.0
      let n = pts.length()
      if n < 2 {
        continue
      }
      let seg_count = if pair.1 { n } else { n - 1 }
      for i = 0; i < seg_count; i = i + 1 {
        let a = pts[i]
        let b = pts[(i + 1) % n]
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        if len2 < (1.0e-6 : Float) {
          continue
        }
        let t = @tmath.clamp_f(
          ((x - a.x) * dx + (y - a.y) * dy) / len2,
          (0.0 : Float),
          (1.0 : Float),
        )
        let px = a.x + dx * t
        let py = a.y + dy * t
        let ddx = x - px
        let ddy = y - py
        if ddx * ddx + ddy * ddy <= slop * slop {
          return true
        }
      }
    }
  }
  false
}

///|
fn expected_op_membership(in_a : Bool, in_b : Bool, op : PathOp) -> Bool {
  match op {
    PathOp::Union => in_a || in_b
    PathOp::Intersect => in_a && in_b
    PathOp::Difference => in_a && !in_b
    PathOp::Xor => in_a != in_b
    PathOp::ReverseDifference => in_b && !in_a
  }
}

///|
test "boolean ops agree with their definition on a sample grid" {
  let rect = PathBuilder::new()
    .add_rect(Rect::new((0.0 : Float), (0.0 : Float), (100.0 : Float), (80.0 : Float)))
    .build()
  let star = consistency_star((50.0 : Float), (40.0 : Float), (60.0 : Float), 7)
  let bow = PathBuilder::new()
    .move_to((10.0 : Float), (10.0 : Float))
    .line_to((90.0 : Float), (70.0 : Float))
    .line_to((90.0 : Float), (10.0 : Float))
    .line_to((10.0 : Float), (70.0 : Float))
    .close()
    .build()
  let ring = PathBuilder::new()
    .add_circle((50.0 : Float), (40.0 : Float), (45.0 : Float))
    .add_circle((50.0 : Float), (40.0 : Float), (22.0 : Float))
    .build(fill_rule=FillRule::EvenOdd)
  let shapes = [rect, star, bow, ring]
  let ops = [
    PathOp::Union,
    PathOp::Intersect,
    PathOp::Difference,
    PathOp::Xor,
    PathOp::ReverseDifference,
  ]
  let grid = 20
  let slop = (0.75 : Float)
  let mut total = 0
  let mut bad = 0
  for i = 0; i < shapes.length(); i = i + 1 {
    for j = 0; j < shapes.length(); j = j + 1 {
      for op in ops {
        let a = shapes[i]
        let b = shapes[j]
        let r = a.op(b, op).unwrap()
        // A boolean result is a set of simple closed contours by construction.
        assert_false(r.has_self_intersection())
        let box = a.bounds().union(b.bounds())
        for gy = 0; gy < grid; gy = gy + 1 {
          for gx = 0; gx < grid; gx = gx + 1 {
            let x = box.x +
              box.width * (Float::from_int(gx) + (0.5 : Float)) / Float::from_int(grid)
            let y = box.y +
              box.height * (Float::from_int(gy) + (0.5 : Float)) / Float::from_int(grid)
            let want = expected_op_membership(a.contains(x, y), b.contains(x, y), op)
            let got = r.contains(x, y)
            total = total + 1
            if want != got && !consistency_near_boundary([a, b], x, y, slop) {
              bad = bad + 1
            }
          }
        }
      }
    }
  }
  assert_true(total > 10000)
  assert_eq(bad, 0)
}
