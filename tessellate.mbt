// Adaptive Bezier flattening, Stencil-then-Cover fan tessellation, and vector stroke expansion.

///|
fn flatten_quad(
  out : Array[Point],
  p0 : Point,
  p1 : Point,
  p2 : Point,
  tol_sq : Double,
  depth : Int,
) -> Unit {
  let mx = (p0.x + p2.x) * (0.5 : Float)
  let my = (p0.y + p2.y) * (0.5 : Float)
  let dx = (p1.x - mx).to_double()
  let dy = (p1.y - my).to_double()
  if depth >= 7 || dx * dx + dy * dy <= tol_sq {
    out.push(p2)
    return
  }
  let p01 = p0.lerp(p1, (0.5 : Float))
  let p12 = p1.lerp(p2, (0.5 : Float))
  let mid = p01.lerp(p12, (0.5 : Float))
  flatten_quad(out, p0, p01, mid, tol_sq, depth + 1)
  flatten_quad(out, mid, p12, p2, tol_sq, depth + 1)
}

///|
fn flatten_cubic(
  out : Array[Point],
  p0 : Point,
  p1 : Point,
  p2 : Point,
  p3 : Point,
  tol_sq : Double,
  depth : Int,
) -> Unit {
  let l1 = p0.lerp(p3, (1.0 : Float) / (3.0 : Float))
  let l2 = p0.lerp(p3, (2.0 : Float) / (3.0 : Float))
  let d1x = (p1.x - l1.x).to_double()
  let d1y = (p1.y - l1.y).to_double()
  let d2x = (p2.x - l2.x).to_double()
  let d2y = (p2.y - l2.y).to_double()
  let err = if d1x * d1x + d1y * d1y > d2x * d2x + d2y * d2y {
    d1x * d1x + d1y * d1y
  } else {
    d2x * d2x + d2y * d2y
  }
  if depth >= 7 || err <= tol_sq {
    out.push(p3)
    return
  }
  let p01 = p0.lerp(p1, (0.5 : Float))
  let p12 = p1.lerp(p2, (0.5 : Float))
  let p23 = p2.lerp(p3, (0.5 : Float))
  let p012 = p01.lerp(p12, (0.5 : Float))
  let p123 = p12.lerp(p23, (0.5 : Float))
  let mid = p012.lerp(p123, (0.5 : Float))
  flatten_cubic(out, p0, p01, p012, mid, tol_sq, depth + 1)
  flatten_cubic(out, mid, p123, p23, p3, tol_sq, depth + 1)
}

///|
pub fn flatten_path_contours(
  path : Path,
  xform : Matrix3,
  tolerance? : Float = (0.25 : Float),
) -> Array[(Array[Point], Bool)] {
  let contours : Array[(Array[Point], Bool)] = []
  let tol_sq = (tolerance * tolerance).to_double()
  let mut cur_pts : Array[Point] = []
  let mut cur_pt = Point::zero()
  let mut pi = 0
  let mut vi = 0
  let mut closed = false
  for v in path.verbs {
    match v {
      PathVerb::Move => {
        if cur_pts.length() > 0 {
          contours.push((cur_pts, closed))
          cur_pts = []
        }
        let pt = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
        cur_pts.push(pt)
        cur_pt = pt
        closed = false
      }
      PathVerb::Line => {
        let pt = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
        if pt.distance_to(cur_pt) > (1.0e-4 : Float) {
          cur_pts.push(pt)
          cur_pt = pt
        }
      }
      PathVerb::Quad => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        flatten_quad(cur_pts, cur_pt, c, e, tol_sq, 0)
        cur_pt = e
      }
      PathVerb::Conic => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        let w = path.weights[vi]
        // Wang's formula picks the segment count in *device* space, so a zoomed
        // conic gains segments instead of showing facets.
        let n = wang_conic_segments(cur_pt, c, e, w, tolerance)
        for i = 1; i <= n; i = i + 1 {
          let t = Float::from_int(i) / Float::from_int(n)
          cur_pts.push(conic_eval(cur_pt, c, e, w, t))
        }
        cur_pt = e
      }
      PathVerb::Cubic => {
        let c1 = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let c2 = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        let e = xform.map_point({ x: path.points[pi + 4], y: path.points[pi + 5] })
        pi = pi + 6
        flatten_cubic(cur_pts, cur_pt, c1, c2, e, tol_sq, 0)
        cur_pt = e
      }
      PathVerb::Close => {
        closed = true
        if cur_pts.length() > 1 && cur_pt.distance_to(cur_pts[0]) > (1.0e-4 : Float) {
          cur_pts.push(cur_pts[0])
          cur_pt = cur_pts[0]
        }
      }
    }
    vi = vi + 1
  }
  if cur_pts.length() > 0 {
    contours.push((cur_pts, closed))
  }
  contours
}

