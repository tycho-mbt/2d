// Painter's-order scheduler (Skia Graphite `DrawOrder` / `DrawPass`).
//
// Every entity keeps a logical order that matches submission order. Entities
// that are provably independent of the ones they would jump over -- because
// their device-space coverage does not intersect -- are allowed to move earlier
// so they land in an existing batch of the same pipeline (blend mode + clip
// level). Reordering only ever crosses non-overlapping entities, so the result
// is pixel-identical for both `SrcOver` and any non-commutative blend mode.
//
// `paint_order` doubles as a monotonic depth key: `paint_order_to_z` maps it to
// a 16-bit-normalised [0, 1] value for a `LessEqual` depth test, which is what
// lets an opaque UI background reject later overdraw with early-Z.

///|
/// One schedulable draw, described by the only things that decide whether two
/// draws may be swapped: coverage, pipeline (blend) and clip level.
pub(all) struct OrderItem {
  index : Int
  coverage : Rect
  blend : BlendMode2D
  clip_depth : Int
}

///|
pub struct DrawOrderScheduler {
  priv mut overlap_tests : Int
  priv mut moved : Int
  priv mut batch_count : Int
  priv mut capped : Bool
}

///|
pub fn DrawOrderScheduler::new() -> DrawOrderScheduler {
  { overlap_tests: 0, moved: 0, batch_count: 0, capped: false }
}

///|
/// How many entities were lifted into an earlier batch by the last `schedule`.
pub fn DrawOrderScheduler::moved(self : DrawOrderScheduler) -> Int {
  self.moved
}

///|
/// Number of pipeline batches the last `schedule` produced.
pub fn DrawOrderScheduler::batch_count(self : DrawOrderScheduler) -> Int {
  self.batch_count
}

///|
/// Rect-overlap tests performed by the last `schedule` (diagnostics only).
pub fn DrawOrderScheduler::overlap_tests(self : DrawOrderScheduler) -> Int {
  self.overlap_tests
}

///|
pub fn DrawOrderScheduler::capped(self : DrawOrderScheduler) -> Bool {
  self.capped
}

///|
fn scheduler_key(item : OrderItem) -> Int {
  let depth = if item.clip_depth < 0 {
    0
  } else if item.clip_depth > 63 {
    63
  } else {
    item.clip_depth
  }
  blend_mode_index(item.blend) * 64 + depth
}

///|
const SCHEDULER_MAX_ITEMS : Int = 2048

///|
/// Return a permutation of `items` in execution order. Batches with the same
/// pipeline key coalesce whenever the moved entity does not overlap anything it
/// passes.
pub fn DrawOrderScheduler::schedule(
  self : DrawOrderScheduler,
  items : Array[OrderItem],
) -> Array[Int] {
  let n = items.length()
  self.moved = 0
  self.overlap_tests = 0
  self.batch_count = 0
  self.capped = false
  let out : Array[Int] = []
  if n == 0 {
    return out
  }
  if n > SCHEDULER_MAX_ITEMS {
    self.capped = true
    self.batch_count = n
    for i = 0; i < n; i = i + 1 {
      out.push(items[i].index)
    }
    return out
  }
  // pending[k] = (item index, batch id)
  let pending : Array[(Int, Int)] = []
  let mut next_batch = 0
  for i = 0; i < n; i = i + 1 {
    let item = items[i]
    let key = scheduler_key(item)
    // Latest batch whose key matches, plus the position right after its tail.
    let mut target_batch = -1
    let mut insert_at = 0
    let mut found = false
    let mut k = pending.length() - 1
    while k >= 0 {
      let (other, batch) = pending[k]
      if scheduler_key(items[other]) == key {
        target_batch = batch
        insert_at = k + 1
        found = true
        break
      }
      k = k - 1
    }
    let mut placed = false
    if found {
      let mut clean = true
      for j = insert_at; j < pending.length(); j = j + 1 {
        let other = items[pending[j].0]
        self.overlap_tests = self.overlap_tests + 1
        if !other.coverage.intersect(item.coverage).is_empty() {
          clean = false
          break
        }
      }
      if clean {
        pending.insert(insert_at, (i, target_batch))
        placed = true
        self.moved = self.moved + 1
      }
    }
    if !placed {
      pending.push((i, next_batch))
      next_batch = next_batch + 1
    }
  }
  self.batch_count = next_batch
  for entry in pending {
    out.push(items[entry.0].index)
  }
  out
}

///|
/// Depth value for the `paint_order`-th entity of `max_order`. The earliest
/// entity maps to ~1.0 so a `LessEqual` test keeps the front-most opaque pixel.
pub fn paint_order_to_z(paint_order : Int, max_order : Int) -> Float {
  let denom = if max_order < 1 { 1 } else { max_order + 1 }
  (1.0 : Float) - Float::from_int(paint_order) / Float::from_int(denom)
}
