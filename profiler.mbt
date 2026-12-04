// M6 RenderStats 2.0 + GPU timestamp profiler.
//
// `RenderStatsV2` wraps the existing CPU-side `RenderStats` (100% field
// compatible) with per-pass GPU timings sampled through `@rhi.TimestampPool`,
// frame-level CPU encode/submit costs and cache occupancy counters. The Chrome
// Trace exporter emits a `trace.json` that opens directly in chrome://tracing /
// Perfetto, with separate CPU and GPU tracks so a frame budget can be attributed
// pass by pass (Impeller-style profiling).

///|
// One render/compute pass timing. `gpu_us` is -1.0 when the backend has no
// timestamp support or the profiler was disabled for the frame.
pub(all) struct PassTiming {
  name : String
  cpu_us : Double
  gpu_us : Double
  draw_calls : Int
  prims : Int
}

///|
pub fn PassTiming::new(
  name : String,
  cpu_us? : Double = 0.0,
  gpu_us? : Double = -1.0,
  draw_calls? : Int = 0,
  prims? : Int = 0,
) -> PassTiming {
  { name, cpu_us, gpu_us, draw_calls, prims }
}

///|
pub(all) struct RenderStatsV2 {
  base : RenderStats
  frame_index : Int
  cpu_encode_us : Double
  cpu_submit_us : Double
  gpu_total_us : Double
  elided_save_layers : Int
  path_cache_hits : Int
  path_cache_misses : Int
  rt_pool_bytes : Int
  atlas_pages_active : Int
  atlas_plot_evictions : Int
  render_mode_used : RenderMode
  pass_timings : Array[PassTiming]
}

///|
/// Wrap a base `RenderStats` snapshot with frame-level profiling data.
pub fn RenderStatsV2::from_base(
  base : RenderStats,
  frame_index? : Int = 0,
  render_mode_used? : RenderMode = RenderMode::Raster,
  pass_timings? : Array[PassTiming] = [],
  cpu_encode_us? : Double = 0.0,
  cpu_submit_us? : Double = 0.0,
  gpu_total_us? : Double = -1.0,
  path_cache_hits? : Int = 0,
  path_cache_misses? : Int = 0,
  rt_pool_bytes? : Int = 0,
  atlas_pages_active? : Int = 0,
) -> RenderStatsV2 {
  {
    base,
    frame_index,
    cpu_encode_us,
    cpu_submit_us,
    gpu_total_us,
    elided_save_layers: base.elided_layers,
    path_cache_hits,
    path_cache_misses,
    rt_pool_bytes,
    atlas_pages_active,
    atlas_plot_evictions: base.plot_evictions,
    render_mode_used,
    pass_timings,
  }
}

///|
fn json_escape(s : String) -> String {
  let mut out = ""
  for c in s {
    match c {
      '"' => out = out + "\\\""
      '\\' => out = out + "\\\\"
      '\n' => out = out + "\\n"
      '\r' => out = out + "\\r"
      '\t' => out = out + "\\t"
      _ => out = out + c.to_string()
    }
  }
  out
}

///|
fn fmt_us(v : Double) -> String {
  // Trace timestamps are integer microseconds; keep three decimals of precision
  // by emitting the value scaled to nanoseconds-as-microseconds is unnecessary —
  // chrome://tracing accepts fractional `ts`/`dur`.
  if v < 0.0 { "0" } else { v.to_string() }
}

