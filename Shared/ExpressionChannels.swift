import Foundation

/// Validity of one common input channel (§3). A missing value stays distinct from zero.
enum ExpressionValidity: String, Codable {
  case valid = "有効", missing = "欠測", interrupted = "中断", expired = "期限切れ"
}

/// Entry of the channel dictionary. `standard` keeps the fourteen v0.1 IDs, `face` holds
/// raw ARKit coefficients, `synthesized` the model-independent values derived from them,
/// `pose` the head position in metres, `audio` the voice features and `idle` the added
/// motions. Left and right are the tracked person's own and are never mirrored.
struct ExpressionChannel: Identifiable {
  enum Kind: String, Codable, CaseIterable {
    case standard = "標準", face = "実測", synthesized = "合成", pose = "姿勢", audio = "音声", idle = "演出", inferred = "推論"
  }
  let id: String, name: String, group: String
  let low, neutral, high: Float
  let kind: Kind
  init(_ id: String, _ name: String, _ group: String, low: Float = 0, neutral: Float = 0, high: Float = 1,
       _ kind: Kind) {
    self.id = id
    self.name = name
    self.group = group
    self.low = low
    self.neutral = neutral
    self.high = high
    self.kind = kind
  }
  /// Channels that describe the face decay toward neutral when the face is lost.
  var followsFace: Bool { kind == .standard || kind == .face || kind == .synthesized || kind == .pose }
}

extension ExpressionChannel {
  /// ARFaceAnchor.h (Xcode 27.2) declares these 52 coefficients in this order. The raw
  /// values are taken to equal the constant names, which is how the header refers to them.
  static let arkitTable: [(String, String, String)] = [
    ("browDownLeft", "眉下げ（左）", "眉"), ("browDownRight", "眉下げ（右）", "眉"),
    ("browInnerUp", "眉頭上げ", "眉"), ("browOuterUpLeft", "眉尻上げ（左）", "眉"),
    ("browOuterUpRight", "眉尻上げ（右）", "眉"),
    ("cheekPuff", "ほっぺの膨らみ", "頬"), ("cheekSquintLeft", "頬上げ（左）", "頬"),
    ("cheekSquintRight", "頬上げ（右）", "頬"),
    ("eyeBlinkLeft", "まばたき（左）", "目"), ("eyeBlinkRight", "まばたき（右）", "目"),
    ("eyeLookDownLeft", "視線下（左）", "視線"), ("eyeLookDownRight", "視線下（右）", "視線"),
    ("eyeLookInLeft", "視線内（左）", "視線"), ("eyeLookInRight", "視線内（右）", "視線"),
    ("eyeLookOutLeft", "視線外（左）", "視線"), ("eyeLookOutRight", "視線外（右）", "視線"),
    ("eyeLookUpLeft", "視線上（左）", "視線"), ("eyeLookUpRight", "視線上（右）", "視線"),
    ("eyeSquintLeft", "細目（左）", "目"), ("eyeSquintRight", "細目（右）", "目"),
    ("eyeWideLeft", "見開き（左）", "目"), ("eyeWideRight", "見開き（右）", "目"),
    ("jawForward", "顎の前進", "顎"), ("jawLeft", "顎の左移動", "顎"), ("jawOpen", "顎の開き", "顎"),
    ("jawRight", "顎の右移動", "顎"),
    ("mouthClose", "唇の閉鎖", "唇"), ("mouthDimpleLeft", "えくぼ（左）", "唇"), ("mouthDimpleRight", "えくぼ（右）", "唇"),
    ("mouthFrownLeft", "口角下げ（左）", "口角"), ("mouthFrownRight", "口角下げ（右）", "口角"),
    ("mouthFunnel", "口のすぼめ", "唇"), ("mouthLeft", "口の左移動", "唇"), ("mouthLowerDownLeft", "下唇下げ（左）", "唇"),
    ("mouthLowerDownRight", "下唇下げ（右）", "唇"), ("mouthPressLeft", "唇の押しつけ（左）", "唇"),
    ("mouthPressRight", "唇の押しつけ（右）", "唇"), ("mouthPucker", "唇の丸め", "唇"), ("mouthRight", "口の右移動", "唇"),
    ("mouthRollLower", "下唇の内巻き", "唇"), ("mouthRollUpper", "上唇の内巻き", "唇"), ("mouthShrugLower", "下唇上げ", "唇"),
    ("mouthShrugUpper", "上唇上げ", "唇"),
    ("mouthSmileLeft", "口角上げ（左）", "口角"), ("mouthSmileRight", "口角上げ（右）", "口角"),
    ("mouthStretchLeft", "口の横引き（左）", "唇"), ("mouthStretchRight", "口の横引き（右）", "唇"),
    ("mouthUpperUpLeft", "上唇の端上げ（左）", "唇"), ("mouthUpperUpRight", "上唇の端上げ（右）", "唇"),
    ("noseSneerLeft", "鼻の上げ（左）", "鼻"), ("noseSneerRight", "鼻の上げ（右）", "鼻"), ("tongueOut", "舌の出し", "舌"),
  ]
  static let arkit: [ExpressionChannel] = arkitTable.map { ExpressionChannel("arkit." + $0.0, $0.1, $0.2, .face) }
  private static let arkitNames = Set(arkitTable.map(\.0))

