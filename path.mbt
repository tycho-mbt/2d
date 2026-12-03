// Vector path builder and immutable cached Path (inspired by SkPathBuilder / SkPath).

///|
#derive(Eq, Debug)
pub(all) enum FillRule {
  NonZero
  EvenOdd
}

///|
// Path verbs. `Conic` is a rational quadratic: the control points are stored in
// the shared point array and its weight lives in the parallel `weights` array,
// so an arc stays a single exact segment instead of being baked into a chain of
// quads at build time.
#derive(Eq, Debug)
pub(all) enum PathVerb {
  Move
  Line
  Quad
  Conic
  Cubic
  Close
}

///|
// Cached verdict of the convexity test. `Unknown` means "not computed yet" and
// is also what an open, empty, or multi-contour path reports.
#derive(Eq, Debug)
pub(all) enum PathConvexity {
  Unknown
  Convex
  Concave
}

///|
let g_next_path_id : Ref[UInt64] = Ref((1 : UInt64))

///|
fn alloc_path_id() -> UInt64 {
  let id = g_next_path_id.val
  g_next_path_id.val = id + (1 : UInt64)
  id
}

///|
let g_next_path_revision : Ref[Int] = Ref(1)

///|
fn alloc_path_revision() -> Int {
  let r = g_next_path_revision.val
  g_next_path_revision.val = r + 1
  r
}

///|
pub struct Path {
  priv id : UInt64
  priv revision : Int
  priv bounds : Rect
  priv fill_rule : FillRule
  priv verbs : FixedArray[PathVerb]
  priv points : FixedArray[Float]
  // One weight per verb (1.0 for everything except `Conic`), so verb order and
  // weight order agree and no extra index bookkeeping is needed.
  priv weights : FixedArray[Float]
  // Lazily computed convexity, invalidated by construction (every Path value is
  // immutable apart from this memo).
  priv mut convexity_cache : PathConvexity
  priv mut convexity_valid : Bool
}

///|
pub fn Path::id(self : Path) -> UInt64 {
  self.id
}

///|
// Monotonic revision, useful for invalidating geometry caches when a path is
// rebuilt or transformed.
pub fn Path::revision(self : Path) -> Int {
  self.revision
}

///|
pub fn Path::bounds(self : Path) -> Rect {
  self.bounds
}

///|
pub fn Path::fill_rule(self : Path) -> FillRule {
  self.fill_rule
}

///|
pub fn Path::is_empty(self : Path) -> Bool {
  self.verbs.length() == 0
}

///|
pub struct PathBuilder {
  priv verbs : Array[PathVerb]
  priv points : Array[Float]
  // Weights of the `Conic` verbs, in the order they were appended. `build`
  // scatters them back into one weight per verb.
  priv conic_weights : Array[Float]
  priv mut has_pts : Bool
  priv mut min_x : Float
  priv mut min_y : Float
  priv mut max_x : Float
  priv mut max_y : Float
  priv mut cur_x : Float
  priv mut cur_y : Float
  priv mut start_x : Float
  priv mut start_y : Float
  priv mut has_cur : Bool
}

///|
pub fn PathBuilder::new() -> PathBuilder {
  {
    verbs: [],
    points: [],
    conic_weights: [],
    has_pts: false,
    min_x: (0.0 : Float),
    min_y: (0.0 : Float),
    max_x: (0.0 : Float),
    max_y: (0.0 : Float),
    cur_x: (0.0 : Float),
    cur_y: (0.0 : Float),
    start_x: (0.0 : Float),
    start_y: (0.0 : Float),
    has_cur: false,
  }
}

///|
pub fn PathBuilder::current_point(self : PathBuilder) -> Point? {
  if self.has_cur {
    Some({ x: self.cur_x, y: self.cur_y })
  } else {
    None
  }
}

///|
fn PathBuilder::record_pt(self : PathBuilder, x : Float, y : Float) -> Unit {
  if !self.has_pts {
    self.has_pts = true
    self.min_x = x
    self.max_x = x
    self.min_y = y
    self.max_y = y
  } else {
    if x < self.min_x { self.min_x = x }
    if x > self.max_x { self.max_x = x }
    if y < self.min_y { self.min_y = y }
    if y > self.max_y { self.max_y = y }
  }
  self.points.push(x)
  self.points.push(y)
}

///|
pub fn PathBuilder::move_to(self : PathBuilder, x : Float, y : Float) -> PathBuilder {
  self.verbs.push(PathVerb::Move)
  self.record_pt(x, y)
  self.cur_x = x
  self.cur_y = y
  self.start_x = x
  self.start_y = y
  self.has_cur = true
  self
}

///|
pub fn PathBuilder::line_to(self : PathBuilder, x : Float, y : Float) -> PathBuilder {
  if self.verbs.length() == 0 {
    let _ = self.move_to(x, y)
    return self
  }
  self.verbs.push(PathVerb::Line)
  self.record_pt(x, y)
  self.cur_x = x
  self.cur_y = y
  self.has_cur = true
  self
}

///|
pub fn PathBuilder::quad_to(
  self : PathBuilder,
  cx : Float,
  cy : Float,
  x : Float,
  y : Float,
) -> PathBuilder {
  if self.verbs.length() == 0 {
    let _ = self.move_to((0.0 : Float), (0.0 : Float))
  }
  self.verbs.push(PathVerb::Quad)
  self.record_pt(cx, cy)
  self.record_pt(x, y)
  self.cur_x = x
  self.cur_y = y
  self.has_cur = true
  self
}

///|
pub fn PathBuilder::cubic_to(
  self : PathBuilder,
  c1x : Float,
  c1y : Float,
  c2x : Float,
  c2y : Float,
  x : Float,
  y : Float,
) -> PathBuilder {
  if self.verbs.length() == 0 {
    let _ = self.move_to((0.0 : Float), (0.0 : Float))
  }
  self.verbs.push(PathVerb::Cubic)
  self.record_pt(c1x, c1y)
  self.record_pt(c2x, c2y)
  self.record_pt(x, y)
  self.cur_x = x
  self.cur_y = y
  self.has_cur = true
  self
}

///|
pub fn PathBuilder::close(self : PathBuilder) -> PathBuilder {
  self.verbs.push(PathVerb::Close)
  if self.has_cur {
    self.cur_x = self.start_x
    self.cur_y = self.start_y
  }
  self
}

///|
pub fn PathBuilder::add_rect(self : PathBuilder, r : Rect) -> PathBuilder {
  if r.is_empty() {
    return self
  }
  let _ = self.move_to(r.x, r.y)
  let _ = self.line_to(r.right(), r.y)
  let _ = self.line_to(r.right(), r.bottom())
  let _ = self.line_to(r.x, r.bottom())
  self.close()
}

