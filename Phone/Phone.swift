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
  var streaming = false
  var preference: (Route) -> Void = { _ in }
  func request(_ m: Mode, route: Route? = nil) {
    guard let id = committed, let p = requests[id] else { return }
    peers[id]?.send(Packet(kind: "request", id: p.id, mode: m, policy: route))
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

      avatar = try Avatar()
      dynamics = try Dynamics()
      let params = Pair.parameters(code, true)
      params.allowLocalEndpointReuse = true
      let l = try NWListener(using: params, on: port)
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
      let t = DispatchSource.makeTimerSource(queue: work)
      tick = t
      t.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333))
      t.setEventHandler { [weak self] in self?.frame() }
      t.resume()
      status("Macからの接続待ち")
    } catch { stop(error.localizedDescription) }
  }
  func syncCamera() {
    let wanted = listener != nil && requests.keys.contains { !paused.contains($0) }
    guard wanted != streaming else { return }
    streaming = wanted
    if wanted {
      beginMotion()
      ar.delegateQueue = work
      ar.delegate = self
      let config = ARFaceTrackingConfiguration()
      config.maximumNumberOfTrackedFaces = 1
      ar.run(config, options: [.resetTracking, .removeExistingAnchors])
      status("顔追跡中")
    } else {
      generation += 1
      motion.stopDeviceMotionUpdates()
      ar.pause()
      ar.delegate = nil
      engine = VideoEngine()
      encoding = false
      smooth = [:]
      face = [:]
      seen = 0
      if listener != nil { status("カメラの使用待ち") }
    }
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
      self.syncCamera()
      if self.requests.isEmpty, self.listener != nil { self.status("Macからの接続待ち") }
    }
    link.packet = { [weak self, weak link] p in
      guard let self, let link else { return }
      if p.kind == "policy", self.committed == id, let route = p.policy { self.preference(route) }
      if p.kind == "ping" {
        link.send(
          Packet(
            kind: "pong", id: p.id, seq: p.seq, heat: ProcessInfo.processInfo.thermalState.rawValue)
        )
      } else if p.kind == "pause" {
        self.paused.insert(id)
        self.syncCamera()
      } else if p.kind == "resume" {
        self.paused.remove(id)
        self.syncCamera()
      } else if p.kind == "prepare" {
        guard p.hash == self.avatar?.fingerprint else {
          link.send(Packet(kind: "mismatch"))
          return
        }
        self.requests[id] = p
        if p.seq == 1 {
          self.paused.insert(id)
          link.send(Packet(kind: "ready", id: p.id))
        }
        self.syncCamera()
      } else if p.kind == "commit", self.requests[id]?.id == p.id {
        self.committed = id
        if let route = self.requests[id]?.policy { self.preference(route) }
        self.status(
          self.paused.contains(id)
            ? "カメラの使用待ち" : self.requests[id]?.mode.phone == true ? "iPhoneで描画中" : "Macへ表情を送信中")
        link.send(Packet(kind: "ack", id: p.id))
      }
    }
    link.start()
  }
  func stop(_ reason: String) {
    listener?.cancel()
    listener = nil
    streaming = false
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
  func sessionWasInterrupted(_ session: ARSession) {
    guard streaming else { return }
    status("カメラ中断中")
  }
  func sessionInterruptionEnded(_ session: ARSession) {
    if streaming {
      calibrate()
      status("顔追跡中")
    }
  }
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
    guard streaming, let avatar, !requests.isEmpty else {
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
  @Published var route = Route.auto
  let flow = Enrollment()
  var enabled = true, foreground = false
  @Published var registering = false
  func activate() {
    foreground = true
    guard !registering, enabled, !code.isEmpty, !running else { return }
    let t = tracker
    let k = code
    work.async { t.start(k) }
  }
  func forget() {
    stop()
    do {
      try Pair.remove()
      code = ""
    } catch { flow.note = error.localizedDescription }
  }
  func choose(_ r: Route, phone: Bool) {
    guard var m = mode else { return }
    m.phone = phone
    let next = m
    let t = tracker
    work.async { t.request(next, route: r) }
  }
  @Published var message = "停止中"
  @Published var running = false
  @Published var mount = "取得中"
  @Published var mode: Mode?
  let tracker = Tracker()
  init() {
    tracker.preference = { [weak self] r in DispatchQueue.main.async { self?.route = r } }
    flow.beginRegistration = { [weak self] in
      self?.registering = true
      self?.stop()
    }
    flow.cancelled = { [weak self] in
      guard let self else { return }
      self.registering = false
      self.running = false
      if self.foreground { self.activate() }
    }
    flow.finished = { [weak self] key in
      guard let self else { return }
      self.registering = false
      self.running = false
      self.code = key
      self.enabled = true
      if self.foreground { self.activate() }
    }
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
            Label(
              state.registering ? "ペアリング中" : state.message,
              systemImage: state.running ? "waveform" : "faceid")
            if !state.code.isEmpty && !state.registering {
              Button(state.running ? "停止" : "自動接続を再開") {
                if state.running {
                  state.enabled = false
                  state.stop()
                } else {
                  state.enabled = true
                  state.activate()
                }
              }
            }
            if state.running && state.mode != nil { LabeledContent("カメラの向き", value: state.mount) }
            Button("正面を再設定") {
              let t = state.tracker
              work.async { t.calibrate() }
            }.disabled(!state.running)
          }
          if let m = state.mode {
            Section("配信設定") {
              Picker(
                "描画",
                selection: Binding(get: { m.phone }, set: { state.choose(state.route, phone: $0) })
              ) {
                Text("Mac").tag(false)
                Text("iPhone").tag(true)
              }.pickerStyle(.segmented)
              Picker(
                "接続",
                selection: Binding(get: { state.route }, set: { state.choose($0, phone: m.phone) })
              ) {
                ForEach(Route.allCases, id: \.self) { r in Text(r.rawValue).tag(r) }
              }.pickerStyle(.segmented)
              LabeledContent("使用中の接続", value: m.usb ? "USB" : "近接")
            }
          }
          Section("Macとのペアリング") {
            PairControls(flow: state.flow, saved: state.code, forget: state.forget)
          }
        }.navigationTitle("PuriCamera")
      }
      .onChange(of: phase, initial: true) { _, p in
        if p == .active { state.activate() }
        if p == .background {
          state.foreground = false
          state.flow.cancel()
          state.stop()
        }
      }
      .onChange(of: state.running) { _, v in UIApplication.shared.isIdleTimerDisabled = v }
    }
  }
}
