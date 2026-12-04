// Whitebox tests for CFF/CFF2 outlines, TTC collections and COLRv0/v1 color
// glyphs. Fonts are optional fixtures; each test skips when its font is absent.

///|
fn near(a : Float, b : Float, eps : Float) -> Bool {
  @tmath.abs_f(a - b) <= eps
}

///|
test "CFF outline parsing and glyph path (Manjari)" {
  let bytes = @image.read_file_bytes(
    "/usr/share/fonts/opentype/malayalam/Manjari-Regular.otf",
  )
  match FontFace::from_bytes(bytes) {
    Some(font) => {
      assert_eq(font.outline_format(), FontOutlineFormat::Cff1)
      let gid = font.glyph_id(65) // 'A'
      assert_eq(gid, 688)
      // At size == upem the advance in px equals the font-unit advance.
      assert_true(near(font.glyph_advance(gid, (2048.0 : Float)), (1350.0 : Float), (1.0 : Float)))
      match font.glyph_path(gid, (2048.0 : Float)) {
        Some(path) => {
          let b = path.bounds()
          // fontTools bounds (50, -23, 1300, 1383) y-up -> y-down (-1383, 23).
          // The polyline flattening approximates curve extrema within a few units.
          assert_true(near(b.x, (50.0 : Float), (15.0 : Float)))
          assert_true(near(b.right(), (1300.0 : Float), (15.0 : Float)))
          assert_true(near(b.y, (-1383.0 : Float), (15.0 : Float)))
          assert_true(near(b.bottom(), (23.0 : Float), (15.0 : Float)))
        }
        None => assert_true(false)
      }
      // Rasterization must produce a non-empty coverage bitmap.
      let (ox, oy, w, h, px) = font.rasterize_bitmap(gid, 65, (48.0 : Float), false, false)
      assert_true(w > 0 && h > 0)
      let _ = (ox, oy)
      let mut ink = 0
      for v in px {
        if v.to_int() > 0 {
          ink = ink + 1
        }
      }
      assert_true(ink > 20)
    }
    None => ()
  }
}

///|
test "TTC collection face selection (Noto Sans CJK)" {
  let bytes = @image.read_file_bytes(
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
  )
  if bytes.length() > 0 {
    assert_eq(FontFace::collection_count(bytes), 10)
    match FontFace::from_bytes(bytes, face_index=1) {
      Some(font) => {
        assert_eq(font.outline_format(), FontOutlineFormat::Cff1)
        // A CJK ideograph must resolve and rasterize.
        let gid = font.glyph_id(0x4E00)
        assert_true(gid > 0)
        let (_ox, _oy, w, h, _px) = font.rasterize_bitmap(gid, 0x4E00, (32.0 : Float), false, false)
        assert_true(w > 0 && h > 0)
      }
      None => assert_true(false)
    }
    assert_true(FontFace::from_bytes(bytes, face_index=99) is None)
  }
}

///|
test "CFF2 outline format detection" {
  let bytes = @image.read_file_bytes("testdata/fonts/noto-cff2_colr_1.otf")
  match FontFace::from_bytes(bytes) {
    Some(font) => {
      assert_eq(font.outline_format(), FontOutlineFormat::Cff2)
      let gid = font.glyph_id(0x1F600)
      assert_eq(font.color_glyph_kind(gid), ColorGlyphKind::ColrV1)
    }
    None => ()
  }
}

///|
test "COLRv1 vector color glyph renders paint tree" {
  let bytes = @image.read_file_bytes("testdata/fonts/noto-glyf_colr_1.ttf")
  match FontFace::from_bytes(bytes) {
    Some(font) => {
      let gid = font.glyph_id(0x1F600)
      assert_eq(font.color_glyph_kind(gid), ColorGlyphKind::ColrV1)
      let c = Canvas::new()
      let ok = font.render_colr_glyph(c, gid, (64.0 : Float), Color::white())
      assert_true(ok)
      let dl = c.finish()
      assert_true(dl.op_count() > 0)
      // A non-color glyph reports no COLR definition.
      assert_eq(font.color_glyph_kind(font.glyph_id(65)), ColorGlyphKind::Uncolored)
    }
    None => ()
  }
}

///|
test "COLRv0 layered color glyph (Twemoji)" {
  let bytes = @image.read_file_bytes("testdata/fonts/Twemoji.Mozilla.ttf")
  match FontFace::from_bytes(bytes) {
    Some(font) => {
      let gid = font.glyph_id(0x1F600)
      assert_eq(font.color_glyph_kind(gid), ColorGlyphKind::ColrV0)
      let c = Canvas::new()
      let ok = font.render_colr_glyph(c, gid, (48.0 : Float), Color::white())
      assert_true(ok)
      assert_true(c.finish().op_count() > 0)
    }
    None => ()
  }
}