import Foundation

struct Channel: Identifiable {
  let id, name, group: String
  let gain: Float
  init(_ id: String, _ name: String, _ group: String, _ gain: Float = 1) {
    self.id = "Param" + id
    self.name = name
    self.group = group
    self.gain = gain
  }
  static let all: [Channel] = [
    .init("EyeLOpen", "左目", "目の開き"), .init("EyeROpen", "右目", "目の開き"),
    .init("EyeBallX", "左右", "視線"), .init("EyeBallY", "上下", "視線"),
    .init("MouthOpenY", "口の開き", "口", 1.5), .init("MouthForm", "口角", "口"),
    .init("BrowLY", "左眉", "眉"), .init("BrowRY", "右眉", "眉"),
    .init("AngleX", "左右", "顔の向き"), .init("AngleY", "上下", "顔の向き"), .init("AngleZ", "傾き", "顔の向き"),
    .init("BodyAngleX", "左右", "体の追従", 0.28), .init("BodyAngleY", "上下", "体の追従", 0.25),
    .init("BodyAngleZ", "傾き", "体の追従", 0.25),
  ]
  var eye: Bool { id == "ParamEyeLOpen" || id == "ParamEyeROpen" }
  var positive: Bool { eye || id == "ParamMouthOpenY" }
  var angular: Bool { id.contains("Angle") }
  var initial: Adjustment { Adjustment(gain: gain, response: id.contains("Eye") ? 0.9 : 0.56) }
}
struct Adjustment: Codable, Equatable {
  var gain: Float = 1, offset: Float = 0, response: Float = 1, lo: Float = 0, hi: Float = 1,
    dead: Float = 0
  var invert = false, both = false, fixed = false
  var value: Float = 0
  var source = ""
  func correct(_ input: Float, _ c: Channel) -> Float {
    let scale: Float = c.angular ? 30 : 1
    let x = input / scale
    var u =
      c.positive
      ? max(0, min(1, (x - lo) / max(0.001, hi - lo)))
      : (x < 0 ? -1 : 1) * max(0, abs(x) - dead) / max(0.001, 1 - dead)
    if invert { u = c.positive ? 1 - u : -u }
    return (u * gain + offset) * scale
  }
}
struct Profile: Codable, Equatable {
  var model = ""
  var face = [String: Adjustment]()
  var params = [String: [String: Adjustment]]()
  var revision = UUID()
  mutating func set(_ id: String, _ adjustment: Adjustment?, faceInput: Bool) {
    if faceInput {
      face[id] = adjustment
      if id == "ParamEyeLOpen" || id == "ParamEyeROpen" {
        let other = id == "ParamEyeLOpen" ? "ParamEyeROpen" : "ParamEyeLOpen"
        if adjustment?.both == true { face[other] = adjustment } else { face[other]?.both = false }
      }
    } else {
      params[model, default: [:]][id] = adjustment
    }
  }
}
final class PoseEngine {
  let avatar: Avatar, physics: Dynamics
  var previous = [String: Float](), filtered = [String: Float]()
  init(_ file: ModelFile) throws {
    avatar = try Avatar(file)
    physics = try Dynamics(file)
  }
  func values(_ raw: [String: Float], _ profile: Profile) -> [Float] {
    var values = [String: Float]()
    for c in Channel.all {
      let a = profile.face[c.id] ?? c.initial
      let target = a.correct(raw[c.id] ?? (c.eye ? 1 : 0), c)
      let old = previous[c.id] ?? target
      values[c.id] = old + (target - old) * a.response
    }
    previous = values
    values["ParamBreath"] = 0.5 + 0.5 * sin(Float(now()) * 1.7)
    physics.apply(&values, avatar)
    let base = values
    if let map = profile.params[profile.model] {
      for (id, a) in map {
        guard let j = avatar.ids[id] else { continue }
        let mid = avatar.base[j]
        let source = base[a.source.isEmpty ? id : a.source] ?? mid
        let x = mid + (source - mid) * a.gain * (a.invert ? -1 : 1) + a.offset
        let target = min(a.hi, max(a.lo, x))
        let old = filtered[id] ?? target
        values[id] = a.fixed ? a.value : old + (target - old) * a.response
      }
    }
    filtered = values
    return avatar.pose(values)
  }
}
