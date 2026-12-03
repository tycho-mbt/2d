// Impeller-style `EntityPass` render graph.
//
// A `DisplayList` is compiled into a tree of render passes *before* any RHI
// command is recorded. Two things happen here that the old linear replay could
// not do:
//
// 1. **SaveLayer elision (opacity peephole).** A `save_layer` whose paint is
//    SrcOver with no filter and a white tint does not need its own texture. If
//    it is fully opaque it degrades to `save`/`restore`; if it carries group
//    opacity and its contents are a single entity or pairwise disjoint, the
//    alpha is multiplied into the children's paints instead.
// 2. **Tight sub-pass coverage.** A layer that really needs a texture only
//    allocates the intersection of its content, the caller's bounds, the live
//    clip and the viewport. An empty intersection drops the whole subtree.
//
// Passes are emitted in post-order (`PassGraph::execution_order`), so every
// offscreen sub-pass is rendered before the main pass starts and the main pass
// never has to suspend for a group layer again.
//
// The graph also carries a per-pass scheduler permutation (`scheduler.mbt`) so
// independent Tier-1 entities coalesce into one instanced draw.

///|
pub(all) enum PassKind {
  Root
  OffscreenLayer(Paint)
  BackdropLayer(ImageFilter, Paint)
}

///|
/// A Tier-1 (SDF / atlas) draw promoted out of the op stream.
pub(all) struct PrimInstance {
  op_index : Int
  coverage : Rect
  paint : Paint
  opcode : OpCode
}

///|
/// A Tier-2 path draw. `stroke` is true for stroke-style paints.
pub(all) struct PathDrawItem {
  op_index : Int
  path : Path
  paint : Paint
  transform : Matrix3
  coverage : Rect
  stroke : Bool
}

///|
pub(all) struct VerticesDrawItem {
  op_index : Int
  coverage : Rect
  paint : Paint
}

///|
pub(all) enum EntityContent {
  Prim2D(PrimInstance)
  ConvexPath(PathDrawItem)
  StencilCoverPath(PathDrawItem)
  VerticesMesh(VerticesDrawItem)
  SubpassComposite(Int, Rect, Paint)
}

///|
pub struct Entity {
  transform : Matrix3
  coverage : Rect
  clip_depth : UInt16
  mut paint_order : UInt16
  blend_mode : BlendMode2D
  content : EntityContent
}

///|
/// One step of a pass' replay program: either a state op or an entity.
pub(all) enum PassStep {
  State(DrawOp)
  Draw(Int)
}

///|
pub struct EntityPass {
  id : Int
  kind : PassKind
  parent_id : Int?
  mut coverage : Rect
  mut clip_stack_max_depth : Int
  mut requires_msaa : Bool
  mut requires_stencil : Bool
  requires_depth : Bool
  entities : Array[Entity]
  children : Array[Int]
  clear_color : Color?
  priv steps : Array[PassStep]
  priv ops : Array[DrawOp]
  priv mut initial_transform : Matrix3
  priv mut origin : Point
  priv mut culled : Bool
  priv elided : Bool
}

///|
pub fn EntityPass::is_culled(self : EntityPass) -> Bool {
  self.culled
}

///|
pub fn EntityPass::was_elided(self : EntityPass) -> Bool {
  self.elided
}

///|
pub fn EntityPass::step_count(self : EntityPass) -> Int {
  self.steps.length()
}

///|
pub fn EntityPass::op_count(self : EntityPass) -> Int {
  self.ops.length()
}

///|
pub fn EntityPass::entity_count(self : EntityPass) -> Int {
  self.entities.length()
}

///|
pub fn EntityPass::initial_transform(self : EntityPass) -> Matrix3 {
  self.initial_transform
}

///|
pub fn EntityPass::origin(self : EntityPass) -> Point {
  self.origin
}

