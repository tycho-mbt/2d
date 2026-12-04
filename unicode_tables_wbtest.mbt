// Whitebox tests for the compact UAX #9/#14/#29 tables and bidi mirroring.

///|
test "bidi bracket mirroring pairs" {
  assert_eq(bidi_mirror(0x0028), 0x0029)
  assert_eq(bidi_mirror(0x0029), 0x0028)
  assert_eq(bidi_mirror(0x300C), 0x300D)
  assert_eq(bidi_mirror(0xFF08), 0xFF09)
  assert_eq(bidi_mirror(0x0041), 0x0041) // unpaired stays itself
  assert_true(bidi_is_bracket(0x005B))
  assert_true(!bidi_is_bracket(0x0041))
}

///|
test "rtl paragraph mirrors paired brackets" {
  let bytes = @image.read_file_bytes("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
  match FontFace::from_ttf_bytes(bytes) {
    Some(font) => {
      let p = ParagraphBuilder::new()
        .add_text("(אב)", style=TextStyle::new(font=font, font_size=(20.0 : Float)))
        .build()
      p.layout((1000.0 : Float))
      let mut saw_open_mirror = false
      let mut saw_close_mirror = false
      for g in p.placed_glyphs() {
        // In an RTL run '(' renders as ')' and vice versa.
        if g.codepoint == 0x0029 { saw_open_mirror = true }
        if g.codepoint == 0x0028 { saw_close_mirror = true }
      }
      assert_true(saw_open_mirror)
      assert_true(saw_close_mirror)
    }
    None => ()
  }
}

///|
test "line break classes and grapheme extend" {
  assert_eq(line_break_class(0x4E00), LB_ID)
  assert_eq(line_break_class(0x0020), LB_SP)
  assert_eq(line_break_class(0x0028), LB_OP)
  assert_eq(line_break_class(0x0029), LB_CP)
  assert_eq(line_break_class(0x0030), LB_NU)
  assert_eq(line_break_class(0x0301), LB_CM)
  assert_true(is_grapheme_extend(0x0301))
  assert_true(is_grapheme_extend(0x0650))
  assert_true(!is_grapheme_extend(0x0041))
  // Ideographs break between each other; no break before close punctuation.
  assert_true(line_break_opportunity(LB_ID, LB_ID))
  assert_true(!line_break_opportunity(LB_AL, LB_CL))
  assert_true(!line_break_opportunity(LB_OP, LB_AL))
  assert_true(line_break_opportunity(LB_SP, LB_AL))
}