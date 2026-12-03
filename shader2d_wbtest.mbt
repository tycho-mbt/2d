// White-box tests for the M4 shader model extensions (CPU reference models).

///|
fn conical_stop_color(offset : Float, r : Float, g : Float, b : Float) -> GradientStop {
  GradientStop::new(offset, Color::rgba(r, g, b, (1.0 : Float)))
}

///|
test "TwoPointConical: radial mode parameterization" {
  // Coincident centers: t = (|p - c| - r0) / dr.
  let canon = ConicalCanonical::new(
    Point::new((0.0 : Float), (0.0 : Float)),
    (1.0 : Float),
    Point::new((0.0 : Float), (0.0 : Float)),
    (3.0 : Float),
  )
  assert_eq(true, canon.radial)
  // On the start circle boundary -> t = 0.
  let on_start = canon.eval(Point::new((1.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(on_start) < (1.0e-5 : Float))
  // Halfway between the circles (radius 2) -> t = 0.5.
  let mid = canon.eval(Point::new((2.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(mid - (0.5 : Float)) < (1.0e-5 : Float))
  // On the end circle boundary -> t = 1.
  let on_end = canon.eval(Point::new((3.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(on_end - (1.0 : Float)) < (1.0e-5 : Float))
}

///|
test "TwoPointConical: focal mode roots match the quadratic solution" {
  // Growing circles, offset end center: the classic focal case.
  let canon = ConicalCanonical::new(
    Point::new((0.0 : Float), (0.0 : Float)),
    (1.0 : Float),
    Point::new((0.5 : Float), (0.0 : Float)),
    (2.0 : Float),
  )
  assert_eq(true, canon.radial == false)
  // A point on the start circle boundary (far side) solves |p - C(t)| = r(t)
  // with t = 0 (the smaller valid root wins).
  let t = canon.eval(Point::new((-1.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t) < (1.0e-4 : Float))
  // Between the circles along the axis: |1.5 - 0.5t| = 1 + t -> t = 1/3.
  let t2 = canon.eval(Point::new((1.5 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t2 - (1.0 / 3.0)) < (1.0e-4 : Float))
  // Deep behind the focal point: only the t = 2 root has r >= 0; it lies
  // outside [0, 1] and tiling clamps it.
  let t3 = canon.eval(Point::new((-2.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t3 - (2.0 : Float)) < (1.0e-4 : Float))
}

///|
test "TwoPointConical: strip case (equal radii)" {
  // r0 == r1 == 1, centers 2 apart. Skia's strip layout takes the larger
  // root t = x' + sqrt(r0'^2 - y'^2): t = 0 on the far edge of the start
  // circle, 1 at the tangent point, 2 on the far edge of the end circle.
  let canon = ConicalCanonical::new(
    Point::new((0.0 : Float), (0.0 : Float)),
    (1.0 : Float),
    Point::new((2.0 : Float), (0.0 : Float)),
    (1.0 : Float),
  )
  let t0 = canon.eval(Point::new((-1.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t0) < (1.0e-4 : Float))
  let t1 = canon.eval(Point::new((1.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t1 - (1.0 : Float)) < (1.0e-4 : Float))
  let t2 = canon.eval(Point::new((3.0 : Float), (0.0 : Float)))
  assert_true(@tmath.abs_f(t2 - (2.0 : Float)) < (1.0e-4 : Float))
  // Off-axis points stay on the circle family: (0, 1) sits on the start
  // circle's top, x' = 0, y' = 0.5 -> t = sqrt(0.25 - 0.25) = 0.
  let ttop = canon.eval(Point::new((0.0 : Float), (1.0 : Float)))
  assert_true(@tmath.abs_f(ttop) < (1.0e-4 : Float))
  // Outside the strip (|y'| > r0') there is no real root.
  let tout = canon.eval(Point::new((1.0 : Float), (1.5 : Float)))
  assert_true(tout < (0.0 : Float))
}

///|
test "TwoPointConical: smart constructor folds degenerate cases" {
  let stops = [conical_stop_color((0.0 : Float), 1.0, 0.0, 0.0)]
  // Coincident centers, equal radii -> solid.
  match Shader2D::two_point_conical(
    Point::new((0.0 : Float), (0.0 : Float)),
    (2.0 : Float),
    Point::new((0.0 : Float), (0.0 : Float)),
    (2.0 : Float),
    stops,
    TileMode::Clamp,
  ) {
    Shader2D::Solid(_) => ()
    _ => fail("degenerate conical should fold to Solid")
  }
  // Coincident centers, r0 == 0 -> plain radial.
  match Shader2D::two_point_conical(
    Point::new((1.0 : Float), (1.0 : Float)),
    (0.0 : Float),
    Point::new((1.0 : Float), (1.0 : Float)),
    (4.0 : Float),
    stops,
    TileMode::Repeat,
  ) {
    Shader2D::RadialGradient(_, r, _, _) =>
      assert_true(@tmath.abs_f(r - (4.0 : Float)) < (1.0e-5 : Float))
    _ => fail("zero-radius conical should fold to RadialGradient")
  }
}

///|
test "Perlin: deterministic, bounded, octave- and seed-sensitive" {
  let v1 = perlin_noise_cpu(
    NoiseKind::FractalNoise,
    (0.05 : Float),
    (0.05 : Float),
    3,
    (7.0 : Float),
    (12.3 : Float),
    (4.5 : Float),
    0,
  )
  let v2 = perlin_noise_cpu(
    NoiseKind::FractalNoise,
    (0.05 : Float),
    (0.05 : Float),
    3,
    (7.0 : Float),
    (12.3 : Float),
    (4.5 : Float),
    0,
  )
  assert_eq(v1, v2)
  assert_true(v1 >= (0.0 : Float) && v1 <= (1.0 : Float))
  // A different seed moves the field.
  let v3 = perlin_noise_cpu(
    NoiseKind::FractalNoise,
    (0.05 : Float),
    (0.05 : Float),
    3,
    (8.0 : Float),
    (12.3 : Float),
    (4.5 : Float),
    0,
  )
  assert_true(v1 != v3)
  // Turbulence is non-negative.
  let tv = perlin_noise_cpu(
    NoiseKind::Turbulence,
    (0.05 : Float),
    (0.05 : Float),
    4,
    (1.0 : Float),
    (3.0 : Float),
    (3.0 : Float),
    2,
  )
  assert_true(tv >= (0.0 : Float) && tv <= (1.0 : Float))
  // Octave counts clamp to [1, 8] without changing the range.
  let v9 = perlin_noise_cpu(
    NoiseKind::FractalNoise,
    (0.05 : Float),
    (0.05 : Float),
    99,
    (7.0 : Float),
    (12.3 : Float),
    (4.5 : Float),
    0,
  )
  assert_true(v9 >= (0.0 : Float) && v9 <= (1.0 : Float))
}

///|
test "BlendShader: solid/solid folds through the W3C model" {
  let red = Color::rgba(1.0, 0.0, 0.0, (1.0 : Float))
  let blue = Color::rgba(0.0, 0.0, 1.0, (1.0 : Float))
  let folded = Shader2D::blend(
    BlendMode2D::Multiply,
    Shader2D::Solid(blue),
    Shader2D::Solid(red),
  )
  match folded {
    Shader2D::Solid(c) => {
      let expect = blend_straight(BlendMode2D::Multiply, red, blue)
      assert_true(@tmath.abs_f(c.r - expect.r) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(c.g - expect.g) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(c.b - expect.b) < (1.0e-6 : Float))
    }
    _ => fail("solid/solid blend should fold")
  }
  // Gradient operand stays un-folded.
  let stops = [conical_stop_color((0.0 : Float), 1.0, 0.0, 0.0)]
  let mixed = Shader2D::blend(
    BlendMode2D::Multiply,
    Shader2D::LinearGradient(
      Point::new((0.0 : Float), (0.0 : Float)),
      Point::new((1.0 : Float), (0.0 : Float)),
      stops,
      TileMode::Clamp,
    ),
    Shader2D::Solid(red),
  )
  match mixed {
    Shader2D::BlendShader(_, d, s) => {
      match d {
        Shader2D::LinearGradient(_, _, _, _) => ()
        _ => fail("dst child should be preserved")
      }
      match s {
        Shader2D::Solid(_) => ()
        _ => fail("src child should be preserved")
      }
    }
    _ => fail("gradient/solid blend must not fold")
  }
}

///|
test "BlendShader: nested composition keeps both levels" {
  let stops = [conical_stop_color((0.0 : Float), 1.0, 0.0, 0.0)]
  let grad = Shader2D::LinearGradient(
    Point::new((0.0 : Float), (0.0 : Float)),
    Point::new((1.0 : Float), (0.0 : Float)),
    stops,
    TileMode::Clamp,
  )
  let inner = Shader2D::blend(
    BlendMode2D::Multiply,
    grad,
    Shader2D::Solid(Color::rgba(0.9, 0.6, 0.2, (1.0 : Float))),
  )
  let nested = Shader2D::blend(
    BlendMode2D::Screen,
    inner,
    Shader2D::Solid(Color::rgba(0.15, 0.25, 0.55, (1.0 : Float))),
  )
  match nested {
    Shader2D::BlendShader(outer_mode, d, s) => {
      assert_eq(outer_mode, BlendMode2D::Screen)
      match d {
        Shader2D::BlendShader(inner_mode, _, _) =>
          assert_eq(inner_mode, BlendMode2D::Multiply)
        _ => fail("inner blend level should be preserved")
      }
      match s {
        Shader2D::Solid(_) => ()
        _ => fail("outer solid should be preserved")
      }
    }
    _ => fail("nested blend must not fold")
  }
  // An all-solid nest collapses level by level to a single solid.
  let folded = Shader2D::blend(
    BlendMode2D::Screen,
    Shader2D::blend(
      BlendMode2D::Multiply,
      Shader2D::Solid(Color::rgba(0.8, 0.2, 0.1, (1.0 : Float))),
      Shader2D::Solid(Color::rgba(0.3, 0.7, 0.4, (1.0 : Float))),
    ),
    Shader2D::Solid(Color::rgba(0.1, 0.2, 0.6, (1.0 : Float))),
  )
  match folded {
    Shader2D::Solid(_) => ()
    _ => fail("all-solid nest should fold to a solid")
  }
}

///|
test "LocalMatrix: linear-gradient fold and similarity radial fold" {
  let stops = [conical_stop_color((0.0 : Float), 1.0, 0.0, 0.0)]
  let m = Matrix3::concat(
    Matrix3::translate((10.0 : Float), (20.0 : Float)),
    Matrix3::scale((2.0 : Float), (2.0 : Float)),
  )
  // Linear gradient folds exactly: endpoints map through the matrix.
  let lin = Shader2D::local_matrix(
    m,
    Shader2D::LinearGradient(
      Point::new((0.0 : Float), (0.0 : Float)),
      Point::new((8.0 : Float), (0.0 : Float)),
      stops,
      TileMode::Clamp,
    ),
  )
  match lin {
    Shader2D::LinearGradient(p0, p1, _, _) => {
      assert_true(@tmath.abs_f(p0.x - (10.0 : Float)) < (1.0e-5 : Float))
      assert_true(@tmath.abs_f(p0.y - (20.0 : Float)) < (1.0e-5 : Float))
      assert_true(@tmath.abs_f(p1.x - (26.0 : Float)) < (1.0e-5 : Float))
    }
    _ => fail("linear child should fold")
  }
  // Uniform-scale radial folds: center maps, radius scales.
  let rad = Shader2D::local_matrix(
    m,
    Shader2D::RadialGradient(
      Point::new((0.0 : Float), (0.0 : Float)),
      (5.0 : Float),
      stops,
      TileMode::Clamp,
    ),
  )
  match rad {
    Shader2D::RadialGradient(c, r, _, _) => {
      assert_true(@tmath.abs_f(c.x - (10.0 : Float)) < (1.0e-5 : Float))
      assert_true(@tmath.abs_f(r - (10.0 : Float)) < (1.0e-5 : Float))
    }
    _ => fail("similarity radial should fold")
  }
  // A non-uniform scale stays wrapped for the per-fragment inverse path.
  let skew = Matrix3::affine(
    (2.0 : Float),
    (0.0 : Float),
    (1.0 : Float),
    (3.0 : Float),
    (0.0 : Float),
    (0.0 : Float),
  )
  let wrapped = Shader2D::local_matrix(
    skew,
    Shader2D::RadialGradient(
      Point::new((0.0 : Float), (0.0 : Float)),
      (5.0 : Float),
      stops,
      TileMode::Clamp,
    ),
  )
  match wrapped {
    Shader2D::LocalMatrix(_, _) => ()
    _ => fail("non-similarity radial must stay wrapped")
  }
  // Nested wrappers compose.
  let nested = Shader2D::local_matrix(
    m,
    Shader2D::LocalMatrix(
      Matrix3::translate((5.0 : Float), (0.0 : Float)),
      Shader2D::Solid(Color::white()),
    ),
  )
  match nested {
    Shader2D::Solid(_) => ()
    _ => fail("solid child should fold through nesting")
  }
}

///|
test "wrapper_child_channels: supported kinds and budget rejections" {
  let stops = [conical_stop_color((0.0 : Float), 1.0, 0.0, 0.0)]
  // Gradient children report their dense codes.
  match Shader2D::wrapper_child_channels(
    Shader2D::LinearGradient(
      Point::new((0.0 : Float), (0.0 : Float)),
      Point::new((1.0 : Float), (1.0 : Float)),
      stops,
      TileMode::Repeat,
    ),
  ) {
    Some((gt, a, _b, _c, d, _ex, tile, _s)) => {
      assert_eq(gt, 1)
      assert_eq(tile, TileMode::Repeat)
      assert_true(@tmath.abs_f(a - (0.0 : Float)) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(d - (1.0 : Float)) < (1.0e-6 : Float))
    }
    None => fail("linear child should be inline-capable")
  }
  match Shader2D::wrapper_child_channels(
    Shader2D::PerlinNoise(NoiseKind::Turbulence, (0.1 : Float), (0.2 : Float), 3, (5.0 : Float)),
  ) {
    Some((gt, fx, fy, oct, seed, kind, _t, _s)) => {
      assert_eq(gt, 6)
      assert_true(@tmath.abs_f(fx - (0.1 : Float)) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(fy - (0.2 : Float)) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(oct - (3.0 : Float)) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(seed - (5.0 : Float)) < (1.0e-6 : Float))
      assert_true(@tmath.abs_f(kind - (1.0 : Float)) < (1.0e-6 : Float))
    }
    None => fail("perlin child should be inline-capable")
  }
  // Image patterns and nested wrappers exceed the channel budget.
  let img = Image2D::from_bytes(2, 2, Bytes::make(16, (255 : Byte)))
  assert_eq(
    true,
    Shader2D::wrapper_child_channels(
      Shader2D::ImagePattern(
        img,
        Matrix3::identity(),
        SamplingOptions::linear(),
        TileMode::Clamp,
        TileMode::Clamp,
      ),
    ) is None,
  )
}