///|
/// Pixel rect the sub-pass renders into, in parent device space. Always whole
/// pixels so the offscreen texture and its composite are 1:1.
pub fn EntityPass::coverage_rect(self : EntityPass) -> Rect {
  self.coverage
}

///|
pub fn EntityPass::steps(self : EntityPass) -> Array[PassStep] {
  self.steps
}

///|
pub fn EntityPass::ops(self : EntityPass) -> Array[DrawOp] {
  self.ops
}

///|
pub struct PassGraph {
  priv passes : Array[EntityPass]
  priv root_id : Int
  priv order : Array[Int]
  priv elided_layers : Int
  priv culled_passes : Int
  priv entity_total : Int
  priv mut reordered : Int
}

///|
pub fn PassGraph::pass_count(self : PassGraph) -> Int {
  self.passes.length()
}

///|
pub fn PassGraph::root_id(self : PassGraph) -> Int {
  self.root_id
}

///|
pub fn PassGraph::pass(self : PassGraph, id : Int) -> EntityPass {
  self.passes[id]
}

///|
/// Post-order traversal: every sub-pass appears before the pass that composites
/// it, and the root pass is last.
pub fn PassGraph::execution_order(self : PassGraph) -> Array[Int] {
  self.order
}

///|
pub fn PassGraph::elided_layers(self : PassGraph) -> Int {
  self.elided_layers
}

///|
pub fn PassGraph::culled_passes(self : PassGraph) -> Int {
  self.culled_passes
}

///|
pub fn PassGraph::entity_count(self : PassGraph) -> Int {
  self.entity_total
}

///|
pub fn PassGraph::reordered_entities(self : PassGraph) -> Int {
  self.reordered
}

///|
/// Number of sub-passes that need an offscreen target.
pub fn PassGraph::offscreen_pass_count(self : PassGraph) -> Int {
  let mut n = 0
  for id in self.order {
    if id != self.root_id && !self.passes[id].culled {
      n = n + 1
    }
  }
  n
}

// --------------------------------------------------------------------------- //
// Layer analysis
// --------------------------------------------------------------------------- //

///|
const TAG_CLEAR : Int = 0
const TAG_SAVE_LAYER : Int = 3
const TAG_SAVE_BACKDROP : Int = 4

///|
priv struct LayerInfo {
  mut entity_count : Int
  mut content_bounds : Rect
  mut overlapping : Bool
  mut foldable : Bool
  mut has_clear : Bool
  bounds : Array[Rect]
}

///|
// True when a draw takes its colour from `Paint`, so a group alpha can simply be
// multiplied into the paint. Paragraphs carry per-glyph colours, vertices carry
// per-vertex colours and analytic shadows carry their own colour, so none of
// them can be folded.
fn foldable_opcode(tag : Int) -> Bool {
  tag == 9 || // DrawRect
  tag == 10 || // DrawRRect
  tag == 11 || // DrawCircle
  tag == 12 || // DrawLine
  tag == 14 || // DrawPath
  tag == 15 // DrawImage
}

///|
fn is_draw_tag(tag : Int) -> Bool {
  tag >= 9 && tag <= 18
}

