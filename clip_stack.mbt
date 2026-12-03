// Three-level clip stack (Scissor / analytic RRect / Depth+Stencil), modelled on
// Skia Graphite's `ClipStack` and Impeller's `ClipCoverageStack`.
//
// Level 0 (hardware scissor) tracks the intersection of axis-aligned rectangle
// clips only. Level 1 (analytic) tracks a single convex rounded-rect that the
// prim fragment shader can evaluate with `sdRoundedBox` coverage. Level 2
// (depth/stencil) counts the clips that need a stencil mask: rotated rrects,
// paths, and every `ClipOp::Difference`.
//
// The stack never talks to the RHI. It answers two questions for the pass
// builder and renderer: "where may content still be visible?" (`current_bounds`,
// used to shrink offscreen passes and drop empty subtrees) and "how many
// stencil levels are live?" (`depth`).

///|
pub(all) enum ClipShape {
  Rect(Rect)
  RRect(RRect)
  Path(Path)
}

///|
pub(all) struct ClipElement {
  shape : ClipShape
  transform : Matrix3
  op : ClipOp
  device_bounds : Rect
  clip_depth : UInt16
  analytic_eligible : Bool
  // True when this clip needs a stencil mask (path, `Difference`, or a
  // non-analytic rrect). Plain rect clips stay on the hardware scissor.
  needs_stencil : Bool
}

///|
pub struct ClipStack {
  priv records : Array[ClipElement]
  priv save_offsets : Array[Int]
  priv viewport : Rect
  priv mut current_bounds : Rect
  // Explicit clips only, over an unbounded root. Pass coverage clamps this to
  // the viewport, but entity coverage must not: an op that straddles the target
  // edge is still a live draw, and clipping it here would change what the
  // backend sees.
  priv mut content_bounds : Rect
  priv mut active_scissor : Rect
  priv mut stencil_depth : Int
  priv mut analytic : RRect?
  priv mut analytic_count : Int
}

///|
pub fn ClipStack::new(viewport : Rect) -> ClipStack {
  {
    records: [],
    save_offsets: [],
    viewport,
    current_bounds: viewport,
    content_bounds: unbounded_rect(),
    active_scissor: viewport,
    stencil_depth: 0,
    analytic: None,
    analytic_count: 0,
  }
}

///|
pub fn ClipStack::element_count(self : ClipStack) -> Int {
  self.records.length()
}

///|
pub fn ClipStack::record(self : ClipStack, index : Int) -> ClipElement {
  self.records[index]
}

///|
/// Conservative device-space area that may still be visible.
pub fn ClipStack::current_bounds(self : ClipStack) -> Rect {
  self.current_bounds
}

///|
/// Hardware scissor rectangle: the intersection of the rect-only clips.
pub fn ClipStack::active_scissor(self : ClipStack) -> Rect {
  self.active_scissor
}

///|
/// Number of live stencil levels (0 when scissor / analytic coverage suffices).
pub fn ClipStack::depth(self : ClipStack) -> Int {
  self.stencil_depth
}

///|
pub fn ClipStack::requires_stencil(self : ClipStack) -> Bool {
  self.stencil_depth > 0
}

///|
/// The single analytic rounded-rect clip currently in effect, if any.
pub fn ClipStack::analytic_rrect(self : ClipStack) -> RRect? {
  self.analytic
}

///|
pub fn ClipStack::is_empty(self : ClipStack) -> Bool {
  self.current_bounds.is_empty()
}

///|
pub fn ClipStack::viewport(self : ClipStack) -> Rect {
  self.viewport
}

///|
pub fn ClipStack::save(self : ClipStack) -> Unit {
  self.save_offsets.push(self.records.length())
}

///|
/// Restore to the matching `save()`. Replays the surviving records from the
/// viewport so a `Difference` clip that stopped narrowing the bounds cannot
/// leave a stale intersection behind.
pub fn ClipStack::restore(self : ClipStack) -> Unit {
  match self.save_offsets.pop() {
    Some(off) => {
      while self.records.length() > off {
        let _ = self.records.pop()
      }
      self.recompute()
    }
    None => ()
  }
}

///|
pub fn ClipStack::content_bounds(self : ClipStack) -> Rect {
  self.content_bounds
}

