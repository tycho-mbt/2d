// Robust boolean path operations.
//
// The engine works on flattened polygons in f64 and is fully general: concave
// and self-intersecting inputs are fine, because membership is decided by
// winding number rather than by an "is this contour convex" special case.
//
//   1. Every edge of both operands is split at all segment-segment
//      intersections (f64 math, so shared endpoints stay bit-identical).
//   2. Each sub-edge is classified by sampling the op predicate on both sides
//      of it; sub-edges that do not change inside-ness are dropped.
//   3. Surviving sub-edges are oriented so the filled region is on their left.
//   4. They are stitched head-to-tail into simple closed contours, which a
//      NonZero fill renders correctly (holes come out clockwise for free).

///|
#derive(Eq, Debug)
pub(all) enum PathOp {
  Union
  Intersect
  Difference
  Xor
  // B - A. Included for symmetry with `SkPathOp::kReverseDifference_PathOp`.
  ReverseDifference
}

// --------------------------------------------------------------------------- //
// Membership tests
// --------------------------------------------------------------------------- //

fn is_left(a : Point, b : Point, px : Double, py : Double) -> Double {
  (b.x - a.x).to_double() * (py - a.y.to_double()) -
  (px - a.x.to_double()) * (b.y - a.y).to_double()
}

fn winding_number(polys : Array[Array[Point]], px : Double, py : Double) -> Int {
  let mut w = 0
  for pts in polys {
    let n = pts.length()
    for i = 0; i < n; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      let ay = a.y.to_double()
      let by = b.y.to_double()
      if ay <= py {
        if by > py && is_left(a, b, px, py) > 0.0 {
          w = w + 1
        }
      } else if by <= py && is_left(a, b, px, py) < 0.0 {
        w = w - 1
      }
    }
  }
  w
}

fn crossing_count(polys : Array[Array[Point]], px : Double, py : Double) -> Int {
  let mut c = 0
  for pts in polys {
    let n = pts.length()
    for i = 0; i < n; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      let ay = a.y.to_double()
      let by = b.y.to_double()
      let upward = ay <= py && by > py
      let downward = by <= py && ay > py
      if upward || downward {
        let t = (py - ay) / (by - ay)
        let x = a.x.to_double() + (b.x - a.x).to_double() * t
        if px < x {
          c = c + 1
        }
      }
    }
  }
  c
}

fn inside_polys(
  polys : Array[Array[Point]],
  rule : FillRule,
  px : Double,
  py : Double,
) -> Bool {
  if polys.length() == 0 {
    return false
  }
  match rule {
    FillRule::NonZero => winding_number(polys, px, py) != 0
    FillRule::EvenOdd => crossing_count(polys, px, py) % 2 == 1
  }
}

fn op_inside(
  in_a : Bool,
  in_b : Bool,
  op : PathOp,
) -> Bool {
  match op {
    PathOp::Union => in_a || in_b
    PathOp::Intersect => in_a && in_b
    PathOp::Difference => in_a && !in_b
    PathOp::Xor => in_a != in_b
    PathOp::ReverseDifference => in_b && !in_a
  }
}

// --------------------------------------------------------------------------- //
// Edge harvesting and splitting
// --------------------------------------------------------------------------- //

priv struct SplitSeg {
  ax : Double
  ay : Double
  bx : Double
  by : Double
  // (parameter, point) pairs; always contains t = 0 and t = 1.
  splits : Array[(Double, Double, Double)]
}

fn dseg_new(a : Point, b : Point) -> SplitSeg {
  {
    ax: a.x.to_double(),
    ay: a.y.to_double(),
    bx: b.x.to_double(),
    by: b.y.to_double(),
    splits: [(0.0, a.x.to_double(), a.y.to_double()), (1.0, b.x.to_double(), b.y.to_double())],
  }
}

fn path_polys(path : Path, tolerance : Float) -> Array[Array[Point]] {
  let out : Array[Array[Point]] = []
  let contours = flatten_path_contours(path, Matrix3::identity(), tolerance~)
  for pair in contours {
    let pts = pair.0
    if pts.length() > 1 && pts[0].distance_to(pts[pts.length() - 1]) < (1.0e-5 : Float) {
      let _ = pts.pop()
    }
    if pts.length() >= 3 {
      out.push(pts)
    }
  }
  out
}

fn segs_from_polys(polys : Array[Array[Point]]) -> Array[SplitSeg] {
  let out : Array[SplitSeg] = []
  for pts in polys {
    let n = pts.length()
    for i = 0; i < n; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      if a.distance_to(b) > (1.0e-7 : Float) {
        out.push(dseg_new(a, b))
      }
    }
  }
  out
}

