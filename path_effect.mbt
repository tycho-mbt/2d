// Composable path effects (Skia `SkPathEffect`-style).
//
// A path effect rewrites geometry before it reaches tessellation, so it composes
// with everything downstream: coverage AA, curve patches and the geometry cache
// all see the final path. Effects are pure value descriptions; `apply` allocates
// a new `Path` and never mutates the input.

///|
// How a stamp is oriented when it is placed along a path by `Path1D`.
#derive(Eq, Debug)
pub(all) enum Path1DStyle {
  // Stamp stays axis-aligned and is only translated.
  Translate
  // Stamp's +x axis follows the path tangent.
  Rotate
  // Rotate and squash the stamp vertically on tight curves, so a chain of
  // stamps bends like a ribbon instead of fanning out.
  Morph
}

///|
pub(all) enum PathEffect {
  // Alternating on/off intervals in path space, plus a phase offset.
  Dash(Array[Float], Float)
  // Replace sharp corners with quadratics of at most this radius.
  Corner(Float)
  // Re-sample the outline every `seg_length` units and jitter each sample by
  // up to `deviation` along the normal (seeded, so frames are stable).
  Discrete(Float, Float, UInt)
  // Keep [start, stop] of the arc length (normalized 0..1); `inverted` keeps
  // the two complementary pieces instead.
  Trim(Float, Float, Bool)
  // Stamp `stamp` along the path every `advance` units, starting at `phase`.
  Path1D(Path, Float, Float, Path1DStyle)
  // outer(inner(path)).
  Compose(PathEffect, PathEffect)
  // first(path) union second(path), as same-winding contours.
  Sum(PathEffect, PathEffect)
}

///|
// Extra bounds an effect can add around the input geometry. Used by `Canvas` to
// size culling rects before the effect path exists.
pub fn PathEffect::expansion(self : PathEffect) -> Float {
  match self {
    Dash(_, _) => (0.0 : Float)
    Corner(_) => (0.0 : Float)
    Discrete(_, dev, _) => @tmath.abs_f(dev)
    Trim(_, _, _) => (0.0 : Float)
    Path1D(stamp, advance, _, _) => {
      let b = stamp.bounds()
      let reach = @tmath.sqrt(b.width * b.width + b.height * b.height) * (0.5 : Float)
      @tmath.max_f(@tmath.max_f(reach, advance), (0.0 : Float))
    }
    Compose(outer, inner) => outer.expansion() + inner.expansion()
    Sum(a, b) => @tmath.max_f(a.expansion(), b.expansion())
  }
}

///|
// Apply the effect chain. Effects are applied innermost-first for `Compose`.
pub fn PathEffect::apply(self : PathEffect, path : Path) -> Path {
  match self {
    Dash(intervals, phase) => path.dashed(intervals, phase~)
    Corner(radius) => apply_corner(path, radius)
    Discrete(seg, dev, seed) => apply_discrete(path, seg, dev, seed)
    Trim(start, stop, inverted) => apply_trim(path, start, stop, inverted)
    Path1D(stamp, advance, phase, style) => apply_path1d(path, stamp, advance, phase, style)
    Compose(outer, inner) => outer.apply(inner.apply(path))
    Sum(first, second) => {
      let pb = PathBuilder::new()
      let _ = pb.add_path(first.apply(path))
      let _ = pb.add_path(second.apply(path))
      pb.build(fill_rule=FillRule::NonZero)
    }
  }
}

// --------------------------------------------------------------------------- //
// Corner rounding
// --------------------------------------------------------------------------- //

fn norm_dir(from : Point, to : Point) -> Point? {
  let dx = (to.x - from.x).to_double()
  let dy = (to.y - from.y).to_double()
  let len = (dx * dx + dy * dy).sqrt()
  if len < 1.0e-9 {
    None
  } else {
    Some({ x: Float::from_double(dx / len), y: Float::from_double(dy / len) })
  }
}