///|
// Generates screen-space vec2 triangles for Stencil-then-Cover (triangle fan per contour).
pub fn tessellate_fill_fan(
  path : Path,
  xform : Matrix3,
  tolerance? : Float = (0.25 : Float),
) -> (Array[Float], Rect) {
  let contours = flatten_path_contours(path, xform, tolerance~)
  let verts : Array[Float] = []
  let mut has_pts = false
  let mut min_x = (0.0 : Float)
  let mut min_y = (0.0 : Float)
  let mut max_x = (0.0 : Float)
  let mut max_y = (0.0 : Float)
  for pair in contours {
    let (pts, _) = pair
    if pts.length() < 3 {
      continue
    }
    let anchor = pts[0]
    for pt in pts {
      if !has_pts {
        has_pts = true
        min_x = pt.x
        max_x = pt.x
        min_y = pt.y
        max_y = pt.y
      } else {
        if pt.x < min_x { min_x = pt.x }
        if pt.x > max_x { max_x = pt.x }
        if pt.y < min_y { min_y = pt.y }
        if pt.y > max_y { max_y = pt.y }
      }
    }
    for i = 1; i + 1 < pts.length(); i = i + 1 {
      let a = pts[i]
      let b = pts[i + 1]
      verts.push(anchor.x)
      verts.push(anchor.y)
      verts.push(a.x)
      verts.push(a.y)
      verts.push(b.x)
      verts.push(b.y)
    }
  }
  let bounds = if has_pts {
    Rect::from_ltrb(min_x, min_y, max_x, max_y).inflate((2.0 : Float))
  } else {
    Rect::zero()
  }
  (verts, bounds)
}

///|
fn push_tri(
  out : Array[Float],
  a : Point,
  b : Point,
  c : Point,
) -> Unit {
  out.push(a.x)
  out.push(a.y)
  out.push(b.x)
  out.push(b.y)
  out.push(c.x)
  out.push(c.y)
}

///|
fn push_quad_tris(
  out : Array[Float],
  a : Point,
  b : Point,
  c : Point,
  d : Point,
) -> Unit {
  push_tri(out, a, b, c)
  push_tri(out, a, c, d)
}

///|
fn seg_normal(a : Point, b : Point) -> Point? {
  let dx = (b.x - a.x).to_double()
  let dy = (b.y - a.y).to_double()
  let len = (dx * dx + dy * dy).sqrt()
  if len < 1.0e-6 {
    None
  } else {
    let inv = 1.0 / len
    Some({ x: Float::from_double(-dy * inv), y: Float::from_double(dx * inv) })
  }
}

///|
fn push_round_fan(
  out : Array[Float],
  center : Point,
  r : Float,
  start_dir : Point,
  end_dir : Point,
  ccw : Bool,
) -> Unit {
  let steps = 8
  let a0 = @tmath.atan2(start_dir.y, start_dir.x)
  let mut a1 = @tmath.atan2(end_dir.y, end_dir.x)
  if ccw {
    while a1 < a0 {
      a1 = a1 + @tmath.TAU
    }
  } else {
    while a1 > a0 {
      a1 = a1 - @tmath.TAU
    }
  }
  let mut prev = {
    x: center.x + start_dir.x * r,
    y: center.y + start_dir.y * r,
  }
  for i = 1; i <= steps; i = i + 1 {
    let t = Float::from_int(i) / Float::from_int(steps)
    let ang = a0 + (a1 - a0) * t
    let (sn, cs) = @tmath.sin_cos(ang)
    let cur = { x: center.x + cs * r, y: center.y + sn * r }
    push_tri(out, center, prev, cur)
    prev = cur
  }
}

