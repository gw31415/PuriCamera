import CoreVideo
import Darwin
import Foundation

@testable import PuriCamera

let file = try ModelFile(URL(fileURLWithPath: CommandLine.arguments[1]))
let view = try Renderer(Avatar(file), preview: true)
let out = try Renderer(Avatar(file))
let samples = try JSONDecoder().decode(
  [[String: Float]].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
let engine = try PoseEngine(file)
let draft = try PoseEngine(file)
var settings = Profile()
settings.model = file.id
guard !samples.isEmpty, let duration = Double(CommandLine.arguments[3]),
  (1...3600).contains(duration)
else { throw Failure("expected samples and a duration of 1–3600 seconds") }
var n = 0
var next = 0
var dropped = 0
let began = ProcessInfo.processInfo.systemUptime
var thermal = [0, 0, 0, 0]
var cpu = rusage()
var timings = [[Double]](repeating: [], count: 4)
func record(_ ix: Int, _ ms: Double) { timings[ix].append(ms) }
func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
func stats() {
  let elapsed = ProcessInfo.processInfo.systemUptime - began
  getrusage(RUSAGE_SELF, &cpu)
  let times = timings.map { x -> String in
    let s = x.sorted()
    return [50, 95, 99].map { String(format: "%.4f", s[s.count * $0 / 100]) }.joined(separator: "/")
  }
  print(
    String(
      format: "elapsed %.1fs frames %d fps %.3f missed %d CPU %.1f%% peakRSS %.1fMiB", elapsed, n,
      Double(n) / elapsed, dropped, (seconds(cpu.ru_utime) + seconds(cpu.ru_stime)) * 100 / elapsed,
      Double(cpu.ru_maxrss) / 1_048_576), "thermal", thermal,
    "p50/95/99 ms pose/previewPose/combinedGPU/total", times)
  fflush(stdout)
}
while true {
  let t = began + Double(next) / 30
  let age = ProcessInfo.processInfo.systemUptime - began
  if age >= duration { break }
  let delay = t - ProcessInfo.processInfo.systemUptime
  if delay > 0 { Thread.sleep(forTimeInterval: delay) }
  if t - began >= duration { break }
  let heat = ProcessInfo.processInfo.thermalState
  if heat == .serious || heat == .critical {
    if n > 0 { stats() }
    fputs("check-replay: benchmark stopped early due to thermal pressure\n", stderr)
    exit(EXIT_FAILURE)
  }
  thermal[heat.rawValue] += 1
  try autoreleasepool {
    let raw = samples[next % samples.count]
    let t0 = ProcessInfo.processInfo.systemUptime
    let v = engine.values(raw, settings)
    let t1 = ProcessInfo.processInfo.systemUptime
    let w = draft.values(raw, settings)
    let t2 = ProcessInfo.processInfo.systemUptime
    guard let a = out.draw(v), let b = view.draw(w),
      CVPixelBufferGetWidth(a) == 1280, CVPixelBufferGetHeight(a) == 720,
      CVPixelBufferGetWidth(b) == 640, CVPixelBufferGetHeight(b) == 360
    else { throw Failure("render failed") }
    let t3 = ProcessInfo.processInfo.systemUptime
    record(0, (t1 - t0) * 1000)
    record(1, (t2 - t1) * 1000)
    record(2, out.gpuTime + view.gpuTime)
    record(3, (t3 - t0) * 1000)
  }
  n += 1
  next += 1
  let slot = Int((ProcessInfo.processInfo.systemUptime - began) * 30)
  if slot > next {
    dropped += slot - next
    next = slot
  }
  if n % 1800 == 0 { stats() }
}
if n > 0 { stats() }