///|
pub fn PathBuilder::add_rrect(self : PathBuilder, rr : RRect) -> PathBuilder {
  let r = rr.rect
  if r.is_empty() {
    return self
  }
  if rr.is_rect() {
    return self.add_rect(r)
  }
  let hw = r.width * (0.5 : Float)
  let hh = r.height * (0.5 : Float)
  let lim = @tmath.min_f(hw, hh)
  let tlx = @tmath.min_f(rr.tl, lim)
  let tly = @tmath.min_f(rr.tl_y, lim)
  let trx = @tmath.min_f(rr.tr, lim)
  let tr_y = @tmath.min_f(rr.tr_y, lim)
  let brx = @tmath.min_f(rr.br, lim)
  let br_y = @tmath.min_f(rr.br_y, lim)
  let blx = @tmath.min_f(rr.bl, lim)
  let bly = @tmath.min_f(rr.bl_y, lim)
  let k = (0.55228475 : Float) // 4/3 * (sqrt(2) - 1)
  let x0 = r.x
  let y0 = r.y
  let x1 = r.right()
  let y1 = r.bottom()
  let _ = self.move_to(x0 + tlx, y0)
  let _ = self.line_to(x1 - trx, y0)
  if trx > (0.0 : Float) && tr_y > (0.0 : Float) {
    let _ = self.cubic_to(x1 - trx * (1.0 - k), y0, x1, y0 + tr_y * (1.0 - k), x1, y0 + tr_y)
  }
  let _ = self.line_to(x1, y1 - br_y)
  if brx > (0.0 : Float) && br_y > (0.0 : Float) {
    let _ = self.cubic_to(x1, y1 - br_y * (1.0 - k), x1 - brx * (1.0 - k), y1, x1 - brx, y1)
  }
  let _ = self.line_to(x0 + blx, y1)
  if blx > (0.0 : Float) && bly > (0.0 : Float) {
    let _ = self.cubic_to(x0 + blx * (1.0 - k), y1, x0, y1 - bly * (1.0 - k), x0, y1 - bly)
  }
  let _ = self.line_to(x0, y0 + tly)
  if tlx > (0.0 : Float) && tly > (0.0 : Float) {
    let _ = self.cubic_to(x0, y0 + tly * (1.0 - k), x0 + tlx * (1.0 - k), y0, x0 + tlx, y0)
  }
  self.close()
}

///|
pub fn PathBuilder::add_oval(self : PathBuilder, r : Rect) -> PathBuilder {
  if r.is_empty() {
    return self
  }
  let cx = r.x + r.width * (0.5 : Float)
  let cy = r.y + r.height * (0.5 : Float)
  let rx = r.width * (0.5 : Float)
  let ry = r.height * (0.5 : Float)
  let kx = rx * (0.55228475 : Float)
  let ky = ry * (0.55228475 : Float)
  let _ = self.move_to(cx, r.y)
  let _ = self.cubic_to(cx + kx, r.y, r.right(), cy - ky, r.right(), cy)
  let _ = self.cubic_to(r.right(), cy + ky, cx + kx, r.bottom(), cx, r.bottom())
  let _ = self.cubic_to(cx - kx, r.bottom(), r.x, cy + ky, r.x, cy)
  let _ = self.cubic_to(r.x, cy - ky, cx - kx, r.y, cx, r.y)
  self.close()
}

///|
pub fn PathBuilder::add_circle(
  self : PathBuilder,
  cx : Float,
  cy : Float,
  radius : Float,
) -> PathBuilder {
  if radius <= (0.0 : Float) {
    return self
  }
  self.add_oval(
    Rect::new(cx - radius, cy - radius, radius * (2.0 : Float), radius * (2.0 : Float)),
  )
}

///|
pub fn PathBuilder::build(
  self : PathBuilder,
  fill_rule? : FillRule = FillRule::NonZero,
) -> Path {
  let bounds = if self.has_pts {
    Rect::from_ltrb(self.min_x, self.min_y, self.max_x, self.max_y)
  } else {
    Rect::zero()
  }
  let n = self.verbs.length()
  let weights = FixedArray::make(n, (1.0 : Float))
  let mut ci = 0
  for i = 0; i < n; i = i + 1 {
    if self.verbs[i] == PathVerb::Conic {
      if ci < self.conic_weights.length() {
        weights[i] = self.conic_weights[ci]
      }
      ci = ci + 1
    }
  }
  {
    id: alloc_path_id(),
    revision: alloc_path_revision(),
    bounds,
    fill_rule,
    verbs: FixedArray::makei(n, fn(i) { self.verbs[i] }),
    points: FixedArray::makei(self.points.length(), fn(i) { self.points[i] }),
    weights,
    convexity_cache: PathConvexity::Unknown,
    convexity_valid: false,
  }
}

///|
const PI_F : Float = 3.141592653589793

///|
// Append an elliptical arc from `start_degrees` sweeping `sweep_degrees`.
// The arc is approximated by cubic Béziers (<= 90 degrees per segment).
pub fn PathBuilder::arc_to(
  self : PathBuilder,
  rect : Rect,
  start_degrees : Float,
  sweep_degrees : Float,
  force_move? : Bool = false,
) -> PathBuilder {
  if rect.is_empty() {
    return self
  }
  let sweep = if sweep_degrees > (360.0 : Float) {
    (360.0 : Float)
  } else if sweep_degrees < (-360.0 : Float) {
    (-360.0 : Float)
  } else {
    sweep_degrees
  }
  if @tmath.abs_f(sweep) < (1.0e-4 : Float) {
    return self
  }
  let cx = rect.x + rect.width * (0.5 : Float)
  let cy = rect.y + rect.height * (0.5 : Float)
  let rx = rect.width * (0.5 : Float)
  let ry = rect.height * (0.5 : Float)
  let a0 = start_degrees * (PI_F / (180.0 : Float))
  let a1 = a0 + sweep * (PI_F / (180.0 : Float))
  let p0x = cx + rx * @tmath.cos(a0)
  let p0y = cy + ry * @tmath.sin(a0)
  if force_move || !self.has_cur {
    let _ = self.move_to(p0x, p0y)
  } else {
    let _ = self.line_to(p0x, p0y)
  }
  let span = @tmath.abs_f(a1 - a0)
  let mut n_seg = (span / (PI_F * (0.5 : Float))).to_int()
  if Float::from_int(n_seg) * (PI_F * (0.5 : Float)) < span {
    n_seg = n_seg + 1
  }
  if n_seg < 1 {
    n_seg = 1
  }
  let delta = (a1 - a0) / Float::from_int(n_seg)
  let mut t0 = a0
  for _i = 0; _i < n_seg; _i = _i + 1 {
    let t1 = t0 + delta
    let k = ((4.0 : Float) / (3.0 : Float)) * @tmath.tan(delta * (0.25 : Float))
    let c1x = cx + rx * (@tmath.cos(t0) - k * @tmath.sin(t0))
    let c1y = cy + ry * (@tmath.sin(t0) + k * @tmath.cos(t0))
    let c2x = cx + rx * (@tmath.cos(t1) + k * @tmath.sin(t1))
    let c2y = cy + ry * (@tmath.sin(t1) - k * @tmath.cos(t1))
    let px = cx + rx * @tmath.cos(t1)
    let py = cy + ry * @tmath.sin(t1)
    let _ = self.cubic_to(c1x, c1y, c2x, c2y, px, py)
    t0 = t1
  }
  self
}