///|
// First pass: for every `SaveLayer`, measure its body (entity count, union of
// draw bounds, whether any two draws overlap, whether every draw can take a
// folded alpha, whether it contains a `Clear`) and find the matching `Restore`.
fn analyze_layers(dl : DisplayList) -> Array[LayerInfo] {
  let n = dl.op_count()
  let infos = Array::makei(n, fn(_i) {
    {
      entity_count: 0,
      content_bounds: Rect::zero(),
      overlapping: false,
      foldable: true,
      has_clear: false,
      bounds: [],
    }
  })
  let open : Array[Int] = []
  let scopes : Array[Int] = []
  for i = 0; i < n; i = i + 1 {
    let tag = opcode_byte(dl.op_code_at(i))
    if tag == TAG_SAVE_LAYER {
      open.push(i)
      scopes.push(i)
    } else if tag == 1 || tag == TAG_SAVE_BACKDROP {
      scopes.push(-1)
    } else if tag == 2 {
      match scopes.pop() {
        Some(idx) =>
          if idx >= 0 {
            let _ = open.pop()
          }
        None => ()
      }
    } else if tag == TAG_CLEAR {
      for k = 0; k < open.length(); k = k + 1 {
        let li = open[k]
        infos[li].has_clear = true
        infos[li].entity_count = infos[li].entity_count + 1
        infos[li].foldable = false
      }
    } else if is_draw_tag(tag) && open.length() > 0 {
      let b = dl.op_bounds_at(i)
      let foldable = foldable_opcode(tag)
      for k = 0; k < open.length(); k = k + 1 {
        let li = open[k]
        infos[li].entity_count = infos[li].entity_count + 1
        if !foldable {
          infos[li].foldable = false
        }
        if !b.is_empty() {
          infos[li].content_bounds = infos[li].content_bounds.union(b)
          if !infos[li].overlapping {
            if infos[li].bounds.length() >= 512 {
              // Too many entities to prove disjointness cheaply: be
              // conservative and keep the layer.
              infos[li].overlapping = true
            } else {
              for j = 0; j < infos[li].bounds.length(); j = j + 1 {
                if !infos[li].bounds[j].intersect(b).is_empty() {
                  infos[li].overlapping = true
                  break
                }
              }
              infos[li].bounds.push(b)
            }
          }
        }
      }
    }
  }
  infos
}

///|
// Opacity peephole decision. The paint is used by the layer composite as a
// tint, so anything but a white tint has to stay in a real layer.
fn layer_can_elide(info : LayerInfo, paint : Paint) -> Bool {
  let has_filter = match (paint.image_filter, paint.color_filter, paint.mask_filter) {
    (None, None, None) => false
    _ => true
  }
  if has_filter {
    return false
  }
  if paint.blend_mode != BlendMode2D::SrcOver {
    return false
  }
  let white = paint.color.r == (1.0 : Float) &&
    paint.color.g == (1.0 : Float) &&
    paint.color.b == (1.0 : Float)
  if !white {
    return false
  }
  if info.has_clear {
    return false
  }
  if paint.color.a >= (1.0 : Float) {
    return true
  }
  info.foldable && (info.entity_count <= 1 || !info.overlapping)
}

///|
fn scale_paint_alpha(paint : Paint, k : Float) -> Paint {
  { ..paint, color: { ..paint.color, a: paint.color.a * k } }
}

///|
fn paint_of(op : DrawOp) -> Paint {
  match op {
    DrawOp::SaveLayer(_, p) => p
    DrawOp::DrawRect(_, p) => p
    DrawOp::DrawRRect(_, p) => p
    DrawOp::DrawCircle(_, _, p) => p
    DrawOp::DrawLine(_, _, p) => p
    DrawOp::DrawPath(_, p) => p
    DrawOp::DrawImage(_, _, _, p) => p
    DrawOp::DrawVertices(_, _, p, _) => p
    DrawOp::DrawTextOnPath(_, _, p, _) => p
    _ => Paint::new()
  }
}

// --------------------------------------------------------------------------- //
// Builder
// --------------------------------------------------------------------------- //

///|
priv enum LayerScope {
  Plain
  Elided(Float)
  Layer(Int)
  Backdrop
}

///|
pub struct EntityPassBuilder {
  priv passes : Array[EntityPass]
  priv pass_stack : Array[Int]
  priv scopes : Array[LayerScope]
  priv mut transform : Matrix3
  priv transform_stack : Array[Matrix3]
  priv clip : ClipStack
  priv viewport : Rect
  priv damage : Rect?
  priv damage_ops : Map[Int, Bool]
  priv mut layers : Array[LayerInfo]
  priv mut elided : Int
  priv mut culled : Int
  priv mut entities : Int
  priv reordered : Int
}