///|
// Expands path contours into stroke triangle geometry (screen-space vec2).
pub fn tessellate_stroke(
  path : Path,
  xform : Matrix3,
  stroke_width : Float,
  cap : StrokeCap,
  join : StrokeJoin,
  miter_limit : Float,
  tolerance? : Float = (0.25 : Float),
) -> Array[Float] {
  let contours = flatten_path_contours(path, xform, tolerance~)
  let out : Array[Float] = []
  let hw = @tmath.max_f((0.5 : Float), stroke_width * (0.5 : Float))
  for pair in contours {
    let (raw_pts, closed) = pair
    if raw_pts.length() < 2 {
      continue
    }
    let pts : Array[Point] = []
    for p in raw_pts {
      if pts.length() == 0 || p.distance_to(pts[pts.length() - 1]) > (1.0e-3 : Float) {
        pts.push(p)
      }
    }
    if pts.length() < 2 {
      continue
    }
    let seg_count = pts.length() - 1
    let normals : Array[Point] = []
    for i = 0; i < seg_count; i = i + 1 {
      let n = match seg_normal(pts[i], pts[i + 1]) {
        Some(v) => v
        None => { x: (0.0 : Float), y: (1.0 : Float) }
      }
      normals.push(n)
      let p0 = pts[i]
      let p1 = pts[i + 1]
      let off = n.scale(hw)
      push_quad_tris(
        out,
        p0.add(off),
        p1.add(off),
        p1.sub(off),
        p0.sub(off),
      )
    }
    // Joins
    let join_count = if closed { seg_count } else { seg_count - 1 }
    for j = 0; j < join_count; j = j + 1 {
      let n0 = normals[j]
      let n1 = normals[(j + 1) % seg_count]
      let vertex = pts[(j + 1) % pts.length()]
      let cross = n0.x * n1.y - n0.y * n1.x
      if @tmath.abs_f(cross) < (1.0e-4 : Float) {
        continue
      }
      let sign = if cross > (0.0 : Float) { (-1.0 : Float) } else { (1.0 : Float) }
      let a_dir = n0.scale(sign)
      let b_dir = n1.scale(sign)
      let pa = vertex.add(a_dir.scale(hw))
      let pb = vertex.add(b_dir.scale(hw))
      match join {
        StrokeJoin::Round => push_round_fan(out, vertex, hw, a_dir, b_dir, cross < (0.0 : Float))
        StrokeJoin::Bevel => push_tri(out, vertex, pa, pb)
        StrokeJoin::Miter => {
          let sum_x = (a_dir.x + b_dir.x).to_double()
          let sum_y = (a_dir.y + b_dir.y).to_double()
          let slen = (sum_x * sum_x + sum_y * sum_y).sqrt()
          if slen > 1.0e-5 {
            let dot_d = (a_dir.x * b_dir.x + a_dir.y * b_dir.y).to_double()
            let miter_len = hw.to_double() / ((1.0 + dot_d) * 0.5).sqrt()
            if miter_len <= (hw * miter_limit).to_double() {
              let mx = Float::from_double(sum_x / slen * miter_len)
              let my = Float::from_double(sum_y / slen * miter_len)
              let pm = { x: vertex.x + mx, y: vertex.y + my }
              push_tri(out, vertex, pa, pm)
              push_tri(out, vertex, pm, pb)
            } else {
              push_tri(out, vertex, pa, pb)
            }
          } else {
            push_tri(out, vertex, pa, pb)
          }
        }
      }
    }
    // End caps for open contours
    if !closed {
      let s0 = pts[0]
      let n0 = normals[0]
      let tan0 = { x: -n0.y, y: n0.x }
      match cap {
        StrokeCap::Butt => ()
        StrokeCap::Square => {
          let ext = tan0.scale(hw)
          let off = n0.scale(hw)
          push_quad_tris(
            out,
            s0.add(off),
            s0.add(off).add(ext),
            s0.sub(off).add(ext),
            s0.sub(off),
          )
        }
        StrokeCap::Round => push_round_fan(out, s0, hw, n0, n0.scale((-1.0 : Float)), false)
      }
      let last_i = seg_count - 1
      let s1 = pts[pts.length() - 1]
      let n1 = normals[last_i]
      let tan1 = { x: n1.y, y: -n1.x }
      match cap {
        StrokeCap::Butt => ()
        StrokeCap::Square => {
          let ext = tan1.scale(hw)
          let off = n1.scale(hw)
          push_quad_tris(
            out,
            s1.add(off),
            s1.add(off).add(ext),
            s1.sub(off).add(ext),
            s1.sub(off),
          )
        }
        StrokeCap::Round => push_round_fan(out, s1, hw, n1.scale((-1.0 : Float)), n1, false)
      }
    }
  }
  out
}

// --------------------------------------------------------------------------- //
// Fast-Path A: convex analytic-AA mesh
//
// One vertex layout does both the interior and the 1px feather:
//   [ x, y, coverage, prim_index ]  (16 bytes)
// Interior vertices carry coverage = 1, the outer ring 0, so a single draw call
// with the `convex_aa` pipeline resolves the edge without stencil or MSAA.
// --------------------------------------------------------------------------- //

///|
pub(all) struct AaVertex {
  x : Float
  y : Float
  coverage : Float
  prim : UInt
}

///|
pub fn AaVertex::new(x : Float, y : Float, coverage : Float, prim : UInt) -> AaVertex {
  { x, y, coverage, prim }
}

