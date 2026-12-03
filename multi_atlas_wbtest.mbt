// White-box tests for the M4 multi-page plot-LRU atlas.

///|
test "MultiPageAtlas: packing, growth and eviction" {
  // 64px pages, 16px plots -> 4x4 cells per page, 2 pages.
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=2,
    format=@rhi.TextureFormat::R8,
  )
  atlas.begin_frame(0)
  // Fill page 0 with 4x4-pixel slots (16 per plot, 256 on the page).
  let px = Bytes::make(4 * 4, (0 : Byte))
  let first : Array[AtlasLocator] = []
  for i = 0; i < 256; i = i + 1 {
    match atlas.alloc(4, 4, px) {
      Some(loc) => {
        assert_eq(loc.page_index, 0)
        first.push(loc)
      }
      None => fail("alloc \{i} should fit on page 0")
    }
  }
  assert_eq(atlas.page_count(), 1)
  // The next alloc must grow into page 1, not reset page 0.
  let spill = match atlas.alloc(4, 4, px) {
    Some(loc) => loc
    None => fail("spill alloc should grow into page 1")
  }
  assert_eq(spill.page_index, 1)
  assert_eq(atlas.page_count(), 2)
  assert_eq(atlas.full_reset_count(), 0)
  // All page-0 placements still validate.
  for loc in first {
    assert_eq(true, atlas.touch(loc))
  }
  atlas.destroy()
}

///|
test "MultiPageAtlas: plot eviction respects the safety window" {
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=1,
    format=@rhi.TextureFormat::R8,
  )
  atlas.begin_frame(0)
  let px = Bytes::make(16, (0 : Byte))
  // Exactly fill the single page: 256 slots of 4x4.
  let hot : Array[AtlasLocator] = []
  for i = 0; i < 256; i = i + 1 {
    match atlas.alloc(4, 4, px) {
      Some(loc) => hot.push(loc)
      None => fail("initial fill should fit")
    }
  }
  // Nothing has aged: eviction is blocked, the next alloc overflows.
  atlas.begin_frame(1)
  assert_eq(true, atlas.alloc(4, 4, px) is None)
  assert_eq(atlas.overflow_count(), 1)
  assert_eq(atlas.full_reset_count(), 0)
  // After the 2-frame in-flight window the head plot becomes recyclable.
  atlas.begin_frame(4)
  let rec = match atlas.alloc(4, 4, px) {
    Some(loc) => loc
    None => fail("aged plot should be evictable")
  }
  assert_eq(atlas.plot_evictions(), 1)
  assert_eq(atlas.full_reset_count(), 0)
  // Every locator into the evicted plot fails its generation check.
  let evicted_plot = rec.plot_index
  let mut invalid = 0
  for loc in hot {
    if loc.plot_index == evicted_plot {
      if atlas.touch(loc) == false {
        invalid = invalid + 1
      }
    } else {
      assert_eq(true, atlas.touch(loc))
    }
  }
  assert_eq(true, invalid > 0)
  atlas.destroy()
}

///|
test "MultiPageAtlas: touch marks plots hot and keeps them resident" {
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=1,
    format=@rhi.TextureFormat::R8,
  )
  let px = Bytes::make(16, (0 : Byte))
  atlas.begin_frame(0)
  let keep = match atlas.alloc(4, 4, px) {
    Some(loc) => loc
    None => fail("alloc failed")
  }
  for i = 0; i < 255; i = i + 1 {
    let _ = atlas.alloc(4, 4, px)
  }
  // Touch the first plot every frame: it must never become the LRU head.
  for f = 1; f < 8; f = f + 1 {
    atlas.begin_frame(f)
    assert_eq(true, atlas.touch(keep))
    if f >= 4 {
      let _ = atlas.alloc(4, 4, px)
    }
  }
  assert_eq(true, atlas.touch(keep))
  atlas.destroy()
}

///|
test "MultiPageAtlas: oversize blocks span multiple cells" {
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=1,
    format=@rhi.TextureFormat::R8,
  )
  atlas.begin_frame(0)
  let px = Bytes::make(24 * 30, (0 : Byte))
  // 24x30 spans 2x2 cells.
  let big = match atlas.alloc(24, 30, px) {
    Some(loc) => loc
    None => fail("oversize alloc should occupy a 2x2 cell block")
  }
  assert_eq(atlas.active_plots(), 1)
  let plot = atlas.plots[big.plot_index]
  assert_eq(plot.span_x, 2)
  assert_eq(plot.span_y, 2)
  // A 4x4 alloc fits in the block remnant (right strip is 8x32); a 10x4
  // alloc exceeds every free strip and therefore claims a fresh cell.
  let tiny_px = Bytes::make(4, (0 : Byte))
  let _ = atlas.alloc(4, 4, tiny_px)
  assert_eq(atlas.active_plots(), 1)
  let small_px = Bytes::make(10 * 4, (0 : Byte))
  let _ = atlas.alloc(10, 4, small_px)
  assert_eq(atlas.active_plots(), 2)
  assert_eq(true, atlas.touch(big))
  atlas.destroy()
}

///|
test "MultiPageAtlas: locators carry page-local coordinates across plots" {
  // Regression: a placement in any plot but the first must be offset by the
  // plot's grid origin, otherwise uploads land on top of page (0, 0).
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=1,
    format=@rhi.TextureFormat::R8,
  )
  atlas.begin_frame(0)
  let full = Bytes::make(16 * 16, (0 : Byte))
  // Four full-plot allocations claim cells (0,0)..(3,0) in row-major order.
  let origins = [(0, 0), (16, 0), (32, 0), (48, 0)]
  for i = 0; i < 4; i = i + 1 {
    match atlas.alloc(16, 16, full) {
      Some(loc) => {
        assert_eq(loc.x, origins[i].0)
        assert_eq(loc.y, origins[i].1)
      }
      None => fail("full-plot alloc \{i}")
    }
  }
  // Row 1 is exhausted: a 4x4 claims cell (0,1) at page (0,16), and the next
  // 4x4 packs beside it inside the same plot at page (4,16).
  let small = Bytes::make(4 * 4, (0 : Byte))
  let e = match atlas.alloc(4, 4, small) {
    Some(loc) => loc
    None => fail("first small alloc")
  }
  assert_eq(e.x, 0)
  assert_eq(e.y, 16)
  let f = match atlas.alloc(4, 4, small) {
    Some(loc) => loc
    None => fail("second small alloc")
  }
  assert_eq(f.plot_index, e.plot_index)
  assert_eq(f.x, 4)
  assert_eq(f.y, 16)
  atlas.destroy()
}

///|
test "MultiPageAtlas: reset invalidates every locator" {
  let atlas = MultiPageAtlas::new(
    page_size=64,
    plot_size=16,
    max_pages=2,
    format=@rhi.TextureFormat::R8,
  )
  atlas.begin_frame(0)
  let px = Bytes::make(4, (0 : Byte))
  let locs : Array[AtlasLocator] = []
  for i = 0; i < 40; i = i + 1 {
    match atlas.alloc(4, 4, px) {
      Some(loc) => locs.push(loc)
      None => ()
    }
  }
  atlas.reset()
  assert_eq(atlas.full_reset_count(), 1)
  for loc in locs {
    assert_eq(true, atlas.touch(loc) == false)
  }
  atlas.destroy()
}
