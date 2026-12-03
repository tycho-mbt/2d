// EntityPass graph: save-layer elision, tight coverage, empty-subtree culling
// and post-order scheduling.

///|
fn wb_pass_viewport() -> Rect {
  Rect::new((0.0 : Float), (0.0 : Float), (200.0 : Float), (200.0 : Float))
}

///|
fn wb_group_paint(alpha : Float) -> Paint {
  Paint::new(color=Color::rgba((1.0 : Float), (1.0 : Float), (1.0 : Float), alpha))
}

///|
fn wb_ok() -> Paint {
  Paint::fill(Color::rgba((0.2 : Float), (0.4 : Float), (0.6 : Float), (1.0 : Float)))
}

///|
fn wb_graph(c : Canvas) -> PassGraph {
  build_pass_graph(c.finish(), wb_pass_viewport())
}

///|
test "single-entity save layer is fully elided" {
  let c = Canvas::new()
  let _ = c.save_layer(paint=wb_group_paint((0.5 : Float)))
  c.draw_rect(Rect::new((10.0 : Float), (10.0 : Float), (20.0 : Float), (20.0 : Float)), wb_ok())
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 1)
  assert_eq(graph.offscreen_pass_count(), 0)
  assert_eq(graph.pass_count(), 1)
  // The group alpha was folded into the entity's paint.
  let root = graph.pass(graph.root_id())
  assert_eq(root.entity_count(), 1)
  match root.entities[0].content {
    EntityContent::Prim2D(inst) => assert_eq(inst.paint.color.a, (0.5 : Float))
    _ => fail("expected a Tier-1 entity")
  }
  // No `SaveLayer` op survives: the pass only holds save/restore + the draw.
  let mut layers = 0
  for op in root.ops() {
    match op {
      DrawOp::SaveLayer(_, _) => layers = layers + 1
      _ => ()
    }
  }
  assert_eq(layers, 0)
}

///|
test "non-overlapping multi-entity layer is elided, overlapping one is not" {
  let c = Canvas::new()
  let _ = c.save_layer(paint=wb_group_paint((0.5 : Float)))
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), wb_ok())
  c.draw_rect(Rect::new((20.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), wb_ok())
  c.draw_rect(Rect::new((40.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)), wb_ok())
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 1)
  assert_eq(graph.offscreen_pass_count(), 0)
  let root = graph.pass(graph.root_id())
  assert_eq(root.entity_count(), 3)
  for e in root.entities {
    match e.content {
      EntityContent::Prim2D(inst) => assert_eq(inst.paint.color.a, (0.5 : Float))
      _ => fail("expected prims")
    }
  }

  let c2 = Canvas::new()
  let _ = c2.save_layer(paint=wb_group_paint((0.5 : Float)))
  c2.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (20.0 : Float), (20.0 : Float)), wb_ok())
  c2.draw_rect(Rect::new((10.0 : Float), (10.0 : Float), (20.0 : Float), (20.0 : Float)), wb_ok())
  c2.restore()
  let g2 = wb_graph(c2)
  assert_eq(g2.elided_layers(), 0)
  assert_eq(g2.offscreen_pass_count(), 1)
  // The parent composites the sub-pass exactly once.
  let root2 = g2.pass(g2.root_id())
  let mut composites = 0
  for e in root2.entities {
    match e.content {
      EntityContent::SubpassComposite(_, _, _) => composites = composites + 1
      _ => ()
    }
  }
  assert_eq(composites, 1)
}

///|
test "opaque layer degrades to save restore without touching paints" {
  let c = Canvas::new()
  let _ = c.save_layer(paint=Paint::new())
  c.draw_path(
    PathBuilder::new().add_circle((30.0 : Float), (30.0 : Float), (8.0 : Float)).build(),
    Paint::fill(Color::white()),
  )
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 1)
  assert_eq(graph.offscreen_pass_count(), 0)
  let root = graph.pass(graph.root_id())
  // A solid convex fill routes to the analytic-AA/direct path, so either entity
  // kind is valid here; the assertion under test is the paint alpha.
  match root.entities[0].content {
    EntityContent::StencilCoverPath(item) => assert_eq(item.paint.color.a, (1.0 : Float))
    EntityContent::ConvexPath(item) => assert_eq(item.paint.color.a, (1.0 : Float))
    _ => fail("expected a path entity")
  }
}