///|
pub fn EntityPassBuilder::new(viewport : Rect, damage? : Rect) -> EntityPassBuilder {
  {
    passes: [],
    pass_stack: [],
    scopes: [],
    transform: Matrix3::identity(),
    transform_stack: [],
    clip: ClipStack::new(viewport),
    viewport,
    damage,
    damage_ops: Map([]),
    layers: [],
    elided: 0,
    culled: 0,
    entities: 0,
    reordered: 0,
  }
}

///|
fn EntityPassBuilder::current(self : EntityPassBuilder) -> Int {
  self.pass_stack[self.pass_stack.length() - 1]
}

///|
fn EntityPassBuilder::new_pass(
  self : EntityPassBuilder,
  kind : PassKind,
  parent : Int?,
) -> Int {
  let id = self.passes.length()
  self.passes.push({
    id,
    kind,
    parent_id: parent,
    coverage: Rect::zero(),
    clip_stack_max_depth: 0,
    requires_msaa: false,
    requires_stencil: false,
    requires_depth: true,
    entities: [],
    children: [],
    clear_color: None,
    steps: [],
    ops: [],
    initial_transform: self.transform,
    origin: Point::new((0.0 : Float), (0.0 : Float)),
    culled: false,
    elided: false,
  })
  id
}

///|
fn EntityPassBuilder::group_alpha(self : EntityPassBuilder) -> Float {
  let mut a = (1.0 : Float)
  for s in self.scopes {
    match s {
      LayerScope::Elided(k) => a = a * k
      _ => ()
    }
  }
  a
}

///|
fn EntityPassBuilder::note_clip_depth(self : EntityPassBuilder) -> Unit {
  let pid = self.current()
  let d = self.clip.depth()
  if d > self.passes[pid].clip_stack_max_depth {
    self.passes[pid].clip_stack_max_depth = d
  }
  if d > 0 {
    self.passes[pid].requires_stencil = true
  }
}

///|
fn EntityPassBuilder::push_state_op(self : EntityPassBuilder, op : DrawOp) -> Unit {
  let pid = self.current()
  self.passes[pid].steps.push(PassStep::State(op))
}

///|
fn EntityPassBuilder::push_entity(self : EntityPassBuilder, entity : Entity) -> Int {
  let pid = self.current()
  let idx = self.passes[pid].entities.length()
  self.passes[pid].entities.push(entity)
  self.passes[pid].steps.push(PassStep::Draw(idx))
  self.entities = self.entities + 1
  idx
}

///|
/// Intersect a layer's content with its explicit bounds, the live clip and the
/// viewport, then snap outward to whole pixels.
fn snap_coverage(content : Rect, clip_bounds : Rect, viewport : Rect) -> Rect {
  let raw = content.intersect(clip_bounds).intersect(viewport)
  if raw.is_empty() {
    return Rect::zero()
  }
  let x = raw.x.floor()
  let y = raw.y.floor()
  let r = raw.right().ceil()
  let b = raw.bottom().ceil()
  Rect::from_ltrb(x, y, r, b)
}

///|
fn EntityPassBuilder::damage_hit(self : EntityPassBuilder, rect : Rect) -> Bool {
  match self.damage {
    Some(d) => !d.intersect(rect).is_empty()
    None => true
  }
}