  /// Coefficients whose motion the synthesized path already carries through a standard
  /// parameter. A model that has both only receives the standard one (§4).
  static let counterparts: [String: [String]] = [
    "eyeBlinkLeft": ["ParamEyeLOpen"], "eyeBlinkRight": ["ParamEyeROpen"],
    "eyeSquintLeft": ["ParamEyeLSmile"], "eyeSquintRight": ["ParamEyeRSmile"],
    "jawOpen": ["ParamMouthOpenY"], "mouthClose": ["ParamMouthOpenY"],
    "browInnerUp": ["ParamBrowLY", "ParamBrowRY"], "browDownLeft": ["ParamBrowLY"],
    "browDownRight": ["ParamBrowRY"],
    "eyeLookInLeft": ["ParamEyeBallX", "ParamEyeBallY"], "eyeLookOutLeft": ["ParamEyeBallX", "ParamEyeBallY"],
    "eyeLookUpLeft": ["ParamEyeBallX", "ParamEyeBallY"], "eyeLookDownLeft": ["ParamEyeBallX", "ParamEyeBallY"],
    "eyeLookInRight": ["ParamEyeBallX", "ParamEyeBallY"], "eyeLookOutRight": ["ParamEyeBallX", "ParamEyeBallY"],
    "eyeLookUpRight": ["ParamEyeBallX", "ParamEyeBallY"], "eyeLookDownRight": ["ParamEyeBallX", "ParamEyeBallY"],
    "mouthSmileLeft": ["ParamMouthForm"], "mouthSmileRight": ["ParamMouthForm"],
    "mouthFrownLeft": ["ParamMouthForm"], "mouthFrownRight": ["ParamMouthForm"],
  ]

