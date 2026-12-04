// Whitebox tests for M5 rich paragraph features: decoration styles, strut,
// gradient/stroke foreground paint, shadows and background highlight.

///|
test "decoration styles produce styled lines" {
  let p = ParagraphBuilder::new()
    .add_text(
      "wavy",
      style=TextStyle::new(
        font_size=(20.0 : Float),
        decoration=TextDecoration::new(underline=true, style=TextDecorationStyle::Wavy),
      ),
    )
    .add_text(
      "double",
      style=TextStyle::new(
        font_size=(20.0 : Float),
        decoration=TextDecoration::new(line_through=true, style=TextDecorationStyle::Double),
      ),
    )
    .build()
  p.layout((1000.0 : Float))
  let decos = p.decoration_lines()
  assert_true(decos.length() >= 2)
  let mut has_wavy = false
  let mut has_double = false
  for d in decos {
    if d.style == TextDecorationStyle::Wavy { has_wavy = true }
    if d.style == TextDecorationStyle::Double { has_double = true }
  }
  assert_true(has_wavy)
  assert_true(has_double)
}

///|
test "strut height enforces a minimum line box" {
  let normal = ParagraphBuilder::new()
    .add_text("x", style=TextStyle::new(font_size=(10.0 : Float)))
    .build()
  normal.layout((1000.0 : Float))
  let strutted = ParagraphBuilder::new(
    style=ParagraphStyle::new(strut_height=(60.0 : Float)),
  )
    .add_text("x", style=TextStyle::new(font_size=(10.0 : Float)))
    .build()
  strutted.layout((1000.0 : Float))
  assert_true(strutted.height() >= (60.0 : Float))
  assert_true(strutted.height() > normal.height())
}

///|
test "foreground paint and shadows propagate to placed glyphs" {
  let grad = Paint::new(shader=Shader2D::LinearGradient(
    Point::new((0.0 : Float), (0.0 : Float)),
    Point::new((100.0 : Float), (0.0 : Float)),
    [GradientStop::new((0.0 : Float), Color::from_rgba8(255, 0, 0)), GradientStop::new((1.0 : Float), Color::from_rgba8(0, 0, 255))],
    TileMode::Clamp,
  ))
  let p = ParagraphBuilder::new()
    .add_text(
      "Hi",
      style=TextStyle::new(
        font_size=(24.0 : Float),
        foreground_paint=grad,
        shadows=[BoxShadow::new(Color::from_rgba8(0, 0, 0, a=120), dx=(2.0 : Float), dy=(2.0 : Float), blur=(3.0 : Float))],
        background_color=Color::from_rgba8(255, 255, 0, a=80),
      ),
    )
    .build()
  p.layout((1000.0 : Float))
  let gs = p.placed_glyphs()
  assert_true(gs.length() > 0)
  assert_true(gs[0].foreground_paint is Some(_))
  assert_eq(gs[0].shadows.length(), 1)
  assert_true(gs[0].background_color is Some(_))
}