///|
/// Compile `dl` into a pass graph. `viewport` is the target rect in device
/// space; `damage` (optional) prunes every pass and entity that cannot affect
/// the dirty region.
pub fn EntityPassBuilder::build(self : EntityPassBuilder, dl : DisplayList) -> PassGraph {
  self.layers = analyze_layers(dl)
  // Damage pre-filter: the static R-Tree hands back the ops whose recorded
  // bounds can touch the dirty rect. It is a superset of what the per-op clip
  // intersection keeps below, so consulting it can only remove work.
  match self.damage {
    Some(d) =>
      for op in dl.query_damage(d) {
        self.damage_ops[op] = true
      }
    None => ()
  }
  let root = self.new_pass(PassKind::Root, None)
  self.passes[root].coverage = self.viewport
  self.pass_stack.push(root)
  let n = dl.op_count()
  for i = 0; i < n; i = i + 1 {
    let op = dl.op_at(i)
    let tag = opcode_byte(dl.op_code_at(i))
    if tag == TAG_SAVE_LAYER {
      self.begin_layer(i, op)
    } else if tag == 1 {
      // Plain save: keep the renderer's own state stack in sync.
      self.scopes.push(LayerScope::Plain)
      self.transform_stack.push(self.transform)
      self.clip.save()
      self.push_state_op(op)
    } else if tag == TAG_SAVE_BACKDROP {
      // A backdrop filter samples the current target, so it cannot be hoisted
      // ahead of the pass it reads. It stays an inline effect of this pass.
      self.scopes.push(LayerScope::Backdrop)
      self.transform_stack.push(self.transform)
      self.clip.save()
      self.push_state_op(op)
      self.passes[self.current()].requires_msaa = true
    } else if tag == 2 {
      self.end_scope()
    } else if tag == 5 {
      match op {
        DrawOp::Concat(m) => self.transform = self.transform.concat(m)
        _ => ()
      }
      self.push_state_op(op)
    } else if tag == 6 || tag == 7 || tag == 8 {
      self.apply_clip(op)
      self.note_clip_depth()
      self.push_state_op(op)
    } else if tag == TAG_CLEAR {
      self.push_state_op(op)
    } else if tag == 19 {
      // Nested display lists keep the inline replay path: they carry their own
      // save/restore structure and are opaque to this builder.
      self.push_state_op(op)
    } else {
      self.emit_draw(dl, i, op, tag)
    }
  }
  // Unbalanced recordings: close whatever is still open.
  while self.pass_stack.length() > 1 && self.scopes.length() > 0 {
    self.end_scope()
  }
  if self.passes[root].coverage.is_empty() {
    self.passes[root].coverage = self.viewport
  }
  let order = compute_post_order(self.passes, root)
  let graph = {
    passes: self.passes,
    root_id: root,
    order,
    elided_layers: self.elided,
    culled_passes: self.culled,
    entity_total: self.entities,
    reordered: self.reordered,
  }
  graph
}

///|
fn EntityPassBuilder::apply_clip(self : EntityPassBuilder, op : DrawOp) -> Unit {
  match op {
    DrawOp::ClipRect(r, cop) => {
      let _ = self.clip.clip_rect(r, op=cop, xf=self.transform)
    }
    DrawOp::ClipRRect(rr, cop) => {
      let _ = self.clip.clip_rrect(rr, op=cop, xf=self.transform)
    }
    DrawOp::ClipPath(p, cop) => {
      let _ = self.clip.clip_path(p, op=cop, xf=self.transform)
      self.passes[self.current()].requires_stencil = true
    }
    _ => ()
  }
}

///|
// How far outside its geometry a layer filter writes. Three sigma covers the
// Gaussian tail the nine-tap blur chain actually reaches; a drop shadow adds its
// own offset. A colour matrix cannot move pixels, so it needs no slack.
fn filter_reach(filter : ImageFilter?) -> Float {
  match filter {
    None => (0.0 : Float)
    Some(ImageFilter::Blur(sx, sy, _)) => (3.0 : Float) * @tmath.max_f(sx, sy)
    Some(ImageFilter::DropShadow(dx, dy, sx, sy, _)) =>
      @tmath.max_f(@tmath.abs_f(dx), @tmath.abs_f(dy)) +
      (3.0 : Float) * @tmath.max_f(sx, sy)
    Some(ImageFilter::ColorMatrix(_)) => (0.0 : Float)
  }
}