///|
pub fn AaVertex::to_floats(self : AaVertex) -> Array[Float] {
  [self.x, self.y, self.coverage, Float::from_int(self.prim.reinterpret_as_int())]
}

///|
pub(all) struct ConvexAaMesh {
  // Packed AaVertex stream: 4 floats per vertex.
  vertices : Array[Float]
  indices : Array[Int]
  bounds : Rect
  // Number of vertices in the outer (coverage 0) ring.
  fringe_vertices : Int
}

///|
pub fn ConvexAaMesh::vertex_count(self : ConvexAaMesh) -> Int {
  self.vertices.length() / 4
}

///|
pub fn ConvexAaMesh::triangle_count(self : ConvexAaMesh) -> Int {
  self.indices.length() / 3
}

fn poly_signed_area_d(pts : Array[Point]) -> Double {
  let n = pts.length()
  let mut acc = 0.0
  for i = 0; i < n; i = i + 1 {
    let p = pts[i]
    let q = pts[(i + 1) % n]
    acc = acc + p.x.to_double() * q.y.to_double() - q.x.to_double() * p.y.to_double()
  }
  acc * 0.5
}

fn point_in_polygon(pts : Array[Point], p : Point) -> Bool {
  let n = pts.length()
  let mut inside = false
  let mut j = n - 1
  for i = 0; i < n; i = i + 1 {
    let a = pts[i]
    let b = pts[j]
    if (a.y > p.y) != (b.y > p.y) {
      let t = (p.y - a.y).to_double() / (b.y - a.y).to_double()
      let x = a.x.to_double() + (b.x - a.x).to_double() * t
      if p.x.to_double() < x {
        inside = !inside
      }
    }
    j = i
  }
  inside
}

fn unit_normal(a : Point, b : Point) -> Point? {
  let dx = (b.x - a.x).to_double()
  let dy = (b.y - a.y).to_double()
  let len = (dx * dx + dy * dy).sqrt()
  if len < 1.0e-9 {
    None
  } else {
    Some({ x: Float::from_double(-dy / len), y: Float::from_double(dx / len) })
  }
}

// Offset one ring of a convex polygon by `dist` along the vertex bisector.
// `inward` means "towards the interior", which for both orientations is the
// direction of the edge normals chosen by `sign`.
fn offset_convex_ring(
  pts : Array[Point],
  dist : Float,
  sign : Float,
) -> Array[Point]? {
  let n = pts.length()
  let out : Array[Point] = []
  for i = 0; i < n; i = i + 1 {
    let prev = pts[(i + n - 1) % n]
    let cur = pts[i]
    let next = pts[(i + 1) % n]
    let n0 = match unit_normal(prev, cur) {
      Some(v) => v
      None => return None
    }
    let n1 = match unit_normal(cur, next) {
      Some(v) => v
      None => return None
    }
    let sx = n0.x * sign + n1.x * sign
    let sy = n0.y * sign + n1.y * sign
    let slen = (sx.to_double() * sx.to_double() + sy.to_double() * sy.to_double()).sqrt()
    if slen < 1.0e-6 {
      return None
    }
    let ux = Float::from_double(sx.to_double() / slen)
    let uy = Float::from_double(sy.to_double() / slen)
    // Miter length: dist / cos(half angle). Clamp to 4x so spikes stay local.
    let cos_half = (ux * n1.x * sign + uy * n1.y * sign).to_double()
    let denom = if cos_half.abs() < 0.25 { 0.25 } else { cos_half.abs() }
    let mut miter = dist.to_double() / denom
    let max_miter = (dist * (4.0 : Float)).to_double()
    if miter > max_miter {
      miter = max_miter
    }
    let limit = @tmath.min_f(cur.distance_to(prev), cur.distance_to(next)) * (0.5 : Float)
    let m = Float::from_double(miter)
    let clamped = if m > limit { limit } else { m }
    out.push({ x: cur.x + ux * clamped, y: cur.y + uy * clamped })
  }
  Some(out)
}

