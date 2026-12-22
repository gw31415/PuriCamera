import Foundation

@testable import PuriCamera

let file = try ModelFile(URL(fileURLWithPath: CommandLine.arguments[1]))
let samples = try JSONDecoder().decode(
  [[String: Float]].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
let source = UUID(uuidString: "A4A762B4-4A90-4F2C-B648-D90900CBA2CB")!
var results = [[Float]]()
var times = [Double]()
#if CHECK_V4
  let optional = Inference(defaults: nil)
  let personalized = Adaptation(
    storage: .init(load: { nil }, save: { _ in fatalError("unexpected save") }))
#endif
for preset in ExpressionPreset.allCases {
  let pose = try PoseEngine(file)
  var p = Profile()
  p.model = file.id
  p.v2 = ExpressionSettings(preset: preset)
  for i in 0..<900 {
    let time = Int64(4_000_000 + i * 33_333)
    var values = samples[i % samples.count]
    let face = !values.isEmpty && !(390..<475).contains(i)
    if face {
      for (j, c) in ExpressionChannel.arkitTable.enumerated() {
        values["arkit." + c.0] = Float((i + 1) * (j + 23) % 100) / 100
      }
    } else {
      values = [:]
    }
    let mic = (290..<800).contains(i)
    if mic {
      values["audio.open"] = i % 30 == 0 ? 0 : 0.65
      values["audio.speech"] = i % 50 < 46 ? 0.87 : 0
      values["audio.pitch"] = 185
      values["audio.closure"] = i % 7 == 0 ? 1 : 0
      values["audio.intonation"] = 0.7
      for (k, id) in AudioChannel.vowels.enumerated() {
        values[id] = ((i / 12) % 5 == k) ? 0.9 : 0.025
      }
    }
    var input = InputFrame(
      sessionID: source, epoch: UInt64(i / 600), sequence: UInt64(i + 1), captureTime: time,
      duration: 33_333, faceTime: face ? time - 12_000 : nil, values: values,
      confidence: values.mapValues { _ in 0.88 }, audioEpoch: UInt64(i / 300),
      audioSource: mic ? (i < 610 ? "iphone" : "mac") : nil)
    let t = DispatchTime.now().uptimeNanoseconds
    #if CHECK_V4
      personalized.process(&input)
      optional.process(&input)
    #endif
    let result = pose.values(input, p)
    times.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
    precondition(result.allSatisfy(\.isFinite))
    if preset == .legacy, let b = pose.avatar.ids["ParamBreath"] {
      let expected: Float = 0.5 + 0.5 * sin(Float(Double(time) / 1e6) * 1.7)
      precondition(abs(expected - result[b]) < 1e-6)
    }
    results.append(result)
  }
}
times.sort()
try JSONEncoder().encode(results).write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
print(
  "profiles", ExpressionPreset.allCases.count, "frames", results.count, "axes", results[0].count,
  "p95", times[times.count * 95 / 100], "legacy breathing verified 900 frames")