///|
fn EntityPassBuilder::begin_layer(self : EntityPassBuilder, index : Int, op : DrawOp) -> Unit {
  match op {
    DrawOp::SaveLayer(bounds_opt, paint) => {
      let info = self.layers[index]
      if layer_can_elide(info, paint) {
        // Elide: no texture, no composite. Fold the group alpha into the paints
        // of the children and keep save/restore for the renderer's state stack.
        let alpha = paint.color.a
        if alpha < (1.0 : Float) {
          self.scopes.push(LayerScope::Elided(alpha))
        } else {
          self.scopes.push(LayerScope::Plain)
        }
        self.transform_stack.push(self.transform)
        self.clip.save()
        self.push_state_op(DrawOp::Save)
        self.elided = self.elided + 1
        return
      }
      let parent = self.current()
      // Paint-level filters are independent of `ImageFilter`; fold them onto the
      // layer composite exactly like the inline replay path does, so a
      // `ColorFilter::Matrix` becomes a colour-matrix composite and a
      // `MaskFilter::Blur` becomes a gaussian blur.
      let effective_filter = match paint.image_filter {
        Some(f) => Some(f)
        None =>
          match paint.mask_filter {
            Some(MaskFilter::Blur(sx, sy)) =>
              Some(ImageFilter::Blur(sx, sy, TileMode::Clamp))
            None =>
              match paint.color_filter {
                Some(cf) =>
                  match color_filter_matrix(cf) {
                    Some(m) => Some(ImageFilter::ColorMatrix(m))
                    None => None
                  }
                None => None
              }
          }
      }
      let layer_paint = { ..paint, image_filter: effective_filter }
      let child = self.new_pass(PassKind::OffscreenLayer(layer_paint), Some(parent))
      self.passes[child].initial_transform = self.transform
      // The area a layer can actually paint is its content *grown by the reach
      // of its filter*: a blur or drop shadow writes outside the drawn geometry,
      // so clamping coverage to the content would slice the halo off (and a
      // caller-supplied `bounds` exists precisely to reserve room for it).
      let reach = filter_reach(effective_filter)
      let area = if reach > (0.0 : Float) {
        info.content_bounds.inflate(reach)
      } else {
        info.content_bounds
      }
      let content = match bounds_opt {
        Some(b) => area.intersect(self.transform.map_rect(b))
        None => area
      }
      let clip_bounds = self.clip.current_bounds()
      let cov = snap_coverage(content, clip_bounds, self.viewport)
      self.passes[child].coverage = cov
      let survivor = !cov.is_empty() && self.damage_hit(cov)
      if !survivor {
        self.passes[child].culled = true
        self.culled = self.culled + 1
      }
      self.passes[parent].children.push(child)
      self.scopes.push(LayerScope::Layer(child))
      self.transform_stack.push(self.transform)
      self.clip.save()
      self.pass_stack.push(child)
    }
    _ => ()
  }
}

///|
fn EntityPassBuilder::end_scope(self : EntityPassBuilder) -> Unit {
  match self.scopes.pop() {
    Some(scope) =>
      match scope {
        LayerScope::Plain | LayerScope::Elided(_) => {
          let _ = self.transform_stack.pop()
          self.clip.restore()
          self.push_state_op(DrawOp::Restore)
        }
        LayerScope::Backdrop => {
          let _ = self.transform_stack.pop()
          self.clip.restore()
          self.push_state_op(DrawOp::Restore)
        }
        LayerScope::Layer(child) => {
          let _ = self.transform_stack.pop()
          self.clip.restore()
          let _ = self.pass_stack.pop()
          let paint = match self.passes[child].kind {
            PassKind::OffscreenLayer(p) => p
            PassKind::BackdropLayer(_, p) => p
            PassKind::Root => Paint::new()
          }
          let cov = self.passes[child].coverage
          if !self.passes[child].culled && !cov.is_empty() && self.damage_hit(cov) {
            self.passes[child].origin = Point::new(cov.x, cov.y)
            let entity = {
              transform: self.transform,
              coverage: cov,
              clip_depth: self.clip.depth().to_uint16(),
              paint_order: 0,
              blend_mode: paint.blend_mode,
              content: EntityContent::SubpassComposite(child, cov, paint),
            }
            let _ = self.push_entity(entity)
          }
        }
      }
    None => ()
  }
}