///|
// Build the analytic-AA mesh for a convex filled path. Returns None when the
// path is not a single closed convex contour, in which case the caller routes to
// the curve-tessellation (Fast-Path B) pipeline.
pub fn tessellate_convex_aa(
  path : Path,
  xform : Matrix3,
  prim_index? : UInt = (0 : UInt),
  feather? : Float = (0.5 : Float),
  tolerance? : Float = (0.25 : Float),
) -> ConvexAaMesh? {
  if path.fill_rule() != FillRule::NonZero || !path.is_convex() {
    return None
  }
  let contours = flatten_path_contours(path, xform, tolerance~)
  if contours.length() != 1 {
    return None
  }
  let (raw, closed) = contours[0]
  if !closed {
    return None
  }
  let pts : Array[Point] = []
  for p in raw {
    if pts.length() == 0 || p.distance_to(pts[pts.length() - 1]) > (1.0e-4 : Float) {
      pts.push(p)
    }
  }
  if pts.length() > 1 && pts[0].distance_to(pts[pts.length() - 1]) <= (1.0e-4 : Float) {
    let _ = pts.pop()
  }
  let n = pts.length()
  if n < 3 {
    return None
  }
  // `sign` makes both rings move along the same inward normal for either
  // orientation: +1 for counter-clockwise (interior left), -1 for clockwise.
  let ccw = poly_signed_area_d(pts) > 0.0
  let sign = if ccw { (1.0 : Float) } else { (-1.0 : Float) }
  let mut inner_opt = offset_convex_ring(pts, feather, sign)
  // Shrink the requested inset until the inner ring stays inside the polygon;
  // a very narrow shape ends up with interior == boundary, which still renders
  // correctly (the feather simply covers the whole width).
  let mut shrink = feather
  let mut tries = 0
  while tries < 4 {
    match inner_opt {
      Some(ring) => {
        let mut ok = true
        for p in ring {
          if !point_in_polygon(pts, p) {
            ok = false
          }
        }
        if ok {
          break
        }
        shrink = shrink * (0.5 : Float)
        inner_opt = offset_convex_ring(pts, shrink, sign)
      }
      None => {
        shrink = shrink * (0.5 : Float)
        inner_opt = offset_convex_ring(pts, shrink, sign)
      }
    }
    tries = tries + 1
  }
  let inner = match inner_opt {
    Some(ring) => ring
    None => pts
  }
  let outer = match offset_convex_ring(pts, feather, -sign) {
    Some(ring) => ring
    None => pts
  }
  let verts : Array[Float] = []
  let idx : Array[Int] = []
  // Interior fan around the centroid (always inside a convex polygon).
  let mut cx = (0.0 : Float)
  let mut cy = (0.0 : Float)
  for p in inner {
    cx = cx + p.x
    cy = cy + p.y
  }
  let inv_n = (1.0 : Float) / Float::from_int(n)
  cx = cx * inv_n
  cy = cy * inv_n
  let center_idx = 0
  let prim_f = Float::from_int(prim_index.reinterpret_as_int())
  verts.push(cx)
  verts.push(cy)
  verts.push((1.0 : Float))
  verts.push(prim_f)
  for p in inner {
    verts.push(p.x)
    verts.push(p.y)
    verts.push((1.0 : Float))
    verts.push(prim_f)
  }
  for i = 0; i < n; i = i + 1 {
    idx.push(center_idx)
    idx.push(1 + i)
    idx.push(1 + (i + 1) % n)
  }
  // Outer ring: coverage 0, one vertex per polygon vertex.
  let outer_base = 1 + n
  for p in outer {
    verts.push(p.x)
    verts.push(p.y)
    verts.push((0.0 : Float))
    verts.push(prim_f)
  }
  for i = 0; i < n; i = i + 1 {
    let a = 1 + i
    let b = 1 + (i + 1) % n
    let oa = outer_base + i
    let ob = outer_base + (i + 1) % n
    idx.push(a)
    idx.push(oa)
    idx.push(ob)
    idx.push(a)
    idx.push(ob)
    idx.push(b)
  }
  let bounds = match verts_bounds_4(verts) {
    Some(b) => b
    None => Rect::zero()
  }
  Some({
    vertices: verts,
    indices: idx,
    bounds,
    fringe_vertices: n,
  })
}

fn verts_bounds_4(verts : Array[Float]) -> Rect? {
  let n = verts.length()
  if n < 4 {
    return None
  }
  let mut min_x = verts[0]
  let mut min_y = verts[1]
  let mut max_x = verts[0]
  let mut max_y = verts[1]
  let mut i = 4
  while i + 1 < n {
    let x = verts[i]
    let y = verts[i + 1]
    if x < min_x { min_x = x }
    if x > max_x { max_x = x }
    if y < min_y { min_y = y }
    if y > max_y { max_y = y }
    i = i + 4
  }
  Some(Rect::new(min_x, min_y, max_x - min_x, max_y - min_y))
}

// --------------------------------------------------------------------------- //
// Fast-Path B: curve patches
//
// Each curved verb is packed into one 48-byte instance (4 control points +
// weight + kind). A pre-baked middle-out triangle template expands it in the
// vertex shader, so zooming only updates the transform, not the vertex data.
// --------------------------------------------------------------------------- //

///|
pub(all) struct CurvePatch {
  p0 : Point
  p1 : Point
  p2 : Point
  p3 : Point
  // Rational weight (1 for quad/cubic).
  weight : Float
  // 0 = quad, 1 = conic, 2 = cubic.
  kind : Int
}