  /// Model-independent values. Positive X looks or turns toward the person's own left.
  private static let faceTable: [(String, String, String, Float, Float, Float)] = [
    ("eyeLOpen", "左目の開き", "目", 0, 1, 1), ("eyeROpen", "右目の開き", "目", 0, 1, 1),
    ("blinkL", "まばたき（左）", "目", 0, 0, 1), ("blinkR", "まばたき（右）", "目", 0, 0, 1),
    ("eyeLWide", "見開き（左）", "目", 0, 0, 1), ("eyeRWide", "見開き（右）", "目", 0, 0, 1),
    ("eyeLSquint", "細目（左）", "目", 0, 0, 1), ("eyeRSquint", "細目（右）", "目", 0, 0, 1),
    ("eyeLSmile", "笑い目（左）", "目", 0, 0, 1), ("eyeRSmile", "笑い目（右）", "目", 0, 0, 1),
    ("winkLeft", "ウィンク（左）", "目", 0, 0, 1), ("winkRight", "ウィンク（右）", "目", 0, 0, 1),
    ("gazeX", "視線 左右", "視線", -1, 0, 1), ("gazeY", "視線 上下", "視線", -1, 0, 1),
    ("browLInner", "眉頭（左）", "眉", -1, 0, 1), ("browLOuter", "眉尻（左）", "眉", -1, 0, 1),
    ("browRInner", "眉頭（右）", "眉", -1, 0, 1), ("browROuter", "眉尻（右）", "眉", -1, 0, 1),
    ("cheek", "頬の上げ", "頬", 0, 0, 1), ("cheekPuff", "ほっぺの膨らみ", "頬", 0, 0, 1),
    ("noseSneer", "鼻の上げ", "鼻", 0, 0, 1),
    ("lipClose", "唇の閉鎖", "唇", 0, 0, 1), ("lipRound", "唇の丸み", "唇", 0, 0, 1), ("lipWidth", "唇の幅", "唇", -1, 0, 1),
    ("mouthCornerL", "口角（左）", "口角", -1, 0, 1), ("mouthCornerR", "口角（右）", "口角", -1, 0, 1),
    ("mouthShift", "口の左右移動", "口", -1, 0, 1), ("mouthForm", "口角", "口", -1, 0, 1), ("mouthOpen", "開口", "口", 0, 0, 1),
    ("jawOpen", "顎の開き", "顎", 0, 0, 1), ("jawForward", "顎の前進", "顎", 0, 0, 1), ("jawShift", "顎の左右移動", "顎", -1, 0, 1),
    ("tongueOut", "舌の出し", "舌", 0, 0, 1),
    ("smile", "笑顔", "表情", 0, 0, 1), ("surprise", "驚き", "表情", 0, 0, 1), ("confusion", "困惑", "表情", 0, 0, 1),
    ("shiftX", "頭の左右位置", "姿勢", -1, 0, 1), ("shiftY", "頭の上下位置", "姿勢", -1, 0, 1),
    ("shiftZ", "頭の前後位置", "姿勢", -1, 0, 1),
  ]
  static let face: [ExpressionChannel] = faceTable.map {
    ExpressionChannel("face." + $0.0, $0.1, $0.2, low: $0.3, neutral: $0.4, high: $0.5, .synthesized)
  }

