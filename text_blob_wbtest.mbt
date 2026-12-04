// Whitebox tests for the TextBlob / GlyphRun zero-reshape snapshot path.

///|
test "text blob snapshots and replays placed glyphs" {
  let p = ParagraphBuilder::new()
    .add_text("Hello World", style=TextStyle::new(font_size=(16.0 : Float)))
    .build()
  p.layout((1000.0 : Float))
  let placed = p.placed_glyphs()
  let blob = p.to_text_blob()
  // Spaces are not placed glyphs; the blob holds exactly the drawn glyphs.
  assert_eq(blob.glyph_count(), placed.length())
  assert_true(blob.runs().length() >= 1)
  assert_true(blob.id() > 0)

  // Replaying the blob reconstructs the same glyph ids/positions without layout.
  let replay = Paragraph::from_text_blob(blob)
  let rg = replay.placed_glyphs()
  assert_eq(rg.length(), placed.length())
  for i = 0; i < placed.length(); i = i + 1 {
    assert_eq(rg[i].glyph_id, placed[i].glyph_id)
    assert_eq(rg[i].codepoint, placed[i].codepoint)
    assert_true(@tmath.abs_f(rg[i].x - placed[i].x) < (0.001 : Float))
    assert_true(@tmath.abs_f(rg[i].baseline_y - placed[i].baseline_y) < (0.001 : Float))
  }

  // Drawing a blob records renderable ops.
  let c = Canvas::new()
  c.draw_text_blob(blob, Point::new((10.0 : Float), (20.0 : Float)))
  assert_true(c.finish().op_count() > 0)
}

///|
test "text blob groups runs by font size and color" {
  let p = ParagraphBuilder::new()
    .add_text("red", style=TextStyle::new(font_size=(16.0 : Float), color=Color::from_rgba8(255, 0, 0)))
    .add_text("blue", style=TextStyle::new(font_size=(16.0 : Float), color=Color::from_rgba8(0, 0, 255)))
    .build()
  p.layout((1000.0 : Float))
  let blob = p.to_text_blob()
  // Two colors -> two runs.
  assert_eq(blob.runs().length(), 2)
  assert_eq(blob.glyph_count(), 7)
}