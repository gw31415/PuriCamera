import ARKit
import CoreMotion
import Network
import SwiftUI

final class Tracker: NSObject, ARSessionDelegate {
  let ar = ARSession()
  private let motion = CMMotionManager()
  private var rotation = RotationFilter()
  var mounted: (String) -> Void = { _ in }
  private let sensorQueue: OperationQueue = {
    let q = OperationQueue()
    q.maxConcurrentOperationCount = 1
    q.qualityOfService = .userInitiated
    return q
  }()
  private var generation = 0
  private var motionStart = 0.0
  private var lastLabel = 0.0
  private func beginMotion() {
    generation += 1
    let token = generation
    rotation = RotationFilter()
    lastLabel = 0
    motionStart = now()
    mounted("取得中")
    guard motion.isDeviceMotionAvailable else {
      mounted("センサー利用不可")
      return
    }
    motion.deviceMotionUpdateInterval = 0.01
    motion.startDeviceMotionUpdates(to: sensorQueue) { [weak self] data, _ in
      guard let data else { return }
      let g = data.gravity
      let rate = data.rotationRate.z
      let t = data.timestamp
      work.async { [weak self] in
        guard let self, self.generation == token else { return }
        self.rotation.update(x: g.x, y: g.y, rate: rate, time: t)
        if t - self.lastLabel >= 0.15 {
          self.lastLabel = t
          let degrees = self.rotation.angle.remainder(dividingBy: 2 * .pi) * 180 / .pi
          self.mounted(String(format: "%.0f°", degrees) + (self.rotation.gyroOnly ? " · ジャイロ" : ""))
        }
      }
    }
  }
  var listener: NWListener?
  var peers = [UUID: Link](), requests = [UUID: Packet]()
  var avatar: Avatar?
  var tick: DispatchSourceTimer?
  var publish: (String, Bool, Mode?) -> Void = { _, _, _ in }
  var paused = Set<UUID>()
  var committed: UUID?
  var renderQueue = DispatchQueue(label: "avatar.gpu", qos: .userInitiated)
  var engine = VideoEngine()
  var began = 0.0
  func status(_ text: String) {
    publish(text, listener != nil, committed.flatMap { requests[$0]?.mode })
  }
  func request(_ m: Mode) {
    guard let id = committed, let p = requests[id] else { return }
    peers[id]?.send(Packet(kind: "request", id: p.id, mode: m))
  }
  var face = [String: Float](), smooth = [String: Float]()
  var seen = 0.0, seq: UInt64 = 0, encoding = false
  var neutral: simd_quatf?, samples: Float = 0
  var dynamics: Dynamics?
  func start(_ code: String) {
    guard listener == nil else { return }
    guard ARFaceTrackingConfiguration.isSupported else {
      status("顔追跡が利用できません")
      return
    }
    do {
      try Pair.save(code)
      avatar = try Avatar()
      dynamics = try Dynamics()
      let l = try NWListener(using: Pair.parameters(code, true), on: port)
      listener = l
      l.service = NWListener.Service(type: service)
      l.stateUpdateHandler = { [weak self, weak l] s in
        guard let self, let l, self.listener === l else { return }
        if case .failed(let e) = s { self.stop(e.localizedDescription) }
      }
      l.newConnectionHandler = { [weak self, weak l] c in
        guard let self, let l, self.listener === l else {
          c.cancel()
          return
        }
        self.accept(c)
      }
      l.start(queue: work)
      beginMotion()
      ar.delegateQueue = work
      ar.delegate = self
      let config = ARFaceTrackingConfiguration()
      config.maximumNumberOfTrackedFaces = 1
      ar.run(config, options: [.resetTracking, .removeExistingAnchors])
      let t = DispatchSource.makeTimerSource(queue: work)
      tick = t
      t.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333))
      t.setEventHandler { [weak self] in self?.frame() }
      t.resume()
      status("Macからの接続待ち")
    } catch { stop(error.localizedDescription) }
  }
  func accept(_ c: NWConnection) {
    guard peers.count < 6 else {
      c.cancel()
      return
    }
    let id = UUID()
    let link = Link(c)
    peers[id] = link
    link.closed = { [weak self] _ in
      guard let self else { return }
      self.paused.remove(id)
      self.peers[id] = nil
      self.requests[id] = nil
      if self.committed == id {
        self.committed = nil
        self.status("切替中")
      }
      if self.requests.isEmpty, self.listener != nil { self.status("Macからの接続待ち") }
    }
    link.packet = { [weak self, weak link] p in
      guard let self, let link else { return }
      if p.kind == "ping" {
        link.send(
          Packet(
            kind: "pong", id: p.id, seq: p.seq, heat: ProcessInfo.processInfo.thermalState.rawValue)
        )
      } else if p.kind == "pause" {
        self.paused.insert(id)
      } else if p.kind == "resume" {
        self.paused.remove(id)
      } else if p.kind == "prepare" {
        guard p.hash == self.avatar?.fingerprint else {
          link.send(Packet(kind: "mismatch"))
          return
        }
        self.requests[id] = p
      } else if p.kind == "commit", self.requests[id]?.id == p.id {
        self.committed = id
        self.status(self.requests[id]?.mode.phone == true ? "iPhoneで描画中" : "Macへ表情を送信中")
        link.send(Packet(kind: "ack", id: p.id))
      }
    }
    link.start()
  }
  func stop(_ reason: String) {
    listener?.cancel()
    listener = nil
    tick?.cancel()
    tick = nil
    generation += 1
    motion.stopDeviceMotionUpdates()
    ar.pause()
    ar.delegate = nil
    for l in Array(peers.values) { l.close() }
    engine = VideoEngine()
    committed = nil
    avatar = nil
    encoding = false
    smooth = [:]
    face = [:]
    seen = 0
    dynamics = nil
    calibrate()
    status(reason)
  }
  func calibrate() {
    samples = 0
    neutral = nil
  }
  func session(_ session: ARSession, didFailWithError error: Error) {
    stop(error.localizedDescription)
  }
  func sessionWasInterrupted(_ session: ARSession) { stop("中断されました。再開してください") }
  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    guard listener != nil, let a = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first,
      a.isTracked
    else { return }
    let cam = frame.camera
    let portrait = cam.viewMatrix(for: .portrait)
    let quarter = simd_quatf(cam.viewMatrix(for: .landscapeRight) * portrait.inverse)
    let roll = rotation.angle(at: frame.timestamp)
    if roll == nil && motion.isDeviceMotionActive && samples == 0
      && frame.timestamp - motionStart < 0.5
    {
      return
    }
    let orientation = RotationFilter.corrected(
      simd_quatf(portrait * a.transform), quarterTurn: quarter, roll: roll ?? 0)
    if samples < 30 {
      samples += 1
      neutral = simd_slerp(neutral ?? orientation, orientation, 1 / samples)
    }
    let m = simd_float3x3(orientation * (neutral ?? orientation).inverse)
    let v =
      SIMD3<Float>(
        atan2(m.columns.2.x, m.columns.2.z), asin(max(-1, min(1, -m.columns.2.y))),
        atan2(m.columns.0.y, m.columns.1.y)) * (180 / Float.pi)
    func b(_ key: ARFaceAnchor.BlendShapeLocation) -> Float { a.blendShapes[key]?.floatValue ?? 0 }
    face = [
      "ParamAngleX": v.x, "ParamAngleY": v.y, "ParamAngleZ": v.z, "ParamBodyAngleX": v.x * 0.28,
      "ParamBodyAngleY": v.y * 0.25, "ParamBodyAngleZ": v.z * 0.25,
      "ParamEyeLOpen": 1 - b(.eyeBlinkLeft), "ParamEyeROpen": 1 - b(.eyeBlinkRight),
      "ParamEyeBallX": b(.eyeLookOutLeft) - b(.eyeLookInLeft),
      "ParamEyeBallY": b(.eyeLookUpLeft) - b(.eyeLookDownLeft),
      "ParamMouthOpenY": b(.jawOpen) * 1.5,
      "ParamMouthForm": b(.mouthSmileLeft) + b(.mouthSmileRight) - b(.mouthFrownLeft)
        - b(.mouthFrownRight), "ParamBrowLY": b(.browInnerUp) - b(.browDownLeft),
      "ParamBrowRY": b(.browInnerUp) - b(.browDownRight),
    ]
    seen = now()
  }
  func frame() {
    let heat = ProcessInfo.processInfo.thermalState
    if heat == .critical {
      stop("端末が高温です")
      return
    }
    for l in Array(peers.values) where now() - l.last > 6 { l.close() }
    if encoding && now() - began > 1 {
      encoding = false
      engine = VideoEngine()
    }
    guard let avatar, !requests.isEmpty else {
      if engine.used {
        engine = VideoEngine()
        encoding = false
      }
      return
    }
    let t = now()
    for (k, v) in face {
      let target = t - seen > 0.3 ? (k.hasSuffix("Open") ? Float(1) : 0) : v
      let old = smooth[k] ?? target
      smooth[k] = old + (target - old) * (t - seen > 0.3 ? 0.2 : k.contains("Eye") ? 0.9 : 0.56)
    }
    smooth["ParamBreath"] = 0.5 + 0.5 * sin(Float(t) * 1.7)
    var final = smooth
    dynamics?.apply(&final, avatar)
    let values = avatar.pose(final)
    seq += 1
    let n = seq
    var video = [UUID: UUID]()
    for (id, p) in requests where !paused.contains(id) && peers[id]?.busy == false {
      if p.mode.phone {
        video[id] = p.id
      } else {
        peers[id]?.send(
          Packet(kind: "frame", id: p.id, seq: n, values: values, heat: heat.rawValue))
      }
    }
    if !requests.values.contains(where: { $0.mode.phone }) {
      if engine.used {
        engine = VideoEngine()
        encoding = false
      }
      return
    }
    guard !video.isEmpty, !encoding else { return }
    encoding = true
    began = now()
    let current = engine
    let targets = video
    current.used = true
    renderQueue.async { [weak self] in
      current.render(avatar, values, n) { data in
        work.async { [weak self] in
          guard let self, self.engine === current else { return }
          self.encoding = false
          for (id, g) in targets where self.requests[id]?.id == g {
            self.peers[id]?.send(
              Packet(
                kind: data == nil ? "error" : "frame", id: g, seq: n, image: data,
                heat: heat.rawValue))
          }
        }
      }
    }
  }
}
final class VideoEngine {
  var used = false
  private var renderer: Renderer?
  private let codec = Codec()
  func render(
    _ avatar: Avatar, _ values: [Float], _ seq: UInt64, _ completion: @escaping (Data?) -> Void
  ) {
    if renderer == nil { renderer = try? Renderer(Avatar()) }
    guard let b = renderer?.draw(values) else {
      completion(nil)
      return
    }
    codec.encode(b, seq, completion)
  }
}
final class PhoneState: ObservableObject {
  @Published var code = Pair.load()
  @Published var message = "停止中"
  @Published var running = false
  @Published var mount = "取得中"
  @Published var mode: Mode?
  let tracker = Tracker()
  init() {
    if code.isEmpty { code = Pair.generate() }
    tracker.mounted = { [weak self] text in DispatchQueue.main.async { self?.mount = text } }
    tracker.publish = { [weak self] text, running, mode in
      DispatchQueue.main.async {
        self?.message = text
        self?.running = running
        self?.mode = mode
      }
    }
  }
  func stop() {
    let t = tracker
    work.async { t.stop("停止中") }
  }
}
@main struct PhoneApp: App {
  @StateObject var state = PhoneState()
  @Environment(\.scenePhase) var phase
  var body: some Scene {
    WindowGroup {
      NavigationStack {
        Form {
          Section {
            Label(state.message, systemImage: state.running ? "waveform" : "faceid")
            Button(state.running ? "停止" : "顔追跡を開始") {
              if state.running {
                state.stop()
              } else {
                let code = state.code
                let t = state.tracker
                work.async { t.start(code) }
              }
            }
            if state.running { LabeledContent("カメラの向き", value: state.mount) }
            Button("正面を再設定") {
              let t = state.tracker
              work.async { t.calibrate() }
            }.disabled(!state.running)
          }
          if let m = state.mode {
            Section("配信設定") {
              Button("描画　" + (m.phone ? "iPhone" : "Mac")) {
                let t = state.tracker
                work.async { t.request(Mode(phone: !m.phone, usb: m.usb)) }
              }
              Button("接続　" + (m.usb ? "USB" : "近接")) {
                let t = state.tracker
                work.async { t.request(Mode(phone: m.phone, usb: !m.usb)) }
              }
            }
          }
          Section("Macとのペアリング") {
            DisclosureGroup("コードを表示") {
              Text(state.code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            Button("コードを更新") { state.code = Pair.generate() }.disabled(state.running)
          }
        }.navigationTitle("PuriCamera")
      }
      .onChange(of: phase) { _, p in if p == .background { state.stop() } }
      .onChange(of: state.running) { _, v in UIApplication.shared.isIdleTimerDisabled = v }
    }
  }
}