///|
test "layers with filters keep their own pass and shrink to content" {
  let c = Canvas::new()
  let _ = c.save_layer(
    bounds=Rect::new((0.0 : Float), (0.0 : Float), (200.0 : Float), (200.0 : Float)),
    paint=Paint::new(image_filter=ImageFilter::Blur((4.0 : Float), (4.0 : Float), TileMode::Clamp, None)),
  )
  c.draw_rect(Rect::new((40.0 : Float), (50.0 : Float), (20.0 : Float), (10.0 : Float)), wb_ok())
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 0)
  assert_eq(graph.offscreen_pass_count(), 1)
  let child = graph.pass(1)
  // Coverage is the content grown by the filter's reach (3 sigma = 12px for a
  // sigma-4 blur), not the whole viewport and not the bare content rect: a blur
  // writes outside its geometry, so trimming to the content would clip the halo.
  assert_eq(
    child.coverage_rect(),
    Rect::new((28.0 : Float), (38.0 : Float), (44.0 : Float), (34.0 : Float)),
  )
  assert_eq(child.origin(), Point::new((28.0 : Float), (38.0 : Float)))
}

///|
test "empty clip sub-tree is culled with zero passes" {
  let c = Canvas::new()
  let _ = c.save()
  c.clip_rect(Rect::new((10.0 : Float), (10.0 : Float), (5.0 : Float), (5.0 : Float)))
  c.clip_rect(Rect::new((100.0 : Float), (100.0 : Float), (5.0 : Float), (5.0 : Float)))
  let _ = c.save_layer(paint=wb_group_paint((0.3 : Float)))
  c.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (20.0 : Float), (20.0 : Float)), wb_ok())
  c.restore()
  c.restore()
  let graph = wb_graph(c)
  // The layer cannot survive the empty clip intersection, so the whole
  // subtree is dropped: nothing is allocated, nothing is composited.
  assert_eq(graph.offscreen_pass_count(), 0)
  assert_eq(graph.pass(graph.root_id()).entity_count(), 0)
}

///|
test "layers outside the viewport are culled" {
  let c = Canvas::new()
  let _ = c.save_layer(
    bounds=Rect::new((500.0 : Float), (500.0 : Float), (50.0 : Float), (50.0 : Float)),
    paint=Paint::new(image_filter=ImageFilter::Blur((2.0 : Float), (2.0 : Float), TileMode::Clamp, None)),
  )
  c.draw_rect(Rect::new((500.0 : Float), (500.0 : Float), (40.0 : Float), (40.0 : Float)), wb_ok())
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.elided_layers(), 0)
  assert_eq(graph.offscreen_pass_count(), 0)
  assert_eq(graph.culled_passes(), 1)
}

///|
test "nested layer passes are scheduled children first" {
  let c = Canvas::new()
  let _ = c.save_layer(
    bounds=Rect::new((10.0 : Float), (10.0 : Float), (100.0 : Float), (100.0 : Float)),
    paint=Paint::new(image_filter=ImageFilter::Blur((3.0 : Float), (3.0 : Float), TileMode::Clamp, None)),
  )
  c.draw_rect(Rect::new((20.0 : Float), (20.0 : Float), (30.0 : Float), (30.0 : Float)), wb_ok())
  let _ = c.save_layer(
    bounds=Rect::new((40.0 : Float), (40.0 : Float), (60.0 : Float), (60.0 : Float)),
    paint=Paint::new(image_filter=ImageFilter::color_matrix(FixedArray::make(20, (0.0 : Float)))),
  )
  c.draw_rect(Rect::new((50.0 : Float), (50.0 : Float), (20.0 : Float), (20.0 : Float)), wb_ok())
  c.restore()
  c.restore()
  let graph = wb_graph(c)
  assert_eq(graph.offscreen_pass_count(), 2)
  let order = graph.execution_order()
  assert_eq(order.length(), 3)
  // Root is last, and every child appears before its parent.
  assert_eq(order[2], graph.root_id())
  let outer = graph.pass(1)
  let inner = graph.pass(2)
  assert_eq(inner.parent_id, Some(1))
  assert_eq(outer.parent_id, Some(0))
  let mut inner_pos = -1
  let mut outer_pos = -1
  for i = 0; i < order.length(); i = i + 1 {
    if order[i] == 2 {
      inner_pos = i
    }
    if order[i] == 1 {
      outer_pos = i
    }
  }
  assert_true(inner_pos < outer_pos)
}