///|
/// Export a sequence of frames as a Chrome Trace Event JSON document. CPU pass
/// work lands on tid 1 ("CPU Encode"), GPU pass work on tid 2 ("GPU"); each
/// frame is offset by a nominal 60 fps slot so the timeline reads left-to-right.
pub fn RenderStatsV2::to_chrome_trace_json(frames : Array[RenderStatsV2]) -> String {
  let mut events = ""
  let mut first = true
  let frame_us = (16666.667 : Double)
  for f in frames {
    let base_ts = Double::from_int(f.frame_index) * frame_us
    // Frame-level CPU markers.
    let frame_rows : Array[(String, Double, Double, Int)] = [
      ("FrameEncode", base_ts, f.cpu_encode_us, 1),
      ("FrameSubmit", base_ts + f.cpu_encode_us, f.cpu_submit_us, 1),
    ]
    for row in frame_rows {
      let (name, ts, dur, tid) = row
      if dur <= 0.0 { continue }
      if !first { events = events + "," }
      first = false
      events = events + "{\"name\":\"" + json_escape(name) + "\",\"cat\":\"frame\",\"ph\":\"X\",\"ts\":\"" +
        fmt_us(ts) + "\",\"dur\":\"" + fmt_us(dur) + "\",\"pid\":1,\"tid\":" + tid.to_string() + "}"
    }
    let mut gpu_cursor = base_ts
    for p in f.pass_timings {
      // CPU track.
      if p.cpu_us > 0.0 {
        if !first { events = events + "," }
        first = false
        events = events + "{\"name\":\"" + json_escape(p.name) + "\",\"cat\":\"cpu\",\"ph\":\"X\",\"ts\":\"" +
          fmt_us(base_ts) + "\",\"dur\":\"" + fmt_us(p.cpu_us) + "\",\"pid\":1,\"tid\":1}"
      }
      // GPU track (skip when unsupported).
      if p.gpu_us >= 0.0 {
        if !first { events = events + "," }
        first = false
        events = events + "{\"name\":\"" + json_escape(p.name) + "\",\"cat\":\"gpu\",\"ph\":\"X\",\"ts\":\"" +
          fmt_us(gpu_cursor) + "\",\"dur\":\"" + fmt_us(p.gpu_us) + "\",\"pid\":1,\"tid\":2}"
        gpu_cursor = gpu_cursor + p.gpu_us
      }
    }
  }
  "{\"displayTimeUnit\":\"ms\",\"traceEvents\":[" + events + "]}"
}

///|
// A thin named-slot wrapper over `@rhi.TimestampPool`. Each pass reserves two
// query indices (begin/end); `resolve` turns them into `PassTiming`s after the
// frame's commands have been submitted and waited on.
pub struct GpuProfiler {
  priv pool : @rhi.TimestampPool
  priv names : Array[String]
  priv mut count : Int
}

///|
/// Create a profiler with capacity for `max_passes` passes (2 queries each).
pub fn GpuProfiler::new(
  dev : @rhi.Device,
  max_passes : Int,
) -> GpuProfiler raise @rhi.RhiError {
  { pool: dev.create_timestamp_pool(max_passes * 2), names: [], count: 0 }
}

///|
pub fn GpuProfiler::destroy(self : GpuProfiler) -> Unit {
  self.pool.destroy()
}

///|
pub fn GpuProfiler::reset(self : GpuProfiler, cmd : @rhi.CommandBuffer) -> Unit {
  self.names.clear()
  self.count = 0
  cmd.reset_timestamps(self.pool)
}

///|
/// Reserve a pass and write its begin timestamp. Returns the pass index.
pub fn GpuProfiler::begin_pass(
  self : GpuProfiler,
  cmd : @rhi.CommandBuffer,
  name : String,
) -> Int {
  let idx = self.count
  self.names.push(name)
  self.count = idx + 1
  cmd.write_timestamp(self.pool, idx * 2, true)
  idx
}

///|
pub fn GpuProfiler::end_pass(
  self : GpuProfiler,
  cmd : @rhi.CommandBuffer,
  idx : Int,
) -> Unit {
  cmd.write_timestamp(self.pool, idx * 2 + 1, false)
}

///|
/// Resolve all reserved passes into timings (GPU microseconds). Call after the
/// frame has completed; unsupported queries yield -1.0.
pub fn GpuProfiler::resolve(self : GpuProfiler) -> Array[PassTiming] {
  let out : Array[PassTiming] = []
  for i = 0; i < self.count; i = i + 1 {
    let gpu_us = try {
      self.pool.elapsed_ms(i * 2, i * 2 + 1) * (1000.0 : Double)
    } catch {
      _ => (-1.0 : Double)
    }
    out.push(PassTiming::new(self.names[i], gpu_us~))
  }
  out
}