fn apply_corner(path : Path, radius : Float) -> Path {
  if radius <= (0.0 : Float) {
    return path
  }
  let contours = flatten_path_contours(
    path,
    Matrix3::identity(),
    tolerance=(0.15 : Float),
  )
  let pb = PathBuilder::new()
  for pair in contours {
    let (raw, closed) = pair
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
      if n >= 2 {
        let _ = pb.move_to(pts[0].x, pts[0].y)
        for i = 1; i < n; i = i + 1 {
          let _ = pb.line_to(pts[i].x, pts[i].y)
        }
      }
      continue
    }
    let first = if closed { 0 } else { 1 }
    let last = if closed { n - 1 } else { n - 2 }
    let mut opened = false
    // Lead-in point for the first rounded corner (or the raw endpoint).
    if !closed {
      let _ = pb.move_to(pts[0].x, pts[0].y)
      opened = true
    }
    for i = first; i <= last; i = i + 1 {
      let v = pts[i]
      let a = pts[(i + n - 1) % n]
      let b = pts[(i + 1) % n]
      let d_in = norm_dir(v, a)
      let d_out = norm_dir(v, b)
      let trim = match (d_in, d_out) {
        (Some(_), Some(_)) => {
          let l_in = v.distance_to(a) * (0.5 : Float)
          let l_out = v.distance_to(b) * (0.5 : Float)
          @tmath.min_f(radius, @tmath.min_f(l_in, l_out))
        }
        _ => (0.0 : Float)
      }
      if trim <= (1.0e-4 : Float) {
        if !opened {
          let _ = pb.move_to(v.x, v.y)
          opened = true
        } else {
          let _ = pb.line_to(v.x, v.y)
        }
        continue
      }
      match (d_in, d_out) {
        (Some(u), Some(w)) => {
          let p_in = { x: v.x + u.x * trim, y: v.y + u.y * trim }
          let p_out = { x: v.x + w.x * trim, y: v.y + w.y * trim }
          if !opened {
            let _ = pb.move_to(p_in.x, p_in.y)
            opened = true
          } else {
            let _ = pb.line_to(p_in.x, p_in.y)
          }
          let _ = pb.quad_to(v.x, v.y, p_out.x, p_out.y)
        }
        _ => ()
      }
    }
    if !closed {
      let last_pt = pts[n - 1]
      let _ = pb.line_to(last_pt.x, last_pt.y)
    } else {
      let _ = pb.close()
    }
  }
  pb.build(fill_rule=path.fill_rule())
}

// --------------------------------------------------------------------------- //
// Discrete (jittered re-sampling)
// --------------------------------------------------------------------------- //

fn lcg_next(state : UInt) -> UInt {
  state * (1664525 : UInt) + (1013904223 : UInt)
}

fn lcg_unit(state : UInt) -> Float {
  // Top 24 bits -> [0, 1).
  let v = ((state >> 8) & (0xFFFFFF : UInt)).reinterpret_as_int()
  Float::from_int(v) / (16777216.0 : Float)
}

fn apply_discrete(path : Path, seg_length : Float, deviation : Float, seed : UInt) -> Path {
  let step = @tmath.max_f(seg_length, (0.01 : Float))
  let contours = flatten_path_contours(
    path,
    Matrix3::identity(),
    tolerance=(0.2 : Float),
  )
  let pb = PathBuilder::new()
  let mut state = seed
  for pair in contours {
    let (pts, closed) = pair
    let n = pts.length()
    if n < 2 {
      continue
    }
    let m = if closed { n } else { n - 1 }
    let mut emit = true
    for i = 0; i < m; i = i + 1 {
      let a = pts[i]
      let b = pts[(i + 1) % n]
      let seg_len = a.distance_to(b)
      if seg_len <= (1.0e-6 : Float) {
        continue
      }
      let nrm = match norm_dir(a, b) {
        Some(d) => { x: -d.y, y: d.x }
        None => { x: (0.0 : Float), y: (0.0 : Float) }
      }
      let mut t = (0.0 : Float)
      while t < seg_len - (1.0e-6 : Float) {
        state = lcg_next(state)
        let jitter = (lcg_unit(state) * (2.0 : Float) - (1.0 : Float)) * deviation
        let p = a.lerp(b, t / seg_len)
        let q = { x: p.x + nrm.x * jitter, y: p.y + nrm.y * jitter }
        if emit {
          let _ = pb.move_to(q.x, q.y)
          emit = false
        } else {
          let _ = pb.line_to(q.x, q.y)
        }
        t = t + step
      }
    }
    if closed {
      let _ = pb.close()
    }
    state = lcg_next(state)
  }
  pb.build(fill_rule=FillRule::NonZero)
}