///|
fn ClipStack::recompute(self : ClipStack) -> Unit {
  self.current_bounds = self.viewport
  self.content_bounds = unbounded_rect()
  self.active_scissor = self.viewport
  self.stencil_depth = 0
  self.analytic = None
  self.analytic_count = 0
  for rec in self.records {
    self.apply(rec)
  }
}

///|
fn ClipStack::apply(self : ClipStack, rec : ClipElement) -> Unit {
  match rec.op {
    ClipOp::Intersect => {
      self.current_bounds = self.current_bounds.intersect(rec.device_bounds)
      self.content_bounds = self.content_bounds.intersect(rec.device_bounds)
      match rec.shape {
        ClipShape::Rect(_) => self.active_scissor = self.active_scissor.intersect(rec.device_bounds)
        _ => ()
      }
    }
    // Difference only removes area, so the conservative bound is unchanged.
    ClipOp::Difference => ()
  }
  if rec.needs_stencil {
    self.stencil_depth = self.stencil_depth + 1
    // A stencil clip cannot be represented by the analytic path any more.
    self.analytic = None
  } else if rec.analytic_eligible {
    match rec.shape {
      ClipShape::RRect(rr) => {
        self.analytic = Some(rr)
        self.analytic_count = self.analytic_count + 1
      }
      _ => ()
    }
  }
}

///|
fn ClipStack::push_record(
  self : ClipStack,
  shape : ClipShape,
  op : ClipOp,
  xf : Matrix3,
  device_bounds : Rect,
  analytic_eligible : Bool,
  needs_stencil : Bool,
) -> ClipElement {
  // Clip levels are assigned *after* this record is applied, so the depth is
  // the post-push count for stencil clips and the current level otherwise.
  let depth = if needs_stencil {
    self.stencil_depth + 1
  } else {
    self.stencil_depth
  }
  let rec = {
    shape,
    transform: xf,
    op,
    device_bounds,
    clip_depth: (if depth < 0 { 0 } else { depth }).to_uint16(),
    analytic_eligible,
    needs_stencil,
  }
  self.records.push(rec)
  self.apply(rec)
  rec
}

///|
pub fn ClipStack::clip_rect(
  self : ClipStack,
  rect : Rect,
  op? : ClipOp = ClipOp::Intersect,
  xf? : Matrix3 = Matrix3::identity(),
) -> ClipElement {
  let mapped = xf.map_rect(rect)
  self.push_record(ClipShape::Rect(rect), op, xf, mapped, false, op == ClipOp::Difference)
}

///|
pub fn ClipStack::clip_rrect(
  self : ClipStack,
  rrect : RRect,
  op? : ClipOp = ClipOp::Intersect,
  xf? : Matrix3 = Matrix3::identity(),
) -> ClipElement {
  let sx = @tmath.abs_f(xf.a)
  let sy = @tmath.abs_f(xf.d)
  let uniform = @tmath.abs_f(sx - sy) <= (1.0e-4 : Float)
  let analytic = op == ClipOp::Intersect &&
    rrect.is_circular() &&
    xf.is_axis_aligned() &&
    uniform &&
    self.analytic == None &&
    self.stencil_depth == 0
  let mapped_rect = xf.map_rect(rrect.rect)
  let device = if analytic {
    {
      rect: mapped_rect,
      tl: rrect.tl * sx,
      tl_y: rrect.tl_y * sy,
      tr: rrect.tr * sx,
      tr_y: rrect.tr_y * sy,
      br: rrect.br * sx,
      br_y: rrect.br_y * sy,
      bl: rrect.bl * sx,
      bl_y: rrect.bl_y * sy,
    }
  } else {
    rrect
  }
  self.push_record(ClipShape::RRect(device), op, xf, mapped_rect, analytic, !analytic)
}

///|
pub fn ClipStack::clip_path(
  self : ClipStack,
  path : Path,
  op? : ClipOp = ClipOp::Intersect,
  xf? : Matrix3 = Matrix3::identity(),
) -> ClipElement {
  let mapped = xf.map_rect(path.bounds())
  self.push_record(ClipShape::Path(path), op, xf, mapped, false, true)
}

///|
/// Number of analytic rrect clips that have been folded into the shader state.
pub fn ClipStack::analytic_levels(self : ClipStack) -> Int {
  self.analytic_count
}