///|
fn EntityPassBuilder::emit_draw(
  self : EntityPassBuilder,
  dl : DisplayList,
  index : Int,
  op : DrawOp,
  tag : Int,
) -> Unit {
  // The R-Tree already rejected ops that cannot touch the damage rect.
  if self.damage_ops.length() > 0 {
    match self.damage_ops.get(index) {
      Some(_) => ()
      None => return
    }
  }
  // An empty clip region removes the whole subtree: nothing inside can be
  // visible, so no entity is created and no pass is allocated for it.
  if self.clip.current_bounds().is_empty() {
    return
  }
  // `op_bounds` were recorded in device space by `Canvas`, which is exactly the
  // space this builder walks, so they can be used without re-deriving them.
  // Coverage is *not* clamped to the viewport: the renderer's scissor already
  // handles that, and clamping here would silently change which ops reach the
  // backend (e.g. a path that straddles the target edge).
  let raw = dl.op_bounds_at(index)
  if raw.is_empty() {
    return
  }
  let coverage = raw.intersect(self.clip.content_bounds())
  if coverage.is_empty() {
    return
  }
  if !self.damage_hit(coverage) {
    return
  }
  let alpha = self.group_alpha()
  // Fold group opacity into the op first, then read the effective paint back
  // out of it, so the entity and the op it references can never disagree.
  let emitted = if alpha < (1.0 : Float) {
    rewrite_op_alpha(op, alpha)
  } else {
    op
  }
  let paint = paint_of(emitted)
  let pid = self.current()
  let op_index = self.passes[pid].ops.length()
  self.passes[pid].ops.push(emitted)
  let clip_depth = self.clip.depth().to_uint16()
  let content = if tag == 14 {
    let item_path = match op {
      DrawOp::DrawPath(p, _) => p
      _ => PathBuilder::new().build()
    }
    let solid_fill = paint.style == PaintStyle::Fill &&
      (match paint.shader {
        None => true
        Some(Shader2D::Solid(_)) => true
        _ => false
      })
    // A solid, convex, NonZero fill is AA'd by the CPU coverage atlas or by the
    // direct convex draw, so it does not need an MSAA pass. Anything else keeps
    // the old requirement.
    let convex_fast = solid_fill &&
      paint.anti_alias &&
      item_path.fill_rule() == FillRule::NonZero &&
      item_path.is_convex()
    if !convex_fast {
      self.passes[pid].requires_msaa = self.passes[pid].requires_msaa ||
        paint.anti_alias
    }
    let item = {
      op_index,
      path: item_path,
      paint,
      transform: self.transform,
      coverage,
      stroke: paint.style != PaintStyle::Fill,
    }
    if convex_fast {
      EntityContent::ConvexPath(item)
    } else {
      EntityContent::StencilCoverPath(item)
    }
  } else if tag == 16 {
    EntityContent::VerticesMesh({ op_index, coverage, paint })
  } else {
    EntityContent::Prim2D({ op_index, coverage, paint, opcode: dl_opcode(tag) })
  }
  let blend_mode = if tag == 17 || tag == 18 {
    BlendMode2D::SrcOver
  } else {
    paint.blend_mode
  }
  let entity = {
    transform: self.transform,
    coverage,
    clip_depth,
    paint_order: 0,
    blend_mode,
    content,
  }
  let _ = self.push_entity(entity)
}

