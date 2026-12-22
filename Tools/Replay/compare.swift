import Foundation

@testable import PuriCamera

// Replays the v0.1 recording through the current engine. ParamBreath follows the clock, so skip it.
let file = try ModelFile(URL(fileURLWithPath: CommandLine.arguments[1]))
let base = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
func read<T: Decodable>(_ name: String) throws -> T {
  try JSONDecoder().decode(
    T.self, from: Data(contentsOf: base.appendingPathComponent(name + ".json")))
}
let frames: [[String: Float]] = try read("frames")
let expected: [[Float]] = try read("values")
let ids: [String] = try read("ids")
let old: Profile = try read("profile")
let engine = try PoseEngine(file)
precondition(file.id == old.model && ids.count == engine.avatar.count)
precondition(frames.count == 300 && expected.count == 300)
precondition(ids.filter { $0 != "ParamBreath" }.count == 31)
var different = Set<String>()
var diff: Float = 0
for (i, raw) in frames.enumerated() {
  let actual = engine.values(raw, old)
  precondition(actual.count == ids.count && expected[i].count == ids.count)
  for j in ids.indices where ids[j] != "ParamBreath" {
    let d = abs(expected[i][j] - actual[j])
    diff = max(diff, d)
    if !(d <= 0.00001) { different.insert(ids[j]) }
  }
}
print(
  "legacy axes compared", ids.count - 1, "frames", frames.count, "max delta", diff, "different",
  different.sorted())
if !different.isEmpty { exit(1) }
