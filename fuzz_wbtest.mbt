// M6 parser fuzzing suite (pure MoonBit, deterministic mutation fuzzer).
//
// Feeds malformed byte streams, extreme floats (NaN / Inf / huge coordinates)
// and deeply nested paths through FontFace::from_bytes, Path::from_svg and
// Path::op, asserting that none panic, loop forever or exhaust memory. The
// counts here are a fast CI smoke; `examples/2d/fuzz-harness` runs the full
// 100k-iteration gate.

///|
priv struct FuzzRng {
  mut state : Int
}

///|
fn FuzzRng::new(seed : Int) -> FuzzRng {
  { state: seed }
}

///|
fn FuzzRng::next(self : FuzzRng) -> Int {
  self.state = (self.state * 1103515245 + 12345) & 0x7FFFFFFF
  self.state
}

///|
fn FuzzRng::below(self : FuzzRng, n : Int) -> Int {
  if n <= 0 {
    0
  } else {
    self.next() % n
  }
}

///|
// A spread of pathological floats for geometry fuzzing.
fn fuzz_float(rng : FuzzRng) -> Float {
  match rng.below(8) {
    0 => (0.0 : Float)
    1 => (1.0 : Float) / (0.0 : Float)        // +Inf
    2 => (-1.0 : Float) / (0.0 : Float)       // -Inf
    3 => (0.0 : Float) / (0.0 : Float)        // NaN
    4 => (1.0e30 : Float)
    5 => (-1.0e30 : Float)
    6 => Float::from_int(rng.below(2000) - 1000)
    _ => Float::from_int(rng.below(100000)) / (100.0 : Float)
  }
}

///|
fn mutate_bytes(rng : FuzzRng, src : Bytes, rounds : Int) -> Bytes {
  let arr = FixedArray::make(src.length(), (0 : Byte))
  for i = 0; i < src.length(); i = i + 1 {
    arr[i] = src[i]
  }
  for k = 0; k < rounds; k = k + 1 {
    ignore(k)
    if arr.length() == 0 {
      break
    }
    let idx = rng.below(arr.length())
    match rng.below(3) {
      0 => arr[idx] = rng.below(256).to_byte()
      1 => arr[idx] = (arr[idx].to_int() ^ (1 << rng.below(8))).to_byte()
      _ => arr[idx] = (0 : Byte)
    }
  }
  Bytes::from_array(arr[:])
}

///|
fn truncate_bytes(src : Bytes, len : Int) -> Bytes {
  let n = if len < src.length() { len } else { src.length() }
  let arr = FixedArray::make(n, (0 : Byte))
  for i = 0; i < n; i = i + 1 {
    arr[i] = src[i]
  }
  Bytes::from_array(arr[:])
}

///|
fn fuzz_fonts(iterations : Int) -> Unit {
  let corpora = [
    @image.read_file_bytes("testdata/fonts/noto-glyf_colr_1.ttf"),
    @image.read_file_bytes("testdata/fonts/noto-cff_colr_1.otf"),
    @image.read_file_bytes("testdata/fonts/Twemoji.Mozilla.ttf"),
  ]
  let rng = FuzzRng::new(0x5EED)
  for i = 0; i < iterations; i = i + 1 {
    ignore(i)
    let src = corpora[rng.below(corpora.length())]
    let mutated = mutate_bytes(rng, src, 1 + rng.below(16))
    // Must return Some/None without panicking; face_index out of range too.
    let _ = FontFace::from_bytes(mutated)
    let _ = FontFace::from_bytes(mutated, face_index=rng.below(4))
    // Truncations exercise short-buffer paths.
    let cut = rng.below(mutated.length() + 1)
    let _ = FontFace::from_bytes(truncate_bytes(mutated, cut))
  }
}

///|
fn fuzz_svg(iterations : Int) -> Unit {
  let seeds = [
    "M0 0 L10 10 C20 20 30 30 40 40 Z",
    "M10 10 Q20 20 30 10 T50 10 Z",
    "M0 0 A10 10 0 0 1 20 20 Z",
    "M0 0 l10 10 c5 5 10 10 15 15 z",
    "M0 0 H100 V100 H0 Z",
  ]
  let pool = "MLCQTAZHVmlcqtazhv0123456789.-eE "
  let rng = FuzzRng::new(0xBEEF)
  for i = 0; i < iterations; i = i + 1 {
    ignore(i)
    let base = seeds[rng.below(seeds.length())]
    let mut mutated = ""
    for c in base {
      match rng.below(5) {
        0 => mutated = mutated + pool.at(rng.below(pool.length())).to_string()
        1 => () // drop the character
        2 => mutated = mutated + " " + c.to_string()
        _ => mutated = mutated + c.to_string()
      }
    }
    let _ = Path::from_svg(mutated)
    // Extreme-coordinate variants must not panic.
    let _ = Path::from_svg("M1e30 1e30 L-1e30 -1e30 Z")
    let _ = Path::from_svg("M0 0 CNaN NaN Inf Inf 1 1 Z")
  }
}

///|
fn random_path(rng : FuzzRng) -> Path {
  let pb = PathBuilder::new()
  let n = 1 + rng.below(8)
  let _ = pb.move_to(fuzz_float(rng), fuzz_float(rng))
  for k = 0; k < n; k = k + 1 {
    ignore(k)
    match rng.below(4) {
      0 => {
        let _ = pb.line_to(fuzz_float(rng), fuzz_float(rng))
      }
      1 => {
        let _ = pb.quad_to(fuzz_float(rng), fuzz_float(rng), fuzz_float(rng), fuzz_float(rng))
      }
      2 => {
        let _ = pb.cubic_to(
          fuzz_float(rng), fuzz_float(rng),
          fuzz_float(rng), fuzz_float(rng),
          fuzz_float(rng), fuzz_float(rng),
        )
      }
      _ => {
        let _ = pb.close()
      }
    }
  }
  pb.build()
}

///|
fn fuzz_pathops(iterations : Int) -> Unit {
  let rng = FuzzRng::new(0xF00D)
  let ops = [PathOp::Union, PathOp::Intersect, PathOp::Difference, PathOp::Xor, PathOp::ReverseDifference]
  for i = 0; i < iterations; i = i + 1 {
    ignore(i)
    let a = random_path(rng)
    let b = random_path(rng)
    let op = ops[rng.below(ops.length())]
    let _ = a.op(b, op)
    let _ = a.simplify()
    let _ = a.as_winding()
  }
}

///|
test "fuzz_fonts_smoke" {
  fuzz_fonts(300)
}

///|
test "fuzz_svg_smoke" {
  fuzz_svg(300)
}

///|
test "fuzz_pathops_smoke" {
  fuzz_pathops(200)
}