///|
fn dl_opcode(tag : Int) -> OpCode {
  match tag {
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
fn rewrite_op_alpha(op : DrawOp, k : Float) -> DrawOp {
  match op {
    DrawOp::DrawRect(r, p) => DrawOp::DrawRect(r, scale_paint_alpha(p, k))
    DrawOp::DrawRRect(rr, p) => DrawOp::DrawRRect(rr, scale_paint_alpha(p, k))
    DrawOp::DrawCircle(c, rad, p) => DrawOp::DrawCircle(c, rad, scale_paint_alpha(p, k))
    DrawOp::DrawLine(a, b, p) => DrawOp::DrawLine(a, b, scale_paint_alpha(p, k))
    DrawOp::DrawPath(p, paint) => DrawOp::DrawPath(p, scale_paint_alpha(paint, k))
    DrawOp::DrawImage(i, s, d, p) => DrawOp::DrawImage(i, s, d, scale_paint_alpha(p, k))
    _ => op
  }
}

///|
fn compute_post_order(passes : Array[EntityPass], root : Int) -> Array[Int] {
  let out : Array[Int] = []
  let stack : Array[(Int, Bool)] = [(root, false)]
  while stack.length() > 0 {
    let (id, expanded) = stack.pop().unwrap()
    if expanded {
      out.push(id)
    } else {
      stack.push((id, true))
      let children = passes[id].children
      let mut k = children.length() - 1
      while k >= 0 {
        stack.push((children[k], false))
        k = k - 1
      }
    }
  }
  out
}

// --------------------------------------------------------------------------- //
// Scheduling
// --------------------------------------------------------------------------- //

///|
/// Reorder the entities inside each run of consecutive draws (state ops act as
/// barriers) and assign monotonic `paint_order` values. Returns how many
/// entities moved.
pub fn PassGraph::schedule(self : PassGraph) -> Int {
  let scheduler = DrawOrderScheduler::new()
  let mut moved = 0
  for id = 0; id < self.passes.length(); id = id + 1 {
    let pass = self.passes[id]
    let steps = pass.steps
    let mut i = 0
    while i < steps.length() {
      let mut is_draw = false
      match steps[i] {
        PassStep::Draw(_) => is_draw = true
        PassStep::State(_) => ()
      }
      if is_draw {
        let start = i
        let mut end = i
        let mut scanning = true
        while scanning && end < steps.length() {
          match steps[end] {
            PassStep::Draw(_) => end = end + 1
            PassStep::State(_) => scanning = false
          }
        }
        if end - start >= 2 {
          let run : Array[OrderItem] = []
          for k = start; k < end; k = k + 1 {
            let ei = match steps[k] {
              PassStep::Draw(e) => e
              PassStep::State(_) => 0
            }
            let e = pass.entities[ei]
            run.push({
              index: ei,
              coverage: e.coverage,
              blend: e.blend_mode,
              clip_depth: e.clip_depth.to_int(),
            })
          }
          let order = scheduler.schedule(run)
          let mut changed = false
          for k = 0; k < order.length(); k = k + 1 {
            if order[k] != run[k].index {
              changed = true
              break
            }
          }
          if changed {
            moved = moved + order.length()
            for k = 0; k < order.length(); k = k + 1 {
              steps[start + k] = PassStep::Draw(order[k])
            }
          }
        }
        i = end
      } else {
        i = i + 1
      }
    }
    // Painter's-order ids follow the final execution order.
    let mut order_no = 0
    for step in steps {
      match step {
        PassStep::Draw(ei) => {
          order_no = order_no + 1
          // Saturate rather than wrap: a pass with more than 65535 entities
          // keeps a valid monotonic order instead of aliasing back to zero.
          pass.entities[ei].paint_order = (if order_no > 65535 {
            65535
          } else {
            order_no
          }).to_uint16()
        }
        PassStep::State(_) => ()
      }
    }
  }
  self.reordered = self.reordered + moved
  moved
}

///|
/// Build, schedule and return a pass graph in one call.
pub fn build_pass_graph(
  dl : DisplayList,
  viewport : Rect,
  damage? : Rect,
) -> PassGraph {
  let builder = EntityPassBuilder::new(viewport, damage?=damage)
  let graph = builder.build(dl)
  let _ = graph.schedule()
  graph
}