///|
test "scheduler reorders disjoint same-pipeline entities only" {
  let c = Canvas::new()
  // Alternating blend modes would otherwise split into many instanced draws.
  c.draw_rect(
    Rect::new((0.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)),
    Paint::new(color=Color::rgba((1.0 : Float), (0.0 : Float), (0.0 : Float), (1.0 : Float))),
  )
  c.draw_rect(
    Rect::new((50.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)),
    Paint::new(color=Color::rgba((0.0 : Float), (1.0 : Float), (0.0 : Float), (1.0 : Float)), blend_mode=BlendMode2D::Multiply),
  )
  c.draw_rect(
    Rect::new((100.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)),
    Paint::new(color=Color::rgba((0.0 : Float), (0.0 : Float), (1.0 : Float), (1.0 : Float))),
  )
  let graph = wb_graph(c)
  assert_true(graph.reordered_entities() > 0)
  let root = graph.pass(graph.root_id())
  // Disjoint entities all survive and receive strictly increasing paint orders.
  assert_eq(root.entity_count(), 3)
  // paint_order follows the *execution* order, so the three entities carry a
  // permutation of 1..3 rather than the submission indices.
  let orders : Array[Int] = []
  for e in root.entities {
    orders.push(e.paint_order.to_int())
  }
  let seen = [false, false, false]
  for o in orders {
    assert_true(o >= 1 && o <= 3)
    seen[o - 1] = true
  }
  for v in seen {
    assert_true(v)
  }
  // The multiply blend cannot share a batch with SrcOver, so it runs last.
  let mut multiply_order = 0
  for e in root.entities {
    match e.content {
      EntityContent::Prim2D(inst) =>
        if inst.paint.blend_mode == BlendMode2D::Multiply {
          multiply_order = e.paint_order.to_int()
        }
      _ => ()
    }
  }
  assert_eq(multiply_order, 3)

  // Overlapping entities keep their submission order.
  let c2 = Canvas::new()
  let a = Paint::fill(Color::rgba((1.0 : Float), (0.0 : Float), (0.0 : Float), (1.0 : Float)))
  let b = Paint::fill(Color::rgba((0.0 : Float), (1.0 : Float), (0.0 : Float), (1.0 : Float)))
  c2.draw_rect(Rect::new((0.0 : Float), (0.0 : Float), (30.0 : Float), (30.0 : Float)), a)
  c2.draw_rect(Rect::new((10.0 : Float), (10.0 : Float), (30.0 : Float), (30.0 : Float)), b)
  let g2 = wb_graph(c2)
  assert_eq(g2.reordered_entities(), 0)
}

///|
test "damage rect prunes passes and entities" {
  let c = Canvas::new()
  for i = 0; i < 20; i = i + 1 {
    c.draw_rect(
      Rect::new(Float::from_int(i) * (20.0 : Float), (0.0 : Float), (10.0 : Float), (10.0 : Float)),
      wb_ok(),
    )
  }
  let dl = c.finish()
  let full = build_pass_graph(dl, wb_pass_viewport())
  // Rect coverage is not clamped to the viewport, so all 20 entities exist.
  assert_eq(full.pass(full.root_id()).entity_count(), 20)
  let dirty = Rect::new((0.0 : Float), (0.0 : Float), (15.0 : Float), (10.0 : Float))
  let pruned = build_pass_graph(dl, wb_pass_viewport(), damage?=Some(dirty))
  let kept = pruned.pass(pruned.root_id()).entity_count()
  assert_true(kept >= 1 && kept < 20)
  // Every kept entity touches the dirty rect.
  let root = pruned.pass(pruned.root_id())
  for e in root.entities {
    assert_true(!e.coverage.intersect(dirty).is_empty())
  }
}