///|
// Convenience: arc that closes itself for a full ellipse.
pub fn PathBuilder::add_arc(
  self : PathBuilder,
  rect : Rect,
  start_degrees : Float,
  sweep_degrees : Float,
) -> PathBuilder {
  let _ = self.arc_to(rect, start_degrees, sweep_degrees, force_move=true)
  if @tmath.abs_f(sweep_degrees) >= (359.999 : Float) {
    self.close()
  } else {
    self
  }
}

///|
// Rational quadratic (conic) segment: `P0 -> (cx, cy) -> (x, y)` with `weight`.
// Kept as a native verb; flattening and SVG export decide later how finely to
// evaluate it, which is what stops the arc from turning into a polyline when a
// large zoom factor is applied.
pub fn PathBuilder::conic_to(
  self : PathBuilder,
  cx : Float,
  cy : Float,
  x : Float,
  y : Float,
  weight : Float,
) -> PathBuilder {
  if self.verbs.length() == 0 {
    let _ = self.move_to((0.0 : Float), (0.0 : Float))
  }
  self.verbs.push(PathVerb::Conic)
  self.conic_weights.push(@tmath.max_f((0.0 : Float), weight))
  self.record_pt(cx, cy)
  self.record_pt(x, y)
  self.cur_x = x
  self.cur_y = y
  self.has_cur = true
  self
}

///|
pub fn PathBuilder::add_path(self : PathBuilder, other : Path) -> PathBuilder {
  self.add_path_translated(other, (0.0 : Float), (0.0 : Float))
}

///|
pub fn PathBuilder::add_path_translated(
  self : PathBuilder,
  other : Path,
  dx : Float,
  dy : Float,
) -> PathBuilder {
  let mut pi = 0
  let mut vi = 0
  for v in other.verbs {
    match v {
      PathVerb::Move => {
        let x = other.points[pi] + dx
        let y = other.points[pi + 1] + dy
        pi = pi + 2
        let _ = self.move_to(x, y)
      }
      PathVerb::Line => {
        let x = other.points[pi] + dx
        let y = other.points[pi + 1] + dy
        pi = pi + 2
        let _ = self.line_to(x, y)
      }
      PathVerb::Quad => {
        let cx = other.points[pi] + dx
        let cy = other.points[pi + 1] + dy
        let x = other.points[pi + 2] + dx
        let y = other.points[pi + 3] + dy
        pi = pi + 4
        let _ = self.quad_to(cx, cy, x, y)
      }
      PathVerb::Conic => {
        let cx = other.points[pi] + dx
        let cy = other.points[pi + 1] + dy
        let x = other.points[pi + 2] + dx
        let y = other.points[pi + 3] + dy
        pi = pi + 4
        let _ = self.conic_to(cx, cy, x, y, other.weights[vi])
      }
      PathVerb::Cubic => {
        let c1x = other.points[pi] + dx
        let c1y = other.points[pi + 1] + dy
        let c2x = other.points[pi + 2] + dx
        let c2y = other.points[pi + 3] + dy
        let x = other.points[pi + 4] + dx
        let y = other.points[pi + 5] + dy
        pi = pi + 6
        let _ = self.cubic_to(c1x, c1y, c2x, c2y, x, y)
      }
      PathVerb::Close => {
        let _ = self.close()
      }
    }
    vi = vi + 1
  }
  self
}

///|
pub fn Path::transform(self : Path, m : Matrix3) -> Path {
  let n = self.points.length()
  let pts = FixedArray::make(n, (0.0 : Float))
  let mut i = 0
  while i + 1 < n {
    let p = m.map_point({ x: self.points[i], y: self.points[i + 1] })
    pts[i] = p.x
    pts[i + 1] = p.y
    i = i + 2
  }
  {
    id: alloc_path_id(),
    revision: alloc_path_revision(),
    bounds: m.map_rect(self.bounds),
    fill_rule: self.fill_rule,
    verbs: self.verbs,
    points: pts,
    weights: self.weights,
    convexity_cache: PathConvexity::Unknown,
    convexity_valid: false,
  }
}

///|
pub fn Path::translated(self : Path, dx : Float, dy : Float) -> Path {
  self.transform(Matrix3::translate(dx, dy))
}

///|
// Tight bounds of the flattened geometry (curve extrema included).
pub fn Path::compute_tight_bounds(
  self : Path,
  tolerance? : Float = (0.25 : Float),
) -> Rect {
  let contours = flatten_path_contours(self, Matrix3::identity(), tolerance~)
  let mut has = false
  let mut min_x = (0.0 : Float)
  let mut min_y = (0.0 : Float)
  let mut max_x = (0.0 : Float)
  let mut max_y = (0.0 : Float)
  for pair in contours {
    for p in pair.0 {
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
  }
  if !has {
    Rect::zero()
  } else {
    Rect::from_ltrb(min_x, min_y, max_x, max_y)
  }
}

///|
pub fn Path::contains(
  self : Path,
  x : Float,
  y : Float,
  fill_rule? : FillRule,
) -> Bool {
  let rule = match fill_rule {
    Some(r) => r
    None => self.fill_rule
  }
  let contours = flatten_path_contours(
    self,
    Matrix3::identity(),
    tolerance=(0.2 : Float),
  )
  let mut winding = 0
  let mut crossings = 0
  for pair in contours {
    let pts = pair.0
    let n = pts.length()
    if n < 2 {
      continue
    }
    for i = 0; i < n; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      if a.y <= y {
        if b.y > y {
          let cross = (b.x - a.x) * (y - a.y) - (x - a.x) * (b.y - a.y)
          if cross > (0.0 : Float) {
            winding = winding + 1
            crossings = crossings + 1
          }
        }
      } else if b.y <= y {
        let cross = (b.x - a.x) * (y - a.y) - (x - a.x) * (b.y - a.y)
        if cross < (0.0 : Float) {
          winding = winding - 1
          crossings = crossings + 1
        }
      }
    }
  }
  match rule {
    FillRule::NonZero => winding != 0
    FillRule::EvenOdd => crossings % 2 == 1
  }
}