///|
// Pack every curved verb of `path` into CurvePatch instances (in path order,
// in device space). Straight verbs are skipped: they are already exact.
pub fn pack_curve_patches(
  path : Path,
  xform : Matrix3,
  tolerance? : Float = (0.25 : Float),
) -> Array[CurvePatch] {
  let out : Array[CurvePatch] = []
  let mut pi = 0
  let mut vi = 0
  let mut cur = Point::zero()
  for v in path.verbs {
    match v {
      PathVerb::Move => {
        cur = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
      }
      PathVerb::Line => {
        cur = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
      }
      PathVerb::Quad => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        if wang_quad_segments(cur, c, e, tolerance) > 1 {
          out.push({ p0: cur, p1: c, p2: e, p3: e, weight: (1.0 : Float), kind: 0 })
        }
        cur = e
      }
      PathVerb::Conic => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        let w = path.weights[vi]
        if wang_conic_segments(cur, c, e, w, tolerance) > 1 {
          out.push({ p0: cur, p1: c, p2: e, p3: e, weight: w, kind: 1 })
        }
        cur = e
      }
      PathVerb::Cubic => {
        let c1 = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let c2 = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        let e = xform.map_point({ x: path.points[pi + 4], y: path.points[pi + 5] })
        pi = pi + 6
        if wang_cubic_segments(cur, c1, c2, e, tolerance) > 1 {
          out.push({ p0: cur, p1: c1, p2: c2, p3: e, weight: (1.0 : Float), kind: 2 })
        }
        cur = e
      }
      PathVerb::Close => {
        cur = Point::zero()
      }
    }
    vi = vi + 1
  }
  out
}

///|
// 12 floats (48 bytes) per instance, laid out for a `vec4`-based vertex shader:
// p0.xy p1.xy / p2.xy p3.xy / weight kind pad pad.
pub fn pack_curve_patch_floats(patches : Array[CurvePatch]) -> Array[Float] {
  let out : Array[Float] = []
  for p in patches {
    out.push(p.p0.x)
    out.push(p.p0.y)
    out.push(p.p1.x)
    out.push(p.p1.y)
    out.push(p.p2.x)
    out.push(p.p2.y)
    out.push(p.p3.x)
    out.push(p.p3.y)
    out.push(p.weight)
    out.push(Float::from_int(p.kind))
    out.push((0.0 : Float))
    out.push((0.0 : Float))
  }
  out
}

fn ribbon_quad_indices(out : Array[Int], lo : Int, hi : Int) -> Unit {
  let a0 = lo * 2
  let a1 = lo * 2 + 1
  let b0 = hi * 2
  let b1 = hi * 2 + 1
  out.push(a0)
  out.push(a1)
  out.push(b0)
  out.push(a1)
  out.push(b1)
  out.push(b0)
}

///|
// Full-quality ribbon index buffer for a patch tessellated into `segments`
// spans: 2 vertices (the two sides of the ribbon) per sample, `segments` quads.
pub fn curve_patch_ribbon_indices(segments : Int) -> Array[Int] {
  let out : Array[Int] = []
  for i = 0; i < segments; i = i + 1 {
    ribbon_quad_indices(out, i, i + 1)
  }
  out
}

///|
// Middle-out index buffer: spans are emitted coarse-to-fine by repeated
// bisection, so drawing a prefix of this buffer is a valid lower-LOD
// tessellation of the same patch. A consumer keeps one static buffer per patch
// class (max 32 spans) and picks the prefix by screen-space error.
pub fn middle_out_indices(segments : Int) -> Array[Int] {
  let out : Array[Int] = []
  if segments <= 1 {
    ribbon_quad_indices(out, 0, 1)
    return out
  }
  middle_out_split(out, 0, segments)
  out
}

fn middle_out_split(out : Array[Int], lo : Int, hi : Int) -> Unit {
  if hi - lo <= 1 {
    return
  }
  let mid = lo + (hi - lo) / 2
  ribbon_quad_indices(out, lo, mid)
  ribbon_quad_indices(out, mid, hi)
  middle_out_split(out, lo, mid)
  middle_out_split(out, mid, hi)
}

// --------------------------------------------------------------------------- //
// Hairline and stroke meshes
// --------------------------------------------------------------------------- //

///|
// True when a stroke must be rendered through the stencil dedup path: a
// translucent stroke that can overlap itself (a polyline corner, a self-crossing
// outline) would otherwise darken where two quads pile up.
pub fn stroke_needs_dedup(paint : Paint) -> Bool {
  paint.style != PaintStyle::Fill && paint.color.a < (1.0 : Float)
}