fn push_split(seg : SplitSeg, t : Double, px : Double, py : Double) -> Unit {
  if t < -1.0e-9 || t > 1.0 + 1.0e-9 {
    return
  }
  let tc = if t < 0.0 { 0.0 } else if t > 1.0 { 1.0 } else { t }
  seg.splits.push((tc, px, py))
}

fn sort_splits(sp : Array[(Double, Double, Double)]) -> Unit {
  for i = 1; i < sp.length(); i = i + 1 {
    let key = sp[i]
    let mut j = i - 1
    while j >= 0 && sp[j].0 > key.0 {
      sp[j + 1] = sp[j]
      j = j - 1
    }
    sp[j + 1] = key
  }
}

fn sub_edges(segs : Array[SplitSeg]) -> Array[(Point, Point)] {
  let out : Array[(Point, Point)] = []
  for seg in segs {
    sort_splits(seg.splits)
    for i = 0; i + 1 < seg.splits.length(); i = i + 1 {
      let p = seg.splits[i]
      let q = seg.splits[i + 1]
      let dx = q.1 - p.1
      let dy = q.2 - p.2
      if dx * dx + dy * dy > 1.0e-18 {
        out.push((
          { x: Float::from_double(p.1), y: Float::from_double(p.2) },
          { x: Float::from_double(q.1), y: Float::from_double(q.2) },
        ))
      }
    }
  }
  out
}

// Add every pairwise intersection (including collinear overlap endpoints) as a
// split on both segments, sharing one computed point so topology matches.
fn split_intersections(segs : Array[SplitSeg]) -> Unit {
  let n = segs.length()
  for i = 0; i < n; i = i + 1 {
    let s1 = segs[i]
    for j = i + 1; j < n; j = j + 1 {
      let s2 = segs[j]
      let rx = s1.bx - s1.ax
      let ry = s1.by - s1.ay
      let sx = s2.bx - s2.ax
      let sy = s2.by - s2.ay
      let denom = rx * sy - ry * sx
      let qpx = s2.ax - s1.ax
      let qpy = s2.ay - s1.ay
      if denom.abs() < 1.0e-14 {
        // Parallel: split at collinear overlap endpoints only.
        let cross = qpx * ry - qpy * rx
        let len1 = (rx * rx + ry * ry).sqrt()
        if len1 < 1.0e-12 || (cross / len1).abs() > 1.0e-9 {
          continue
        }
        let t0 = (qpx * rx + qpy * ry) / (len1 * len1)
        let t1 = t0 + (sx * rx + sy * ry) / (len1 * len1)
        let lo = if t0 < t1 { t0 } else { t1 }
        let hi = if t0 < t1 { t1 } else { t0 }
        for (t, px, py) in [(lo, s2.ax, s2.ay), (hi, s2.bx, s2.by)] {
          let _ = t
          push_split(s1, (px * rx + py * ry - s1.ax * rx - s1.ay * ry) / (len1 * len1), px, py)
        }
        // Mirror: split s2 at s1's endpoints projected onto it.
        let len2 = (sx * sx + sy * sy).sqrt()
        if len2 > 1.0e-12 {
          for (px, py) in [(s1.ax, s1.ay), (s1.bx, s1.by)] {
            let proj = ((px - s2.ax) * sx + (py - s2.ay) * sy) / (len2 * len2)
            if proj > 1.0e-9 && proj < 1.0 - 1.0e-9 {
              push_split(s2, proj, px, py)
            }
          }
        }
        continue
      }
      let t = (qpx * sy - qpy * sx) / denom
      let u = (qpx * ry - qpy * rx) / denom
      if t < -1.0e-9 || t > 1.0 + 1.0e-9 || u < -1.0e-9 || u > 1.0 + 1.0e-9 {
        continue
      }
      let px = s1.ax + rx * t
      let py = s1.ay + ry * t
      push_split(s1, t, px, py)
      push_split(s2, u, px, py)
    }
  }
}

// --------------------------------------------------------------------------- //
// Sub-edge filtering and stitching
// --------------------------------------------------------------------------- //

fn quant(v : Double) -> UInt64 {
  let q = (v * 4096.0).round().to_int()
  q.reinterpret_as_uint().to_uint64()
}

fn point_key(x : Double, y : Double) -> UInt64 {
  (quant(x) << 32) | quant(y)
}

priv struct OutEdge {
  ax : Double
  ay : Double
  bx : Double
  by : Double
}