// --------------------------------------------------------------------------- //
// Trim
// --------------------------------------------------------------------------- //

fn apply_trim(path : Path, start : Float, stop : Float, inverted : Bool) -> Path {
  let measure = path.measure()
  let total = measure.length()
  if total <= (0.0 : Float) {
    return path
  }
  let a = @tmath.clamp_f(@tmath.min_f(start, stop), (0.0 : Float), (1.0 : Float))
  let b = @tmath.clamp_f(@tmath.max_f(start, stop), (0.0 : Float), (1.0 : Float))
  let d0 = a * total
  let d1 = b * total
  // A 1 px stride keeps the trim faithful on long paths; the default 2 px is
  // tuned for the (much more common) measuring use case.
  let stride = (1.0 : Float)
  if !inverted {
    return measure.segment(d0, d1, step=stride)
  }
  let pb = PathBuilder::new()
  if d0 > (1.0e-4 : Float) {
    let _ = pb.add_path(measure.segment((0.0 : Float), d0, step=stride))
  }
  if total - d1 > (1.0e-4 : Float) {
    let _ = pb.add_path(measure.segment(d1, total, step=stride))
  }
  pb.build(fill_rule=FillRule::NonZero)
}

// --------------------------------------------------------------------------- //
// Path1D stamping
// --------------------------------------------------------------------------- //

fn apply_path1d(
  path : Path,
  stamp : Path,
  advance : Float,
  phase : Float,
  style : Path1DStyle,
) -> Path {
  let measure = path.measure()
  let total = measure.length()
  let pb = PathBuilder::new()
  if total <= (0.0 : Float) || advance <= (0.0 : Float) {
    return pb.build(fill_rule=FillRule::NonZero)
  }
  let mut d = @tmath.max_f(phase, (0.0 : Float))
  while d <= total {
    match measure.pos_at(d) {
      Some((pos, dir)) => {
        let angle = @tmath.atan2(dir.y, dir.x)
        match style {
          Path1DStyle::Translate => {
            let _ = pb.add_path_translated(stamp, pos.x, pos.y)
          }
          Path1DStyle::Rotate => {
            let m = Matrix3::translate(pos.x, pos.y).concat(Matrix3::rotate(angle))
            let _ = pb.add_path(stamp.transform(m))
          }
          Path1DStyle::Morph => {
            // Squash across the tangent proportional to how fast the tangent
            // turns over one advance: a tight bend compresses the stamp.
            let next = measure.pos_at(@tmath.min_f(d + advance, total))
            let mut turn = (0.0 : Float)
            match next {
              Some((_, dir2)) => {
                let cross = dir.x * dir2.y - dir.y * dir2.x
                let dot = dir.x * dir2.x + dir.y * dir2.y
                turn = @tmath.abs_f(@tmath.atan2(cross, dot))
              }
              None => ()
            }
            let k = @tmath.clamp_f(
              (1.0 : Float) / ((1.0 : Float) + turn * (2.0 : Float)),
              (0.2 : Float),
              (1.0 : Float),
            )
            let m = Matrix3::translate(pos.x, pos.y)
              .concat(Matrix3::rotate(angle))
              .concat(Matrix3::scale((1.0 : Float), k))
            let _ = pb.add_path(stamp.transform(m))
          }
        }
      }
      None => ()
    }
    d = d + advance
  }
  pb.build(fill_rule=FillRule::NonZero)
}