  /// The voice contract is fixed in v0.2 so a missing feature is simply absent.
  private static let audioTable: [(String, String, Float)] = [
    ("level", "音量", 0), ("speech", "発話確率", 0), ("open", "開口", 0), ("pitch", "音程 (Hz)", 0),
    ("intonation", "抑揚", 0.5), ("A", "母音 A", 0), ("I", "母音 I", 0), ("U", "母音 U", 0), ("E", "母音 E", 0),
    ("O", "母音 O", 0), ("closure", "閉鎖", 0), ("fricative", "摩擦", 0), ("silence", "無音", 0), ("unknown", "未知", 0),
  ]
  static let audio: [ExpressionChannel] = audioTable.map {
    ExpressionChannel("audio." + $0.0, $0.1, "音声", neutral: $0.2, high: $0.0 == "pitch" ? 2000 : 1, .audio)
  }
  static let pose: [ExpressionChannel] = [
    ExpressionChannel("head.x", "頭の左右位置", "姿勢", low: -0.5, high: 0.5, .pose),
    ExpressionChannel("head.y", "頭の上下位置", "姿勢", low: -0.5, high: 0.5, .pose),
    ExpressionChannel("head.z", "頭の前後位置", "姿勢", low: -0.5, high: 0.5, .pose),
  ]
  static let idle: [ExpressionChannel] = [
    ExpressionChannel("ParamBreath", "呼吸", "演出", neutral: 0.5, .idle),
    ExpressionChannel("idle.saccadeX", "微小な視線移動 左右", "演出", low: -1, high: 1, .idle),
    ExpressionChannel("idle.saccadeY", "微小な視線移動 上下", "演出", low: -1, high: 1, .idle),
    ExpressionChannel("idle.nod", "発話の区切り", "演出", .idle),
  ]
  /// Optional estimates (§10). They arrive in the frame and are never recomputed here.
  private static let inferredTable: [(String, String, String)] = [
    (InferenceChannel.mouthOpen, "推論の開口", "口"), (InferenceChannel.lipRound, "推論の唇の丸み", "唇"),
    (InferenceChannel.lipWidth, "推論の唇の幅", "唇"), (InferenceChannel.lipClose, "推論の唇の閉鎖", "唇"),
    (InferenceChannel.smile, "推論の笑顔", "表情"), (InferenceChannel.surprise, "推論の驚き", "表情"),
    (InferenceChannel.confusion, "推論の困惑", "表情"), (InferenceChannel.laugh, "笑い声", "表情"),
    (InferenceChannel.sigh, "ため息", "表情"),
  ]
  static let inferred: [ExpressionChannel] = inferredTable.map {
    ExpressionChannel($0.0, $0.1, $0.2, low: $0.0 == InferenceChannel.lipWidth ? -1 : 0, .inferred)
  }
  static let standard: [ExpressionChannel] = Channel.all.map { c in
    ExpressionChannel(c.id, c.name, c.group, low: c.angular ? -30 : c.eye || c.id == "ParamMouthOpenY" ? 0 : -1,
                      neutral: c.eye ? 1 : 0, high: c.angular ? 30 : 1, .standard)
  }
  static let all: [ExpressionChannel] = standard + arkit + face + pose + audio + idle + inferred
  static let dictionary: [String: ExpressionChannel] = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

  static func hasFace(_ values: [String: Float]) -> Bool {
    values.keys.contains { dictionary[$0]?.followsFace == true }
  }

  /// Validates one raw sample. Only a finite value is required of the standard channels,
  /// whose v0.1 ranges are loose. Others are clamped to their range and rejected beyond
  /// a 10 % margin. An invalid sample invalidates its own channel only.
  static func validate(_ id: String, _ raw: Float) -> Float? {
    guard let c = dictionary[id], raw.isFinite else { return nil }
    if c.kind == .standard { return raw }
    let margin: Float = c.kind == .pose ? 1.5 : 0.1
    guard raw >= c.low - margin, raw <= c.high + margin else { return nil }
    return min(c.high, max(c.low, raw))
  }

  /// The ARKit coefficient a model parameter receives directly (§4). Only the coefficient's
  /// own name is accepted, with the customary `Param` prefix. Other products' aliases are
  /// not assumed.
  static func arkitAlias(_ axis: String) -> String? {
    var name = Substring(axis)
    if name.count > 5, name.prefix(5).lowercased() == "param" { name = name.dropFirst(5) }
    if name.count > 6, name.prefix(6).lowercased() == "arkit." { name = name.dropFirst(6) }
    return arkitNames.first { $0.lowercased() == name.lowercased() }
  }
}

extension Dictionary where Key == String, Value == Float {
  /// Linear blend toward `other`. A key missing on one side takes its catalog neutral value.
  func blended(_ other: [String: Float], _ t: Float) -> [String: Float] {
    guard t > 0 else { return self }
    guard t < 1 else { return other }
    func neutral(_ id: String) -> Float { ExpressionChannel.dictionary[id]?.neutral ?? 0 }
    var out = self
    for (id, x) in other {
      let a = self[id] ?? neutral(id)
      out[id] = a + (x - a) * t
    }
    for (id, x) in self where other[id] == nil { out[id] = x + (neutral(id) - x) * t }
    return out
  }
}