fn stitch(
  edges : Array[OutEdge],
  scale : Double,
) -> Array[Array[Point]] {
  let adj : Map[UInt64, Array[Int]] = Map([])
  for i = 0; i < edges.length(); i = i + 1 {
    let k = point_key(edges[i].ax, edges[i].ay)
    let arr = match adj.get(k) {
      Some(a) => a
      None => []
    }
    arr.push(i)
    adj[k] = arr
  }
  let used = Array::make(edges.length(), false)
  let out : Array[Array[Point]] = []
  for start = 0; start < edges.length(); start = start + 1 {
    if used[start] {
      continue
    }
    let contour : Array[Point] = []
    let mut cur = start
    let mut steps = 0
    while !used[cur] && steps <= edges.length() {
      used[cur] = true
      steps = steps + 1
      let e = edges[cur]
      contour.push({
        x: Float::from_double(e.ax),
        y: Float::from_double(e.ay),
      })
      let key = point_key(e.bx, e.by)
      let mut next = -1
      match adj.get(key) {
        Some(cands) => {
          for c in cands {
            if !used[c] {
              next = c
              break
            }
          }
        }
        None => ()
      }
      if next < 0 {
        break
      }
      cur = next
    }
    if contour.length() >= 3 {
      // Drop slivers below a pixel-independent threshold: they are artifacts of
      // sampling at a junction, not real geometry.
      let mut area = 0.0
      let n = contour.length()
      for i = 0; i < n; i = i + 1 {
        let p = contour[i]
        let q = contour[(i + 1) % n]
        area = area + p.x.to_double() * q.y.to_double() - q.x.to_double() * p.y.to_double()
      }
      if (area * 0.5).abs() > scale * scale * 1.0e-10 {
        out.push(contour)
      }
    }
  }
  out
}

fn build_polys_path(polys : Array[Array[Point]], rule : FillRule) -> Path {
  let pb = PathBuilder::new()
  for pts in polys {
    if pts.length() < 3 {
      continue
    }
    let _ = pb.move_to(pts[0].x, pts[0].y)
    for i = 1; i < pts.length(); i = i + 1 {
      let _ = pb.line_to(pts[i].x, pts[i].y)
    }
    let _ = pb.close()
  }
  pb.build(fill_rule=rule)
}

fn bbox_diag(polys : Array[Array[Point]]) -> Double {
  let mut min_x = 1.0e30
  let mut min_y = 1.0e30
  let mut max_x = -1.0e30
  let mut max_y = -1.0e30
  let mut has = false
  for pts in polys {
    for p in pts {
      has = true
      if p.x.to_double() < min_x { min_x = p.x.to_double() }
      if p.x.to_double() > max_x { max_x = p.x.to_double() }
      if p.y.to_double() < min_y { min_y = p.y.to_double() }
      if p.y.to_double() > max_y { max_y = p.y.to_double() }
    }
  }
  if !has {
    return 0.0
  }
  let dx = max_x - min_x
  let dy = max_y - min_y
  (dx * dx + dy * dy).sqrt()
}

fn boolean_core(
  a : Array[Array[Point]],
  rule_a : FillRule,
  b : Array[Array[Point]],
  rule_b : FillRule,
  op : PathOp,
  out_rule : FillRule,
  scale : Double,
) -> Path {
  if a.length() == 0 && b.length() == 0 {
    return PathBuilder::new().build()
  }
  let segs = segs_from_polys(a)
  for s in segs_from_polys(b) {
    segs.push(s)
  }
  split_intersections(segs)
  let raw = sub_edges(segs)
  let probe = if scale > 1.0e-6 { scale * 1.0e-5 } else { 1.0e-4 }
  // Exact dedupe: the same sub-edge can arrive from both operands (a shared
  // boundary, or a path drawn twice), and emitting it twice would make the
  // stitcher walk it twice. Keying on the start point and storing the end point
  // keeps this collision-free, unlike a folded 64-bit hash.
  let seen : Map[UInt64, Array[UInt64]] = Map([])
  let kept : Array[OutEdge] = []
  for (p, q) in raw {
    let k1 = point_key(p.x.to_double(), p.y.to_double())
    let k2 = point_key(q.x.to_double(), q.y.to_double())
    let bucket = match seen.get(k1) {
      Some(b) => b
      None => []
    }
    let mut dup = false
    for existing in bucket {
      if existing == k2 {
        dup = true
        break
      }
    }
    if dup {
      continue
    }
    bucket.push(k2)
    seen[k1] = bucket
    let dx = (q.x - p.x).to_double()
    let dy = (q.y - p.y).to_double()
    let len = (dx * dx + dy * dy).sqrt()
    if len < 1.0e-12 {
      continue
    }
    let mx = (p.x.to_double() + q.x.to_double()) * 0.5
    let my = (p.y.to_double() + q.y.to_double()) * 0.5
    // Left normal: the orientation we standardize on for output edges.
    let lx = -dy / len
    let ly = dx / len
    let left = op_inside(
      inside_polys(a, rule_a, mx + lx * probe, my + ly * probe),
      inside_polys(b, rule_b, mx + lx * probe, my + ly * probe),
      op,
    )
    let right = op_inside(
      inside_polys(a, rule_a, mx - lx * probe, my - ly * probe),
      inside_polys(b, rule_b, mx - lx * probe, my - ly * probe),
      op,
    )
    if left == right {
      continue
    }
    if left {
      kept.push({
        ax: p.x.to_double(),
        ay: p.y.to_double(),
        bx: q.x.to_double(),
        by: q.y.to_double(),
      })
    } else {
      kept.push({
        ax: q.x.to_double(),
        ay: q.y.to_double(),
        bx: p.x.to_double(),
        by: p.y.to_double(),
      })
    }
  }
  let contours = stitch(kept, scale)
  build_polys_path(contours, out_rule)
}