///|
// Hairline stroke: always `width` device pixels wide regardless of the CTM, so
// hairline borders stay crisp under zoom. Returns screen-space triangles.
pub fn tessellate_hairline(
  path : Path,
  xform : Matrix3,
  width? : Float = (1.0 : Float),
  tolerance? : Float = (0.25 : Float),
) -> Array[Float] {
  let contours = flatten_path_contours(path, xform, tolerance~)
  let out : Array[Float] = []
  let hw = @tmath.max_f((0.25 : Float), width * (0.5 : Float))
  for pair in contours {
    let (pts, closed) = pair
    let n = pts.length()
    if n < 2 {
      continue
    }
    let seg_count = if closed { n } else { n - 1 }
    for i = 0; i < seg_count; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      let nrm = match unit_normal(a, b) {
        Some(v) => v
        None => { x: (0.0 : Float), y: (0.0 : Float) }
      }
      let off = { x: nrm.x * hw, y: nrm.y * hw }
      push_quad_tris(
        out,
        a.add(off),
        b.add(off),
        b.sub(off),
        a.sub(off),
      )
    }
  }
  out
}

///|
pub(all) struct StrokeMesh {
  vertices : Array[Float]
  // Route through StencilOp::Replace + CompareOp::NotEqual before compositing.
  needs_stencil_dedup : Bool
  hairline : Bool
  aa_fringe : Bool
}

///|
// Stroke mesh with the routing flags the renderer needs. Hairline strokes ignore
// the width and keep a 1px device-space footprint; translucent self-overlapping
// strokes request stencil dedup.
pub fn tessellate_stroke_aa(
  path : Path,
  xform : Matrix3,
  paint : Paint,
  tolerance? : Float = (0.25 : Float),
) -> StrokeMesh {
  if paint.stroke_width <= (0.0 : Float) {
    return {
      vertices: tessellate_hairline(path, xform, tolerance~),
      needs_stencil_dedup: false,
      hairline: true,
      aa_fringe: paint.anti_alias,
    }
  }
  {
    vertices: tessellate_stroke(
      path,
      xform,
      paint.stroke_width,
      paint.stroke_cap,
      paint.stroke_join,
      paint.stroke_miter,
      tolerance~,
    ),
    needs_stencil_dedup: stroke_needs_dedup(paint),
    hairline: false,
    aa_fringe: paint.anti_alias,
  }
}

// --------------------------------------------------------------------------- //
// Fast-Path B geometry: fill patches and the static span template
//
// A patch is one instance; the template is a fixed vertex stream of `(t, role)`
// pairs. Every triangle is `(anchor, B(t_i), B(t_i+1))`, fanned from the
// contour's own start point, so summing the signed wedges over all patches of a
// contour reproduces that contour's winding. Straight verbs travel as degenerate
// cubics (and a `Close` as the closing chord), which keeps a single vertex
// shader path for every verb.
// --------------------------------------------------------------------------- //

///|
pub(all) struct FillPatch {
  p0 : Point
  p1 : Point
  p2 : Point
  p3 : Point
  // Rational weight; 1 for cubic patches.
  weight : Float
  // 0 = cubic, 1 = rational quadratic (conic).
  kind : Int
  // Contour start point, the fan apex for this patch.
  anchor : Point
}

///|
// Floats per instance: p0.xy p1.xy / p2.xy p3.xy / weight kind anchor.xy.
pub fn fill_patch_float_count() -> Int {
  12
}

///|
// Largest number of spans the static template covers. 32 keeps the template at
// 32 * 3 vertices (768 B) while a 4K-wide circle still flattens fine.
pub fn fill_patch_max_spans() -> Int {
  32
}

fn fill_patch_push(
  out : Array[FillPatch],
  p0 : Point,
  p1 : Point,
  p2 : Point,
  p3 : Point,
  weight : Float,
  kind : Int,
  anchor : Point,
) -> Unit {
  out.push({ p0, p1, p2, p3, weight, kind, anchor })
}

// A straight span as a cubic with the control points at the 1/3 and 2/3 marks.
fn fill_patch_push_line(
  out : Array[FillPatch],
  a : Point,
  b : Point,
  anchor : Point,
) -> Unit {
  if a.distance_to(b) < (1.0e-5 : Float) {
    return
  }
  let third = (1.0 : Float) / (3.0 : Float)
  let c1 = a.lerp(b, third)
  let c2 = a.lerp(b, third * (2.0 : Float))
  fill_patch_push(out, a, c1, c2, b, (1.0 : Float), 0, anchor)
}