///|
pub struct PathMeasure {
  priv contours : Array[(Array[Point], Bool)]
  priv cum : Array[Array[Float]]
  priv total : Float
}

///|
pub fn PathMeasure::new(
  path : Path,
  force_closed? : Bool = false,
  tolerance? : Float = (0.25 : Float),
) -> PathMeasure {
  let raw = flatten_path_contours(path, Matrix3::identity(), tolerance~)
  let contours : Array[(Array[Point], Bool)] = []
  let cums : Array[Array[Float]] = []
  let mut total = (0.0 : Float)
  for pair in raw {
    let pts = pair.0
    let closed = pair.1 || force_closed
    if pts.length() < 2 {
      continue
    }
    let cum : Array[Float] = [(0.0 : Float)]
    let mut acc = (0.0 : Float)
    let mut i = 1
    while i < pts.length() {
      acc = acc + pts[i].distance_to(pts[i - 1])
      cum.push(acc)
      i = i + 1
    }
    if closed && pts[0].distance_to(pts[pts.length() - 1]) > (1.0e-4 : Float) {
      acc = acc + pts[pts.length() - 1].distance_to(pts[0])
      pts.push(pts[0])
      cum.push(acc)
    }
    total = total + acc
    contours.push((pts, closed))
    cums.push(cum)
  }
  { contours, cum: cums, total }
}

///|
pub fn Path::measure(
  self : Path,
  force_closed? : Bool = false,
  tolerance? : Float = (0.25 : Float),
) -> PathMeasure {
  PathMeasure::new(self, force_closed~, tolerance~)
}

///|
pub fn PathMeasure::length(self : PathMeasure) -> Float {
  self.total
}

///|
// Position and unit tangent at an arc-length distance from the start.
pub fn PathMeasure::pos_at(self : PathMeasure, distance : Float) -> (Point, Point)? {
  if self.total <= (0.0 : Float) {
    return None
  }
  let d = @tmath.clamp_f(distance, (0.0 : Float), self.total)
  let mut acc = (0.0 : Float)
  let last = self.contours.length() - 1
  for ci = 0; ci <= last; ci = ci + 1 {
    let cum = self.cum[ci]
    let seg_total = cum[cum.length() - 1]
    if d <= acc + seg_total || ci == last {
      let local_d = d - acc
      let pts = self.contours[ci].0
      let mut i = 1
      while i < cum.length() && cum[i] < local_d {
        i = i + 1
      }
      if i >= pts.length() {
        i = pts.length() - 1
      }
      let a = pts[i - 1]
      let b = pts[i]
      let seg = cum[i] - cum[i - 1]
      let t = if seg > (0.0 : Float) {
        @tmath.clamp_f((local_d - cum[i - 1]) / seg, (0.0 : Float), (1.0 : Float))
      } else {
        (0.0 : Float)
      }
      let p = a.lerp(b, t)
      let dx = b.x - a.x
      let dy = b.y - a.y
      let len = @tmath.sqrt(dx * dx + dy * dy)
      let dir = if len > (1.0e-6 : Float) {
        { x: dx / len, y: dy / len }
      } else {
        { x: (1.0 : Float), y: (0.0 : Float) }
      }
      return Some((p, dir))
    }
    acc = acc + seg_total
  }
  None
}

///|
// Polyline approximation of a sub-range, sampled every ~2 px.
pub fn PathMeasure::segment(
  self : PathMeasure,
  start : Float,
  stop : Float,
  step? : Float = (2.0 : Float),
) -> Path {
  let d0 = @tmath.clamp_f(start, (0.0 : Float), self.total)
  let d1 = @tmath.clamp_f(stop, (0.0 : Float), self.total)
  let stride = @tmath.max_f(step, (0.05 : Float))
  let b = PathBuilder::new()
  if d1 <= d0 {
    return b.build()
  }
  match self.pos_at(d0) {
    Some((p, _)) => {
      let _ = b.move_to(p.x, p.y)
    }
    None => ()
  }
  let span = d1 - d0
  let mut n = (span / stride).to_int()
  if Float::from_int(n) * stride < span {
    n = n + 1
  }
  if n < 1 {
    n = 1
  }
  for i = 1; i <= n; i = i + 1 {
    let d = d0 + span * Float::from_int(i) / Float::from_int(n)
    match self.pos_at(d) {
      Some((p, _)) => {
        let _ = b.line_to(p.x, p.y)
      }
      None => ()
    }
  }
  b.build()
}

///|
// Split the path into dashes following an alternating on/off pattern (in
// path-space units). The result is an open polyline path intended for stroke.
pub fn Path::dashed(self : Path, pattern : Array[Float], phase? : Float = 0.0) -> Path {
  let n = pattern.length()
  if n == 0 {
    return self
  }
  let mut total = (0.0 : Float)
  for v in pattern {
    total = total + @tmath.max_f(v, (1.0e-3 : Float))
  }
  if total <= (0.0 : Float) {
    return self
  }
  let mut ph = phase
  while ph < (0.0 : Float) {
    ph = ph + total
  }
  while ph >= total {
    ph = ph - total
  }
  let mut idx = 0
  let mut remaining = @tmath.max_f(pattern[0], (1.0e-3 : Float))
  let mut on = true
  while ph > (0.0 : Float) {
    if ph >= remaining {
      ph = ph - remaining
      idx = (idx + 1) % n
      remaining = @tmath.max_f(pattern[idx], (1.0e-3 : Float))
      on = !on
    } else {
      remaining = remaining - ph
      ph = (0.0 : Float)
    }
  }
  let b = PathBuilder::new()
  let contours = flatten_path_contours(
    self,
    Matrix3::identity(),
    tolerance=(0.25 : Float),
  )
  for pair in contours {
    let pts = pair.0
    let closed = pair.1
    let m = pts.length()
    if m < 2 {
      continue
    }
    let seg_count = if closed { m } else { m - 1 }
    let mut dash_started = false
    for i = 0; i < seg_count; i = i + 1 {
      let a = pts[i]
      let bb = pts[(i + 1) % m]
      let seg_len = a.distance_to(bb)
      if seg_len <= (1.0e-6 : Float) {
        continue
      }
      let mut t0 = (0.0 : Float)
      while t0 < seg_len - (1.0e-6 : Float) {
        let step = @tmath.min_f(remaining, seg_len - t0)
        if on && step > (1.0e-6 : Float) {
          let p0 = a.lerp(bb, t0 / seg_len)
          let p1 = a.lerp(bb, (t0 + step) / seg_len)
          if !dash_started {
            let _ = b.move_to(p0.x, p0.y)
            dash_started = true
          } else {
            let _ = b.line_to(p0.x, p0.y)
          }
          let _ = b.line_to(p1.x, p1.y)
        }
        t0 = t0 + step
        remaining = remaining - step
        if remaining <= (1.0e-6 : Float) {
          idx = (idx + 1) % n
          remaining = @tmath.max_f(pattern[idx], (1.0e-3 : Float))
          on = !on
          dash_started = false
        }
      }
    }
  }
  b.build(fill_rule=self.fill_rule)
}

