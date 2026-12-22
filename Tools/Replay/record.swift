import Foundation

@testable import PuriCamera

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let file = try ModelFile(url)
let engine = try PoseEngine(file)
var p = Profile()
p.model = file.id
p.face["ParamEyeLOpen"] = Adjustment(
  gain: 1.12, offset: 0.025, response: 0.76, lo: 0.15, hi: 0.93, both: true)
p.face["ParamEyeROpen"] = p.face["ParamEyeLOpen"]
p.params[file.id] = [
  "ParamAngleY": Adjustment(
    gain: 0.56, offset: 0.18, response: 0.44, lo: -21, hi: 25, invert: true, source: "ParamAngleX"),
  "ParamMouthForm": Adjustment(fixed: true, value: 0.31),
]
let ids = engine.avatar.ids.sorted { $0.value < $1.value }.map(\.key)
let samples: [[String: Float]] = (0..<300).map { n in
  var v: [String: Float] = [:]
  if n < 180 || n > 190 {
    for (i, c) in Channel.all.enumerated() {
      let x = sin(Float(n) * 0.089 + Float(i))
      v[c.id] = c.positive ? (x + 1) * 0.5 : c.angular ? x * 26 : x
    }
  }
  return v
}
var timing = [Double]()
var outputs = [[Float]]()
for _ in 0..<20 {
  for raw in samples {
    let start = DispatchTime.now().uptimeNanoseconds
    let values = engine.values(raw, p)
    timing.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    precondition(values.count == ids.count && values.allSatisfy(\.isFinite))
    if outputs.count < samples.count { outputs.append(values) }
  }
}
timing.sort()
print(
  "macOS debug, Arch-chan axes", ids.count, "frames", timing.count, "p50/p95 ms",
  timing[timing.count / 2], timing[timing.count * 95 / 100])
let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let enc = JSONEncoder()
enc.outputFormatting = [.sortedKeys]
try enc.encode(p).write(to: out.appendingPathComponent("profile.json"))
try enc.encode(outputs).write(to: out.appendingPathComponent("values.json"))
try enc.encode(ids).write(to: out.appendingPathComponent("ids.json"))
try enc.encode(samples).write(to: out.appendingPathComponent("frames.json"))