///|
// Pack every verb of `path` (in device space) into fill patches. Unlike
// `pack_curve_patches`, nothing is skipped: the stencil pass needs the straight
// edges too, otherwise the contour would not close.
pub fn pack_fill_patches(
  path : Path,
  xform : Matrix3,
) -> Array[FillPatch] {
  let out : Array[FillPatch] = []
  let mut pi = 0
  let mut vi = 0
  let mut cur = Point::zero()
  let mut start = Point::zero()
  let mut anchor = Point::zero()
  let mut has_cur = false
  for v in path.verbs {
    match v {
      PathVerb::Move => {
        let p = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
        cur = p
        start = p
        anchor = p
        has_cur = true
      }
      PathVerb::Line => {
        let p = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        pi = pi + 2
        fill_patch_push_line(out, cur, p, anchor)
        cur = p
      }
      PathVerb::Quad => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        // Exact degree elevation: a quad is the cubic with these controls.
        let third = (1.0 : Float) / (3.0 : Float)
        let c1 = cur.lerp(c, third * (2.0 : Float))
        let c2 = e.lerp(c, third * (2.0 : Float))
        fill_patch_push(out, cur, c1, c2, e, (1.0 : Float), 0, anchor)
        cur = e
      }
      PathVerb::Conic => {
        let c = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let e = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        pi = pi + 4
        fill_patch_push(out, cur, c, e, e, path.weights[vi], 1, anchor)
        cur = e
      }
      PathVerb::Cubic => {
        let c1 = xform.map_point({ x: path.points[pi], y: path.points[pi + 1] })
        let c2 = xform.map_point({ x: path.points[pi + 2], y: path.points[pi + 3] })
        let e = xform.map_point({ x: path.points[pi + 4], y: path.points[pi + 5] })
        pi = pi + 6
        fill_patch_push(out, cur, c1, c2, e, (1.0 : Float), 0, anchor)
        cur = e
      }
      PathVerb::Close => {
        if has_cur {
          fill_patch_push_line(out, cur, start, anchor)
        }
        cur = start
      }
    }
    vi = vi + 1
  }
  out
}

///|
pub fn pack_fill_patch_floats(patches : Array[FillPatch]) -> Array[Float] {
  let out : Array[Float] = []
  for p in patches {
    out.push(p.p0.x)
    out.push(p.p0.y)
    out.push(p.p1.x)
    out.push(p.p1.y)
    out.push(p.p2.x)
    out.push(p.p2.y)
    out.push(p.p3.x)
    out.push(p.p3.y)
    out.push(p.weight)
    out.push(Float::from_int(p.kind))
    out.push(p.anchor.x)
    out.push(p.anchor.y)
  }
  out
}

///|
// Span count the whole batch is tessellated at: the maximum Wang estimate over
// its patches, clamped to the template capacity. Patches are curved differently,
// so the batch shares the finest count -- one template, one draw call.
pub fn fill_patch_spans(
  patches : Array[FillPatch],
  tolerance? : Float = (0.25 : Float),
) -> Int {
  let mut spans = 1
  for p in patches {
    let n = if p.kind == 1 {
      wang_conic_segments(p.p0, p.p1, p.p2, p.weight, tolerance)
    } else {
      wang_cubic_segments(p.p0, p.p1, p.p2, p.p3, tolerance)
    }
    if n > spans {
      spans = n
    }
  }
  if spans > fill_patch_max_spans() {
    fill_patch_max_spans()
  } else {
    spans
  }
}

///|
// Vertex count of the template for `spans`.
pub fn fill_patch_template_vertices(spans : Int) -> Int {
  spans * 3
}

///|
// Static template vertex stream for the curve-patch pipeline. For each of the
// `max_spans` slots it emits one triangle: an anchor vertex (`role = 0`, `t`
// ignored) followed by the two samples (`role = 1`) at *integer* indices
// `i` and `i + 1`.
//
// The shader multiplies the index by the push-constant `1 / spans` for the
// current draw, so this one stream serves every level of detail: drawing the
// first `spans * 3` vertices samples exactly `t = 0 .. spans/spans = 1`, never a
// fraction of the patch. Level of detail per batch comes from
// `fill_patch_spans` (Wang's formula).
pub fn fill_patch_template(max_spans : Int) -> Array[Float] {
  let n = if max_spans < 1 { 1 } else { max_spans }
  let out : Array[Float] = []
  for i = 0; i < n; i = i + 1 {
    // Anchor vertex: role 0, the index is ignored by the shader.
    out.push((0.0 : Float))
    out.push((0.0 : Float))
    out.push(Float::from_int(i))
    out.push((1.0 : Float))
    out.push(Float::from_int(i + 1))
    out.push((1.0 : Float))
  }
  out
}