// --------------------------------------------------------------------------- //
// Verb access. `points` stores two floats per point; `weights` has one entry
// per verb (`Conic` uses it, everything else is 1).
// --------------------------------------------------------------------------- //

///|
pub fn Path::verb_count(self : Path) -> Int {
  self.verbs.length()
}

///|
pub fn Path::verb_at(self : Path, index : Int) -> PathVerb {
  self.verbs[index]
}

///|
pub fn Path::verb_weight(self : Path, index : Int) -> Float {
  self.weights[index]
}

///|
pub fn Path::point_count(self : Path) -> Int {
  self.points.length() / 2
}

///|
pub fn Path::point_at(self : Path, index : Int) -> Point {
  { x: self.points[index * 2], y: self.points[index * 2 + 1] }
}

///|
// True when the path draws something that a stroke can follow: at least one
// non-`Move` verb.
pub fn Path::has_geometry(self : Path) -> Bool {
  for v in self.verbs {
    match v {
      PathVerb::Line | PathVerb::Quad | PathVerb::Conic | PathVerb::Cubic => return true
      _ => ()
    }
  }
  false
}

///|
// True when any verb needs curve evaluation. Straight-only paths are cheaper
// through the CPU fan, so the renderer keeps them off the curve-patch pipeline.
pub fn Path::has_curves(self : Path) -> Bool {
  for v in self.verbs {
    match v {
      PathVerb::Quad | PathVerb::Conic | PathVerb::Cubic => return true
      _ => ()
    }
  }
  false
}

// --------------------------------------------------------------------------- //
// Conic (rational quadratic) math.
// --------------------------------------------------------------------------- //

///|
// Exact evaluation of a rational quadratic with Bernstein weight `w`:
//   B(t) = ((1-t)^2 P0 + 2wt(1-t) P1 + t^2 P2) / ((1-t)^2 + 2wt(1-t) + t^2)
pub fn conic_eval(
  p0 : Point,
  p1 : Point,
  p2 : Point,
  w : Float,
  t : Float,
) -> Point {
  let one = (1.0 : Float)
  let mt = one - t
  let a = mt * mt
  let b = (2.0 : Float) * w * mt * t
  let c = t * t
  let d = a + b + c
  if d < (1.0e-9 : Float) {
    return p2
  }
  {
    x: (a * p0.x + b * p1.x + c * p2.x) / d,
    y: (a * p0.y + b * p1.y + c * p2.y) / d,
  }
}

///|
// Quadratic Bézier chain that follows a conic within roughly `tolerance`.
//
// Each span samples the exact rational curve at its two end parameters plus the
// span midpoint, then fits the unique quadratic through those three samples
// (`Q = 2M - (A + B) / 2`). Sampling avoids the weight-renormalization error of
// naive de Casteljau splitting, where the halves no longer fit the
// `(1, w, 1)` weight form that `conic_eval` assumes.
pub fn conic_to_quads(
  p0 : Point,
  p1 : Point,
  p2 : Point,
  w : Float,
  tolerance? : Float = (0.25 : Float),
) -> Array[(Point, Point, Point)] {
  let out : Array[(Point, Point, Point)] = []
  let n = wang_conic_segments(p0, p1, p2, w, tolerance)
  let nf = Float::from_int(n)
  let mut prev = p0
  for i = 1; i <= n; i = i + 1 {
    let cur = conic_eval(p0, p1, p2, w, Float::from_int(i) / nf)
    let tm = (Float::from_int(i) - (0.5 : Float)) / nf
    let m = conic_eval(p0, p1, p2, w, tm)
    out.push((
      prev,
      {
        x: (2.0 : Float) * m.x - (prev.x + cur.x) * (0.5 : Float),
        y: (2.0 : Float) * m.y - (prev.y + cur.y) * (0.5 : Float),
      },
      cur,
    ))
    prev = cur
  }
  out
}

// --------------------------------------------------------------------------- //
// Wang's formula: segment counts straight from second differences, with no
// recursive flatness test (Skia Graphite's tessellation entry point).
// --------------------------------------------------------------------------- //

fn second_diff_len(p0 : Point, p1 : Point, p2 : Point) -> Double {
  let dx = (p0.x - (2.0 : Float) * p1.x + p2.x).to_double()
  let dy = (p0.y - (2.0 : Float) * p1.y + p2.y).to_double()
  (dx * dx + dy * dy).sqrt()
}

fn wang_count(numer : Double, tol : Double) -> Int {
  if tol <= 0.0 {
    return 64
  }
  let n = (numer / tol).sqrt().ceil()
  if n < 1.0 {
    1
  } else if n > 64.0 {
    64
  } else {
    n.to_int()
  }
}

///|
// n = ceil(sqrt(2 * |P0 - 2P1 + P2| / (8 * tol)))
pub fn wang_quad_segments(p0 : Point, p1 : Point, p2 : Point, tol : Float) -> Int {
  let dev = second_diff_len(p0, p1, p2)
  wang_count(2.0 * dev / 8.0, tol.to_double())
}

///|
// n = ceil(sqrt(3 * max(|P0-2P1+P2|, |P1-2P2+P3|) / (4 * tol)))
pub fn wang_cubic_segments(
  p0 : Point,
  p1 : Point,
  p2 : Point,
  p3 : Point,
  tol : Float,
) -> Int {
  let d0 = second_diff_len(p0, p1, p2)
  let d1 = second_diff_len(p1, p2, p3)
  let dev = if d0 > d1 { d0 } else { d1 }
  wang_count(3.0 * dev / 4.0, tol.to_double())
}

///|
// Rational Wang's formula: the weight scales the second difference, so a
// strongly weighted conic (tight arc) gets more segments than the same control
// points would as a plain parabola.
pub fn wang_conic_segments(
  p0 : Point,
  p1 : Point,
  p2 : Point,
  w : Float,
  tol : Float,
) -> Int {
  let dev = second_diff_len(p0, p1, p2)
  let ws = if w > (1.0 : Float) { w.to_double() } else { 1.0 }
  wang_count(2.0 * ws * dev / 8.0, tol.to_double())
}

// --------------------------------------------------------------------------- //
// Convexity
// --------------------------------------------------------------------------- //