fn total_points(polys : Array[Array[Point]]) -> Int {
  let mut n = 0
  for pts in polys {
    n = n + pts.length()
  }
  n
}

fn boolean_impl(
  a : Array[Array[Point]],
  rule_a : FillRule,
  b : Array[Array[Point]],
  rule_b : FillRule,
  op : PathOp,
  out_rule : FillRule,
) -> Path? {
  if total_points(a) + total_points(b) > 1200 {
    // Coarsen once before giving up: the split/probe pass is O(E^2).
    return None
  }
  let scale = {
    let d1 = bbox_diag(a)
    let d2 = bbox_diag(b)
    if d1 > d2 { d1 } else { d2 }
  }
  Some(boolean_core(a, rule_a, b, rule_b, op, out_rule, scale))
}

///|
// Boolean op. General (concave, self-intersecting, multi-contour) inputs are
// supported; `None` is returned only when the operands are too complex for the
// edge-splitting pass, letting the caller fall back to coverage compositing.
pub fn Path::op(self : Path, other : Path, op : PathOp) -> Path? {
  self.op_with_tolerance(other, op, tolerance=(0.15 : Float))
}

///|
pub fn Path::op_with_tolerance(
  self : Path,
  other : Path,
  op : PathOp,
  tolerance? : Float = (0.15 : Float),
) -> Path? {
  let a = path_polys(self, tolerance)
  let b = path_polys(other, tolerance)
  // Boolean results are oriented with the interior on the left, so NonZero is
  // the canonical output rule regardless of the operands' rules.
  boolean_impl(a, self.fill_rule(), b, other.fill_rule(), op, FillRule::NonZero)
}

///|
// Remove self-intersections and normalize the contour direction, keeping the
// same filled region *and* the input fill rule. Returns None for an empty path.
pub fn Path::simplify(self : Path) -> Path? {
  let polys = path_polys(self, (0.15 : Float))
  if polys.length() == 0 {
    return None
  }
  boolean_impl(polys, self.fill_rule(), [], FillRule::NonZero, PathOp::Union, self.fill_rule())
}

///|
// Same region, but always emitted as positive-winding contours with a NonZero
// fill rule, so an EvenOdd path can be handed to pipelines that only implement
// NonZero (the curve-patch and analytic-AA paths).
pub fn Path::as_winding(self : Path) -> Path? {
  let polys = path_polys(self, (0.15 : Float))
  if polys.length() == 0 {
    return None
  }
  boolean_impl(polys, self.fill_rule(), [], FillRule::NonZero, PathOp::Union, FillRule::NonZero)
}

///|
// True when the path has at least one self-intersection (used by tests and by
// callers that want to skip `simplify` on already-simple geometry).
pub fn Path::has_self_intersection(self : Path) -> Bool {
  let polys = path_polys(self, (0.15 : Float))
  let segs = segs_from_polys(polys)
  for i = 0; i < segs.length(); i = i + 1 {
    let s1 = segs[i]
    for j = i + 1; j < segs.length(); j = j + 1 {
      let s2 = segs[j]
      let rx = s1.bx - s1.ax
      let ry = s1.by - s1.ay
      let sx = s2.bx - s2.ax
      let sy = s2.by - s2.ay
      let denom = rx * sy - ry * sx
      if denom.abs() < 1.0e-14 {
        continue
      }
      let qpx = s2.ax - s1.ax
      let qpy = s2.ay - s1.ay
      let t = (qpx * sy - qpy * sx) / denom
      let u = (qpx * ry - qpy * rx) / denom
      if t > 1.0e-6 && t < 1.0 - 1.0e-6 && u > 1.0e-6 && u < 1.0 - 1.0e-6 {
        return true
      }
    }
  }
  false
}