fn orient2(a : Point, b : Point, c : Point) -> Double {
  let abx = (b.x - a.x).to_double()
  let aby = (b.y - a.y).to_double()
  let acx = (c.x - a.x).to_double()
  let acy = (c.y - a.y).to_double()
  abx * acy - aby * acx
}

fn segs_cross(
  a : Point,
  b : Point,
  c : Point,
  d : Point,
) -> Bool {
  let d1 = orient2(a, b, c)
  let d2 = orient2(a, b, d)
  let d3 = orient2(c, d, a)
  let d4 = orient2(c, d, b)
  let eps = 1.0e-12
  ((d1 > eps && d2 < -eps) || (d1 < -eps && d2 > eps)) &&
  ((d3 > eps && d4 < -eps) || (d3 < -eps && d4 > eps))
}

fn poly_self_intersects(pts : Array[Point]) -> Bool {
  let n = pts.length()
  for i = 0; i < n; i = i + 1 {
    let a = pts[i]
    let b = pts[(i + 1) % n]
    for j = i + 2; j < n; j = j + 1 {
      // Skip the wrap-around neighbour pair (first and last edge).
      if i == 0 && j == n - 1 {
        continue
      }
      if segs_cross(a, b, pts[j], pts[(j + 1) % n]) {
        return true
      }
    }
  }
  false
}

fn compute_convexity(path : Path) -> PathConvexity {
  let contours = flatten_path_contours(
    path,
    Matrix3::identity(),
    tolerance=(0.05 : Float),
  )
  if contours.length() == 0 {
    return PathConvexity::Unknown
  }
  if contours.length() > 1 {
    // Holes or disjoint pieces: never a single convex region.
    return PathConvexity::Concave
  }
  let (raw, closed) = contours[0]
  if !closed {
    return PathConvexity::Unknown
  }
  let pts : Array[Point] = []
  for p in raw {
    if pts.length() == 0 || p.distance_to(pts[pts.length() - 1]) > (1.0e-5 : Float) {
      pts.push(p)
    }
  }
  if pts.length() > 1 && pts[0].distance_to(pts[pts.length() - 1]) <= (1.0e-5 : Float) {
    let _ = pts.pop()
  }
  let n = pts.length()
  if n < 3 {
    return PathConvexity::Unknown
  }
  if n > 512 {
    return PathConvexity::Concave
  }
  let mut sign = 0
  for i = 0; i < n; i = i + 1 {
    let a = pts[i]
    let b = pts[(i + 1) % n]
    let c = pts[(i + 2) % n]
    let cross = orient2(a, b, c)
    if cross.abs() > 1.0e-10 {
      let s = if cross > 0.0 { 1 } else { -1 }
      if sign == 0 {
        sign = s
      } else if sign != s {
        return PathConvexity::Concave
      }
    }
  }
  if sign == 0 {
    return PathConvexity::Unknown
  }
  if poly_self_intersects(pts) {
    return PathConvexity::Concave
  }
  PathConvexity::Convex
}

///|
// Convexity of the filled region, memoized on the path. Multi-contour paths are
// `Concave`; open contours are `Unknown` (convexity is a property of a closed
// region).
pub fn Path::convexity(self : Path) -> PathConvexity {
  if self.convexity_valid {
    return self.convexity_cache
  }
  let c = compute_convexity(self)
  self.convexity_cache = c
  self.convexity_valid = true
  c
}

///|
pub fn Path::is_convex(self : Path) -> Bool {
  self.convexity() == PathConvexity::Convex
}

// --------------------------------------------------------------------------- //
// SVG `d` attribute parsing / serialization
// --------------------------------------------------------------------------- //

priv struct SvgScan {
  src : String
  len : Int
  mut pos : Int
}

fn SvgScan::new(src : String) -> SvgScan {
  { src, len: src.length().to_int(), pos: 0 }
}

fn SvgScan::code(self : SvgScan, i : Int) -> Int {
  if i >= self.len {
    -1
  } else {
    self.src.at(i).to_int()
  }
}

fn svg_is_sep(c : Int) -> Bool {
  c == 32 || c == 9 || c == 10 || c == 13 || c == 44
}

fn SvgScan::skip_sep(self : SvgScan) -> Unit {
  while self.pos < self.len && svg_is_sep(self.code(self.pos)) {
    self.pos = self.pos + 1
  }
}

fn svg_is_digit(c : Int) -> Bool {
  c >= 48 && c <= 57
}

fn SvgScan::peek_is_number_start(self : SvgScan) -> Bool {
  self.skip_sep()
  let c = self.code(self.pos)
  svg_is_digit(c) || c == 45 || c == 43 || c == 46
}

///|
// Parse one SVG number. Returns None at end of input or on a malformed token.
fn SvgScan::number(self : SvgScan) -> Double? {
  self.skip_sep()
  if self.pos >= self.len {
    return None
  }
  let mut sign = 1.0
  let mut c = self.code(self.pos)
  if c == 45 {
    sign = -1.0
    self.pos = self.pos + 1
  } else if c == 43 {
    self.pos = self.pos + 1
  }
  let mut int_part = 0.0
  let mut digits = 0
  while self.pos < self.len && svg_is_digit(self.code(self.pos)) {
    int_part = int_part * 10.0 + (self.code(self.pos) - 48).to_double()
    self.pos = self.pos + 1
    digits = digits + 1
  }
  let mut frac = 0.0
  let mut scale = 1.0
  if self.pos < self.len && self.code(self.pos) == 46 {
    self.pos = self.pos + 1
    while self.pos < self.len && svg_is_digit(self.code(self.pos)) {
      frac = frac * 10.0 + (self.code(self.pos) - 48).to_double()
      scale = scale * 10.0
      self.pos = self.pos + 1
      digits = digits + 1
    }
  }
  if digits == 0 {
    return None
  }
  let mut value = int_part + frac / scale
  if self.pos < self.len {
    c = self.code(self.pos)
    if c == 101 || c == 69 {
      self.pos = self.pos + 1
      let mut esign = 1.0
      if self.pos < self.len && self.code(self.pos) == 45 {
        esign = -1.0
        self.pos = self.pos + 1
      } else if self.pos < self.len && self.code(self.pos) == 43 {
        self.pos = self.pos + 1
      }
      let mut exp = 0.0
      while self.pos < self.len && svg_is_digit(self.code(self.pos)) {
        exp = exp * 10.0 + (self.code(self.pos) - 48).to_double()
        self.pos = self.pos + 1
      }
      let mut k = 0
      while k.to_double() < exp {
        if esign > 0.0 {
          value = value * 10.0
        } else {
          value = value / 10.0
        }
        k = k + 1
      }
    }
  }
  Some(sign * value)
}

///|
// Arc flags are a single character and may be packed against the next number
// (`a1 1 0 011 1`), so they cannot go through the number scanner.
fn SvgScan::flag(self : SvgScan) -> Bool? {
  self.skip_sep()
  let c = self.code(self.pos)
  if c == 48 {
    self.pos = self.pos + 1
    Some(false)
  } else if c == 49 {
    self.pos = self.pos + 1
    Some(true)
  } else {
    None
  }
}

fn SvgScan::f(self : SvgScan) -> Float {
  match self.number() {
    Some(v) => Float::from_double(v)
    None => (0.0 : Float)
  }
}

///|
// Append an SVG elliptical arc as cubic Béziers (endpoint -> center
// parameterization, then <= 90 degrees per segment).
fn svg_append_arc(
  b : PathBuilder,
  from : Point,
  rx_in : Float,
  ry_in : Float,
  rot_deg : Float,
  large_arc : Bool,
  sweep : Bool,
  to : Point,
) -> Unit {
  let mut rx = @tmath.abs_f(rx_in)
  let mut ry = @tmath.abs_f(ry_in)
  if rx < (1.0e-6 : Float) || ry < (1.0e-6 : Float) {
    let _ = b.line_to(to.x, to.y)
    return
  }
  if from.x == to.x && from.y == to.y {
    return
  }
  let phi = rot_deg * (PI_F / (180.0 : Float))
  let (sp, cp) = @tmath.sin_cos(phi)
  let dx2 = (from.x - to.x) * (0.5 : Float)
  let dy2 = (from.y - to.y) * (0.5 : Float)
  let x1p = cp * dx2 + sp * dy2
  let y1p = -sp * dx2 + cp * dy2
  let rx2 = rx * rx
  let ry2 = ry * ry
  let lambda = (x1p * x1p) / rx2 + (y1p * y1p) / ry2
  if lambda > (1.0 : Float) {
    let s = @tmath.sqrt(lambda)
    rx = rx * s
    ry = ry * s
  }
  let rx2b = rx * rx
  let ry2b = ry * ry
  let num = rx2b * ry2b - rx2b * y1p * y1p - ry2b * x1p * x1p
  let den = rx2b * y1p * y1p + ry2b * x1p * x1p
  let coef = if den <= (0.0 : Float) {
    (0.0 : Float)
  } else {
    let r = @tmath.sqrt(@tmath.max_f((0.0 : Float), num / den))
    if large_arc == sweep { -r } else { r }
  }
  let cxp = coef * rx * y1p / ry
  let cyp = -coef * ry * x1p / rx
  let cx = cp * cxp - sp * cyp + (from.x + to.x) * (0.5 : Float)
  let cy = sp * cxp + cp * cyp + (from.y + to.y) * (0.5 : Float)
  let ux = (x1p - cxp) / rx
  let uy = (y1p - cyp) / ry
  let vx = (-x1p - cxp) / rx
  let vy = (-y1p - cyp) / ry
  let theta1 = @tmath.atan2(uy, ux)
  let mut dtheta = @tmath.atan2(ux * vy - uy * vx, ux * vx + uy * vy)
  if !sweep && dtheta > (0.0 : Float) {
    dtheta = dtheta - @tmath.TAU
  } else if sweep && dtheta < (0.0 : Float) {
    dtheta = dtheta + @tmath.TAU
  }
  let mut nseg = (dtheta.abs() / (PI_F * (0.5 : Float))).to_int()
  if Float::from_int(nseg) * (PI_F * (0.5 : Float)) < dtheta.abs() {
    nseg = nseg + 1
  }
  if nseg < 1 {
    nseg = 1
  }
  let delta = dtheta / Float::from_int(nseg)
  let k = ((4.0 : Float) / (3.0 : Float)) * @tmath.tan(delta * (0.25 : Float))
  let mut t0 = theta1
  for i = 0; i < nseg; i = i + 1 {
    let t1 = t0 + delta
    let (s0, c0) = @tmath.sin_cos(t0)
    let (s1, c1) = @tmath.sin_cos(t1)
    let e0x = cx + rx * cp * c0 - ry * sp * s0
    let e0y = cy + rx * sp * c0 + ry * cp * s0
    let e1x = cx + rx * cp * c1 - ry * sp * s1
    let e1y = cy + rx * sp * c1 + ry * cp * s1
    let d0x = -rx * cp * s0 - ry * sp * c0
    let d0y = -rx * sp * s0 + ry * cp * c0
    let d1x = -rx * cp * s1 - ry * sp * c1
    let d1y = -rx * sp * s1 + ry * cp * c1
    let _ = b.cubic_to(
      e0x + k * d0x,
      e0y + k * d0y,
      e1x - k * d1x,
      e1y - k * d1y,
      e1x,
      e1y,
    )
    t0 = t1
    let _ = i
  }
}

///|
// Parse an SVG path `d` attribute. Supports the full command set
// (M/m L/l H/h V/v C/c S/s Q/q T/t A/a Z/z), implicit repeated commands, and
// packed arc flags. Returns None only when the input is empty or starts with a
// token that is not a path command.
pub fn Path::from_svg(d : String) -> Path? {
  let scan = SvgScan::new(d)
  let b = PathBuilder::new()
  let mut cur = Point::zero()
  let mut start = Point::zero()
  let mut has_cur = false
  let mut last_cubic : Point? = None
  let mut last_quad : Point? = None
  let mut cmd = 0
  let mut any = false
  scan.skip_sep()
  while true {
    scan.skip_sep()
    if scan.pos >= scan.len {
      break
    }
    let c = scan.code(scan.pos)
    let is_cmd = (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
    if is_cmd {
      cmd = c
      scan.pos = scan.pos + 1
    } else if cmd == 0 || !scan.peek_is_number_start() {
      break
    }
    // `Z` takes no arguments, so implicit repetition of it cannot advance the
    // scanner: treat a following number as the end of the path instead of
    // looping forever.
    if !is_cmd && cmd != 0 && (cmd == 90 || cmd == 122) {
      break
    }
    let rel = cmd >= 97
    let up = if rel { cmd - 32 } else { cmd }
    if up == 77 {
      // M / m
      let x = scan.f()
      let y = scan.f()
      let p = if rel {
        { x: cur.x + x, y: cur.y + y }
      } else {
        { x, y }
      }
      let _ = b.move_to(p.x, p.y)
      cur = p
      start = p
      has_cur = true
      any = true
      last_cubic = None
      last_quad = None
      // Following coordinate pairs are implicit line-tos.
      cmd = if rel { 108 } else { 76 }
    } else if up == 76 {
      let x = scan.f()
      let y = scan.f()
      let p = if rel {
        { x: cur.x + x, y: cur.y + y }
      } else {
        { x, y }
      }
      let _ = b.line_to(p.x, p.y)
      cur = p
      has_cur = true
      any = true
      last_cubic = None
      last_quad = None
    } else if up == 72 {
      let x = scan.f()
      let nx = if rel { cur.x + x } else { x }
      let _ = b.line_to(nx, cur.y)
      cur = { x: nx, y: cur.y }
      any = true
      last_cubic = None
      last_quad = None
    } else if up == 86 {
      let y = scan.f()
      let ny = if rel { cur.y + y } else { y }
      let _ = b.line_to(cur.x, ny)
      cur = { x: cur.x, y: ny }
      any = true
      last_cubic = None
      last_quad = None
    } else if up == 67 {
      let x1 = scan.f()
      let y1 = scan.f()
      let x2 = scan.f()
      let y2 = scan.f()
      let x = scan.f()
      let y = scan.f()
      let (c1, c2, e) = if rel {
        (
          { x: cur.x + x1, y: cur.y + y1 },
          { x: cur.x + x2, y: cur.y + y2 },
          { x: cur.x + x, y: cur.y + y },
        )
      } else {
        ({ x: x1, y: y1 }, { x: x2, y: y2 }, { x, y })
      }
      let _ = b.cubic_to(c1.x, c1.y, c2.x, c2.y, e.x, e.y)
      cur = e
      has_cur = true
      any = true
      last_cubic = Some(c2)
      last_quad = None
    } else if up == 83 {
      let x2 = scan.f()
      let y2 = scan.f()
      let x = scan.f()
      let y = scan.f()
      let c1 = match last_cubic {
        Some(p) => { x: (2.0 : Float) * cur.x - p.x, y: (2.0 : Float) * cur.y - p.y }
        None => cur
      }
      let (c2, e) = if rel {
        (
          { x: cur.x + x2, y: cur.y + y2 },
          { x: cur.x + x, y: cur.y + y },
        )
      } else {
        ({ x: x2, y: y2 }, { x, y })
      }
      let _ = b.cubic_to(c1.x, c1.y, c2.x, c2.y, e.x, e.y)
      cur = e
      has_cur = true
      any = true
      last_cubic = Some(c2)
      last_quad = None
    } else if up == 81 {
      let cx = scan.f()
      let cy = scan.f()
      let x = scan.f()
      let y = scan.f()
      let (c, e) = if rel {
        (
          { x: cur.x + cx, y: cur.y + cy },
          { x: cur.x + x, y: cur.y + y },
        )
      } else {
        ({ x: cx, y: cy }, { x, y })
      }
      let _ = b.quad_to(c.x, c.y, e.x, e.y)
      cur = e
      has_cur = true
      any = true
      last_quad = Some(c)
      last_cubic = None
    } else if up == 84 {
      let x = scan.f()
      let y = scan.f()
      let c = match last_quad {
        Some(p) => { x: (2.0 : Float) * cur.x - p.x, y: (2.0 : Float) * cur.y - p.y }
        None => cur
      }
      let e = if rel {
        { x: cur.x + x, y: cur.y + y }
      } else {
        { x, y }
      }
      let _ = b.quad_to(c.x, c.y, e.x, e.y)
      cur = e
      has_cur = true
      any = true
      last_quad = Some(c)
      last_cubic = None
    } else if up == 65 {
      let rx = scan.f()
      let ry = scan.f()
      let rot = scan.f()
      let large = match scan.flag() {
        Some(v) => v
        None => false
      }
      let sweep = match scan.flag() {
        Some(v) => v
        None => false
      }
      let x = scan.f()
      let y = scan.f()
      let e = if rel {
        { x: cur.x + x, y: cur.y + y }
      } else {
        { x, y }
      }
      if has_cur {
        svg_append_arc(b, cur, rx, ry, rot, large, sweep, e)
      } else {
        let _ = b.move_to(e.x, e.y)
        let _ = b.line_to(e.x, e.y)
      }
      cur = e
      has_cur = true
      any = true
      last_cubic = None
      last_quad = None
    } else if up == 90 {
      let _ = b.close()
      cur = start
      has_cur = true
      any = true
      last_cubic = None
      last_quad = None
    } else {
      // Unknown command: stop rather than loop forever.
      break
    }
  }
  if !any {
    return None
  }
  Some(b.build())
}

fn svg_num(v : Float) -> String {
  let s = "\{v}"
  s
}

///|
// Serialize to an SVG `d` string. Conics are emitted as their quad chain, since
// SVG has no rational quadratic.
pub fn Path::to_svg(self : Path) -> String {
  let out : Array[String] = []
  let mut pi = 0
  let mut vi = 0
  for v in self.verbs {
    match v {
      PathVerb::Move => {
        out.push("M " + svg_num(self.points[pi]) + " " + svg_num(self.points[pi + 1]))
        pi = pi + 2
      }
      PathVerb::Line => {
        out.push("L " + svg_num(self.points[pi]) + " " + svg_num(self.points[pi + 1]))
        pi = pi + 2
      }
      PathVerb::Quad => {
        out.push(
          "Q " +
          svg_num(self.points[pi]) +
          " " +
          svg_num(self.points[pi + 1]) +
          " " +
          svg_num(self.points[pi + 2]) +
          " " +
          svg_num(self.points[pi + 3]),
        )
        pi = pi + 4
      }
      PathVerb::Conic => {
        let c = { x: self.points[pi], y: self.points[pi + 1] }
        let e = { x: self.points[pi + 2], y: self.points[pi + 3] }
        pi = pi + 4
        // `prev` is the current pen position, recovered from the last point we
        // emitted; the builder always keeps contours starting with a Move.
        let prev = if pi >= 4 {
          { x: self.points[pi - 4 - 2], y: self.points[pi - 4 - 1] }
        } else {
          Point::zero()
        }
        let quads = conic_to_quads(prev, c, e, self.weights[vi])
        for q in quads {
          out.push(
            "Q " +
            svg_num(q.1.x) +
            " " +
            svg_num(q.1.y) +
            " " +
            svg_num(q.2.x) +
            " " +
            svg_num(q.2.y),
          )
        }
      }
      PathVerb::Cubic => {
        out.push(
          "C " +
          svg_num(self.points[pi]) +
          " " +
          svg_num(self.points[pi + 1]) +
          " " +
          svg_num(self.points[pi + 2]) +
          " " +
          svg_num(self.points[pi + 3]) +
          " " +
          svg_num(self.points[pi + 4]) +
          " " +
          svg_num(self.points[pi + 5]),
        )
        pi = pi + 6
      }
      PathVerb::Close => {
        out.push("Z")
      }
    }
    vi = vi + 1
  }
  out.join(" ")
}
