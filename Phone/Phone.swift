import CryptoKit
import ARKit
import AVFoundation
import CoreMotion
import Network
import SwiftUI

final class Tracker: NSObject, ARSessionDelegate {
  private var ar: ARSession?
  private var tracking = TrackingState()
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
      mounted("傾きセンサーを利用できません")
      return
    }
    motion.deviceMotionUpdateInterval = 0.01
    motion.startDeviceMotionUpdates(to: sensorQueue) { [weak self] data, _ in
      guard let data else { return }
      let g = data.gravity
      let spin = data.rotationRate
      let rate = spin.z
      let moved = spin.x * spin.x + spin.y * spin.y + spin.z * spin.z > 0.36
      let t = data.timestamp - appTimeOrigin
      work.async { [weak self] in
        guard let self, self.generation == token else { return }
        if moved { self.presence.deviceMoved(at: t) }
        self.rotation.update(x: g.x, y: g.y, rate: rate, time: t)
        if t - self.lastLabel >= 0.15 {
          self.lastLabel = t
          let degrees = self.rotation.angle.remainder(dividingBy: 2 * .pi) * 180 / .pi
          self.mounted(String(format: "%.0f°", degrees) + (self.rotation.gyroOnly ? " · 水平" : ""))
        }
      }
    }
  }
  let hub = ComputerHub()
  var peers = [UUID: Link](), requests = [UUID: Packet]()
  var avatar: Avatar?
  private var cadence = CaptureCadence()
  var tick: DispatchSourceTimer?
  var publish: (String, Bool, Mode?, Bool, Bool, TrackingIssue?) -> Void = { _, _, _, _, _, _ in }
  private var macUse = MacCameraUse()
  var pausePreview: () -> Void = {}
  var paused = Set<UUID>()
  var committed: UUID?
  var renderQueue = DispatchQueue(label: "avatar.gpu", qos: .userInitiated)
  var engine = VideoEngine()
  private var forceIDR = false
  private var limitUntil = 0.0
  private var fallbackH264 = false
  var began = 0.0
  private var lastStatus = "単体モード"
  private var shown: (String?, Bool) = (nil, false)
  func status(_ text: String) {
    lastStatus = text
    let time = now()
    let visible = tracking.showsFace(at: time)
    shown = (tracking.label(at: time), visible)
    publish(
      shown.0 ?? text, hub.running, committed.flatMap { requests[$0]?.mode }, visible,
      visible && (committed.map { !paused.contains($0) } ?? false), tracking.issue)
  }
  var streaming = false
  var qualityChanged: (VideoOptions) -> Void = { _ in }
  func requestQuality(_ options:VideoOptions) {
    guard desktop == .mac, let id = committed, let request = requests[id] else { return }
    peers[id]?.send(Packet(kind:"requestQuality",id:request.id,videoOptions:options))
  }
  var preference: (Route, Bool) -> Void = { _, _ in }
  func request(_ m: Mode, route: Route, automatic: Bool) {
    guard let id = committed, let p = requests[id] else { return }
    peers[id]?.send(Packet(kind: "request", id: p.id, mode: m, automaticRender: automatic, policy: route))
  }
  var face = [String: Float]()
  /// Input history identity. It outlives route changes; each camera session is a new epoch.
  private let source = UUID()
  private var epoch: UInt64 = 0, inputSequence: UInt64 = 0
  private var callbackTime: Int64 = 0
  private var faceTime: Int64?
  private var lastGaze: SIMD2<Float>?
  private var captureClock = CaptureClock()
  private var centerTransition = CenterTransition()
  private var presence = FacePresence()
  private var explicitLoss = false
  private var mouthCover = MouthCover()
  private func resetPresence() {
    presence.interrupt()
    mouthCover = MouthCover()
    centerTransition = CenterTransition()
    explicitLoss = false
  }
  @discardableResult private func inputFrame(fresh: Bool) -> InputFrame {
    inputSequence += 1
    let values = fresh ? face : [:]
    var input = InputFrame(
      sessionID: source, epoch: epoch, sequence: inputSequence, captureTime: microseconds(now()),
      duration: 33_333, faceTime: fresh ? faceTime : nil, values: values,
      confidence: values.mapValues { _ in 1 }, measuredGaze: fresh && lastGaze != nil)
    input.visibility = presence.visibility(at: now(), enabled: Studio.shared.current.tracking?.fadeExit != false)
    input.mouthCover = Studio.shared.current.tracking?.protectMouth == false ? 0 : mouthCover.strength(at: now())
    input.faceMissing = explicitLoss && !fresh && tracking.issue != .stalled
    var local: InputFrame?
    if streaming {
      Microphone.shared.enrich(&input)
      Adaptation.shared.process(&input)
      local = Studio.shared.localInput(input, face: values)
      Microphone.inferLive(&input, using: Inference.shared)
    }
    Studio.shared.sample(input, localOverride: local)
    return input
  }
  private static let blendShapes = {
    let channels: [(String, ARFaceAnchor.BlendShapeLocation)] = [
      ("browDownLeft", .browDownLeft), ("browDownRight", .browDownRight),
      ("browInnerUp", .browInnerUp), ("browOuterUpLeft", .browOuterUpLeft),
      ("browOuterUpRight", .browOuterUpRight), ("cheekPuff", .cheekPuff),
      ("cheekSquintLeft", .cheekSquintLeft), ("cheekSquintRight", .cheekSquintRight),
      ("eyeBlinkLeft", .eyeBlinkLeft), ("eyeBlinkRight", .eyeBlinkRight),
      ("eyeLookDownLeft", .eyeLookDownLeft), ("eyeLookDownRight", .eyeLookDownRight),
      ("eyeLookInLeft", .eyeLookInLeft), ("eyeLookInRight", .eyeLookInRight),
      ("eyeLookOutLeft", .eyeLookOutLeft), ("eyeLookOutRight", .eyeLookOutRight),
      ("eyeLookUpLeft", .eyeLookUpLeft), ("eyeLookUpRight", .eyeLookUpRight),
      ("eyeSquintLeft", .eyeSquintLeft), ("eyeSquintRight", .eyeSquintRight),
      ("eyeWideLeft", .eyeWideLeft), ("eyeWideRight", .eyeWideRight),
      ("jawForward", .jawForward), ("jawLeft", .jawLeft), ("jawOpen", .jawOpen),
      ("jawRight", .jawRight), ("mouthClose", .mouthClose),
      ("mouthDimpleLeft", .mouthDimpleLeft), ("mouthDimpleRight", .mouthDimpleRight),
      ("mouthFrownLeft", .mouthFrownLeft), ("mouthFrownRight", .mouthFrownRight),
      ("mouthFunnel", .mouthFunnel), ("mouthLeft", .mouthLeft),
      ("mouthLowerDownLeft", .mouthLowerDownLeft), ("mouthLowerDownRight", .mouthLowerDownRight),
      ("mouthPressLeft", .mouthPressLeft), ("mouthPressRight", .mouthPressRight),
      ("mouthPucker", .mouthPucker), ("mouthRight", .mouthRight),
      ("mouthRollLower", .mouthRollLower), ("mouthRollUpper", .mouthRollUpper),
      ("mouthShrugLower", .mouthShrugLower), ("mouthShrugUpper", .mouthShrugUpper),
      ("mouthSmileLeft", .mouthSmileLeft), ("mouthSmileRight", .mouthSmileRight),
      ("mouthStretchLeft", .mouthStretchLeft), ("mouthStretchRight", .mouthStretchRight),
      ("mouthUpperUpLeft", .mouthUpperUpLeft), ("mouthUpperUpRight", .mouthUpperUpRight),
      ("noseSneerLeft", .noseSneerLeft), ("noseSneerRight", .noseSneerRight),
      ("tongueOut", .tongueOut),
    ]
    return channels.map { ("arkit." + $0.0, $0.1) }
  }()
  var seq: UInt64 = 0, encoding = false
  var pose: PoseEngine?
  func switchModel(_ pipeline: PoseEngine) {
    pose = pipeline
    avatar = pipeline.avatar
    engine = VideoEngine()
    encoding = false
  }
  private var foreground = false
  func resumeLocal() {
    foreground = true
    Studio.shared.demand = { [weak self] _ in self?.syncCamera() }
    Microphone.shared.refresh(retry: false)
    syncCamera()
  }
  private var desktop = Desktop.mac
  private var known = [UUID:Set<String>]()
  private var native = [UUID:WindowsModel]()
  private var videoSession = VideoSession()
  func start(_ computers: Computers) {
    guard ARFaceTrackingConfiguration.isSupported else {
      status("顔追跡が利用できません")
      return
    }
    do {
      if pose == nil {
        guard let file = Studio.shared.file else { throw Failure("モデルがありません") }
        pose = try PoseEngine(file)
        avatar = pose?.avatar
        Studio.shared.changed = { [weak self] in self?.switchModel($0) }
      }
      hub.tracker = self
      hub.update(computers)
      if committed == nil { status("PCからの接続を待っています") }
    } catch {
      stop(error.localizedDescription)
      syncCamera()
    }
  }

  func resetOwner() {
    // Drop old asynchronous encodes and the previous PC's subscriptions.
    engine = VideoEngine()
    encoding = false
    videoSession = VideoSession()
    committed = nil
    Studio.shared.attach(nil)
    syncCamera()
  }
  private var handoff = TrackingHandoff()
  func syncCamera(stopExpired: Bool = false) {
    let cameraActive = committed.map { requests[$0] != nil && !paused.contains($0) } ?? false
    if macUse.started(preview: Studio.shared.remoteWatching, camera: cameraActive) {
      pausePreview()
    }
    let wanted =
      TrackingDemand(
        foreground: foreground, calibrating: calibrationID != nil,
        localPreview: Studio.shared.localWatching, listening: hub.running,
        remotePreview: Studio.shared.remoteWatching,
        activeRequests: requests.keys.contains { !paused.contains($0) }
      ).wanted
    // The microphone serves real previews and streams only, never recentering alone.
    Microphone.shared.setDemand(
      Studio.shared.allowsAudio
        && TrackingDemand(
          foreground: foreground, localPreview: Studio.shared.localWatching,
          listening: hub.running, remotePreview: Studio.shared.remoteWatching,
          activeRequests: cameraActive
        ).wanted)
    // Keep ARKit and its expression filters alive across a short gap. Audio
    // demand above and the subscriptions that permit sending still end immediately.
    let previous = handoff.pending
    if handoff.deferStop(wanted: wanted, foreground: foreground && !stopExpired, running: tracking.running) {
      if previous == nil, let ticket = handoff.pending {
        work.asyncAfter(deadline: .now() + .milliseconds(750)) { [weak self] in
          guard let self, self.handoff.pending == ticket else { return }
          self.syncCamera(stopExpired: true)
        }
      }
      return
    }
    // The tick follows demand, so a paired Mac still gets neutral frames without a camera.
    let changed = wanted != streaming
    if changed {
      streaming = wanted
      if wanted { startTicking() } else { stopTicking() }
    }
    let access: CameraAccess =
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .authorized: .granted
      case .notDetermined: .undetermined
      default: .denied
      }
    let action = tracking.update(
      wanted: wanted, access: access, supported: ARFaceTrackingConfiguration.isSupported)
    switch action {
    case .requestAccess:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
        work.async {
          self?.tracking.accessAnswered()
          self?.syncCamera()
        }
      }
    case .start: runSession()
    case .stop: endSession()
    case .none: break
    }
    if changed && !wanted {
      status(!hub.running ? "単体モード" : committed == nil ? "PCからの接続を待っています" : "PCに接続済み")
    } else {
      status(action == .start ? "顔追跡中" : lastStatus)
    }
  }
  func retryCamera() {
    guard let action = tracking.retry() else { return }
    if action == .stop { endSession() }
    Microphone.shared.refresh(retry: false)
    syncCamera()
  }
  private func startTicking() {
    let t = DispatchSource.makeTimerSource(queue: work)
    cadence = CaptureCadence()
    tick = t
    t.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333))
    t.setEventHandler { [weak self] in
      guard let self, self.streaming, self.cadence.accept(nil,at:now()) else { return }
      self.frame()
    }
    t.resume()
    beginMotion()
  }
  private func stopTicking() {
    Adaptation.shared.reset()
    Studio.shared.resetCameraInference()
    tick?.cancel()
    tick = nil
    generation += 1
    motion.stopDeviceMotionUpdates()
    engine = VideoEngine()
    encoding = false
  }
  /// A new session per run: callbacks still queued from an old one fail the identity check.
  private func runSession() {
    let session = ARSession()
    ar = session
    epoch += 1
    resetPresence()
    captureClock = CaptureClock()
    session.delegateQueue = work
    session.delegate = self
    let config = ARFaceTrackingConfiguration()
    config.maximumNumberOfTrackedFaces = 1
    config.isLightEstimationEnabled = false
    // Preserve the camera, field of view and depth data. Prefer 60 Hz only
    // when the device offers it at the same resolution as its default.
    let preferred = config.videoFormat
    if preferred.framesPerSecond < 60, let fast = ARFaceTrackingConfiguration.supportedVideoFormats.first(where: {
      $0.captureDeviceType == preferred.captureDeviceType &&
      $0.captureDevicePosition == preferred.captureDevicePosition &&
      $0.imageResolution == preferred.imageResolution && $0.framesPerSecond == 60
    }) { config.videoFormat = fast }
    session.run(config, options: [.resetTracking, .removeExistingAnchors])
    watchFrames()
  }
  private func endSession() {
    ar?.delegate = nil
    ar?.pause()
    ar = nil
    resetPresence()
    lastGaze = nil
    face = [:]
    faceTime = nil
    Adaptation.shared.reset()
    Studio.shared.resetCameraInference()
    inputFrame(fresh: false)
  }
  private func watchFrames() {
    guard let token = tracking.watchdog else { return }
    work.asyncAfter(deadline: .now() + TrackingState.startupLimit) { [weak self] in
      guard let self, self.tracking.timeout(token) else { return }
      self.endSession()
      self.status(self.lastStatus)
    }
  }
  private func watchVideoLink(_ link: Link) {
    work.asyncAfter(deadline: .now() + 1) { [weak self, weak link] in
      guard let self, let link, !link.dead else { return }
      if now() - link.last >= 3 { link.close(); return }
      self.watchVideoLink(link)
    }
  }

  private func receiveVideo(_ p: Packet, _ id: UUID, _ link: Link) {
    if let token = videoSession.join(id, p) {
      link.send(Packet(kind: "videoWelcome", id: p.id, videoVersion: 1, videoSession: token))
      return
    }
    guard videoSession.matches(id, p) else { link.close(); return }
    switch p.kind {
    case "prepare" where requests[id] == nil && p.mode.phone && p.automaticRender == false && p.usage != nil && p.seq <= 1:
      requests[id] = p
      if p.seq == 1 {
        paused.insert(id)
        link.send(Packet(kind: "ready", id: p.id, videoSession: p.videoSession))
      }
    case "assetNext", "assetReady", "assetFailed", "assetBusy":
      guard link.nativeAllowed, let model = native[id], let request = requests[id],
        model.revision == p.hash, request.usage == p.usage, !paused.contains(id) else { return }
      if p.kind == "assetNext" && p.seq == UInt64(model.offset) { model.next(link,request) }
      if p.kind == "assetReady" && model.done && !model.failed {
        model.bytes.removeAll()
        model.deadline = nil
        model.ready = true
      }
      if p.kind == "assetFailed" { model.ready = false; model.failed = true; model.bytes.removeAll() }
      if p.kind == "assetBusy" { model.ready = false }
      return
    case "ping":
      link.send(Packet(kind: "pong", id: p.id, videoSession: p.videoSession))
      return
    case "commit" where requests[id] != nil:
      guard videoSession.commit(id, p) else { return }
      committed = id
      hub.remember()
      link.send(Packet(kind: "ack", id: p.id, videoSession: p.videoSession, operation: p.operation))
    case "pause" where requests[id] != nil:
      paused.insert(id)
      requests[id]?.usage = nil
      native[id] = nil
    case "resume" where paused.contains(id) && p.usage != nil:
      requests[id]?.usage = p.usage
      paused.remove(id)
    default:
      link.close()
      return
    }
    syncCamera()
    status(paused.contains(id) ? "Windowsに接続済み" : "Windowsへ配信中")
  }

  func accept(_ link: Link, desktop: Desktop) {
    self.desktop = desktop
    let id = UUID()
    let release = link.closed
    peers[id] = link
    if desktop == .windows {
      watchVideoLink(link)
      work.asyncAfter(deadline: .now() + 3) { [weak self, weak link] in
        guard let self, let link, self.peers[id] === link else { return }
        if self.videoSession.routes[id] == nil { link.close() }
      }
    }
    link.closed = { [weak self] reason in
      release?(reason)
      guard let self else { return }
      self.known[id] = nil
      self.native[id] = nil
      self.videoSession.leave(id)
      self.paused.remove(id)
      self.peers[id] = nil
      self.requests[id] = nil
      if self.committed == id {
        Studio.shared.attach(nil)
        self.committed = nil
        self.status("切替中")
      }
      self.syncCamera()
      if self.requests.isEmpty, self.hub.running { self.status("PCからの接続を待っています") }
    }
    link.packet = { [weak self, weak link] p in
      guard let self, let link else { return }
      if self.desktop == .windows {
        self.receiveVideo(p, id, link)
        return
      }
      if self.requests[id]?.id == p.id {
        if p.kind == "clockProbe" {
          link.send(Packet(kind:"clockReply",id:p.id,seq:p.seq,operation:UInt64(max(0,microseconds(now())))))
          return
        }
        if p.kind == "modelAvailable" || p.kind == "modelUnavailable" {
          guard p.hash == self.avatar?.fingerprint else { return }
          if p.kind == "modelAvailable" { self.known[id]?.insert(p.hash) }
          else { self.known[id]?.remove(p.hash); self.forceIDR = true }
          return
        }
        if p.kind == "reduce" { self.limitUntil = now()+5; return }
        if p.kind == "keyframe" {
          self.forceIDR = true
          self.limitUntil = now() + 5
          if p.seq >= 2 { self.fallbackH264 = true }
          return
        }
        if p.kind == "quality", let opts = p.videoOptions {
          self.requests[id]?.videoOptions = opts
          if self.committed == id { self.qualityChanged(opts) }
          self.fallbackH264 = false
          return
        }
      }
      if p.kind == "ping", self.committed == id, self.requests[id]?.id == p.id {
        link.send(Packet(kind: "pong", id: p.id))
        return
      }
      if self.committed == id, p.kind.hasPrefix("audio") {
        Microphone.shared.receive(p)
        return
      }
      if self.committed == id,
        p.kind.hasPrefix("model") || ["backgroundGet", "backgroundData", "studio", "modify", "watch"].contains(p.kind)
      {
        Studio.shared.receive(p)
        return
      }
      if p.kind == "recenter", self.committed == id {
        self.requestCalibration()
        return
      }
      if p.kind == "policy", self.committed == id, let route = p.policy {
        self.requests[id]?.policy = route
        self.requests[id]?.automaticRender = p.automaticRender
        self.preference(route, p.automaticRender == true)
      }
      if p.kind == "pause" {
        self.paused.insert(id)
        self.syncCamera()
        self.status("PCに接続済み")
      } else if p.kind == "resume" {
        self.paused.remove(id)
        self.syncCamera()
        self.status("配信中")
      } else if p.kind == "prepare" {
        guard let hash = self.avatar?.fingerprint,
          (p.capabilities?.extras ?? 0) >= 2 || p.hash == hash
            || String(data: p.image ?? Data(), encoding: .utf8)?.split(separator: ",").contains(
              Substring(hash)) == true
        else {
          self.status("PCにもあるモデルを選んでください")
          link.send(Packet(kind: "mismatch"))
          return
        }
        self.requests[id] = p
        if p.videoVersion == 2 {
          link.send(Packet(kind:"capabilities",id:p.id,capabilities:.local))
          self.known[id] = Set(String(decoding:p.image ?? Data(),as:UTF8.self).split(separator:",").map(String.init))
        }
        if !p.mode.usb && p.videoVersion == 2 { link.realtime.listen() }
        self.forceIDR = true
        self.fallbackH264 = false
        if p.seq == 1 {
          self.paused.insert(id)
          link.send(Packet(kind: "ready", id: p.id, capabilities: .local))
        }
        self.syncCamera()
      } else if p.kind == "commit", self.requests[id]?.id == p.id {
        self.committed = id
        self.hub.remember()
        Studio.shared.attach(
          { [weak link] in link?.send($0) }, session: p.id,
          peer: self.requests[id]?.capabilities)
        self.syncCamera()
        if let request = self.requests[id], let route = request.policy {
          self.preference(route, request.automaticRender == true)
          self.qualityChanged(request.videoOptions ?? VideoOptions())
        }
        self.status(
          self.paused.contains(id)
            ? "PCに接続済み" : self.requests[id]?.mode.phone == true ? "iPhoneで描画中" : "表情データをPCに送信中")
        link.send(Packet(kind: "ack", id: p.id, capabilities: .local))
      }
    }
  }
  func stop(_ reason: String, background: Bool = false) {
    handoff = TrackingHandoff()
    let wasForeground = foreground
    // Link closure callbacks reconcile tracking while we tear down the session.
    foreground = false
    // A settings-page trial is demand of its own; no view may get to end it in the background.
    AudioCapture.shared.endTest()
    Microphone.shared.setTrial(false)
    Microphone.shared.setDemand(false)
    defer { foreground = wasForeground && !background }
    hub.stop()
    engine = VideoEngine()
    encoding = false
    streaming = false
    stopTicking()
    if tracking.reset() == .stop { endSession() }
    for l in Array(peers.values) { l.close() }
    committed = nil
    macUse = MacCameraUse()
    avatar = nil
    pose = nil
    Studio.shared.attach(nil)
    Studio.shared.changed = nil
    if background { Studio.shared.demand = nil }
    calibrationID = nil
    calibrationState(nil)
    // TrackingState.reset discards partial samples and retains the completed reference.
    status(reason)
  }
  private var calibrationID: UUID?
  var calibrationState: (String?) -> Void = { _ in }
  func reportCalibration(_ text: String?) {
    calibrationState(text)
    Studio.shared.send?(Packet(kind: "centerStatus", seq: text == nil ? 0 : text == "再試行" ? 2 : 1))
  }
  func requestCalibration() {
    guard foreground, calibrationID == nil else { return }
    let id = UUID()
    calibrationID = id
    if tracking.failure != nil { _ = tracking.reset() }
    tracking.center.beginManual()
    reportCalibration("正面を確認中")
    syncCamera()
    work.asyncAfter(deadline: .now() + 6) { [weak self] in
      guard let self, self.calibrationID == id else { return }
      self.calibrationID = nil
      self.reportCalibration("再試行")
      work.asyncAfter(deadline: .now() + 3) { [weak self] in
        guard let self, self.calibrationID == nil else { return }
        self.reportCalibration(nil)
      }
      self.syncCamera()
    }
  }
  func session(_ session: ARSession, didFailWithError error: Error) {
    guard session === ar else { return }
    // Only the camera failed. The link and the preview request stay for a retry.
    let denied = (error as? ARError)?.code == .cameraUnauthorized
    if tracking.fail(denied ? .denied : .failed(error.localizedDescription)) == .stop {
      endSession()
    }
    status(lastStatus)
  }
  // No pause here: ARKit resumes an interrupted session by itself.
  func sessionWasInterrupted(_ session: ARSession) {
    guard session === ar else { return }
    tracking.interrupt()
    resetPresence()
    lastGaze = nil
    Adaptation.shared.reset()
    Studio.shared.resetCameraInference()
    face = [:]
    faceTime = nil
    Microphone.shared.refresh(retry: false)
    status(lastStatus)
  }
  func sessionInterruptionEnded(_ session: ARSession) {
    guard session === ar else { return }
    tracking.interruptionEnded()
    Microphone.shared.refresh(retry: false)
    watchFrames()
    status(lastStatus)
  }
  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    guard session === ar else { return }
    let interrupted = tracking.interrupted
    guard tracking.frame(capture: frame.timestamp) else { return }
    // ARKit can omit the end of an interruption; the first new frame stands in for it.
    if interrupted { Microphone.shared.refresh(retry: false) }
    let time = now()
    let capture = captureClock.align(frame.timestamp - appTimeOrigin, now: time)
    defer {
      if streaming, cadence.accept(capture,at:now()) {
        tick?.schedule(deadline:.now() + .milliseconds(44),repeating:.nanoseconds(33_333_333))
        self.frame()
      }
    }
    guard let a = frame.anchors.lazy.compactMap({ $0 as? ARFaceAnchor }).first(where: { $0.isTracked })
    else {
      presence.observe(nil, at: capture)
      explicitLoss = true
      tracking.faceMissing()
      lastGaze = nil
      face = [:]
      faceTime = nil
      return
    }
    let cam = frame.camera
    let world = a.transform.columns.3
    let size = cam.imageResolution
    let projected = cam.projectPoint(SIMD3(world.x, world.y, world.z), orientation: .landscapeRight, viewportSize: size)
    presence.observe(SIMD2(Float(projected.x / size.width), Float(projected.y / size.height)), at: capture)
    explicitLoss = false
    let portrait = cam.viewMatrix(for: .portrait)
    let quarter = simd_quatf(cam.viewMatrix(for: .landscapeRight) * portrait.inverse)
    let poseInPortrait = simd_quatf(portrait * a.transform)
    rotation.alignIfFlat(poseInPortrait, quarterTurn: quarter, time: capture)
    let roll = rotation.angle(at: capture)
    if roll == nil && motion.isDeviceMotionActive && (tracking.center.empty || calibrationID != nil)
      && CaptureClock.awaitsMotion(since: motionStart, now: time)
    {
      return
    }
    let orientation = RotationFilter.corrected(
      poseInPortrait, quarterTurn: quarter, roll: roll ?? 0)
    let column = (portrait * a.transform).columns.3
    let position = RotationFilter.corrected(
      simd_quatf(angle: 0, axis: SIMD3<Float>(0, 0, 1)), quarterTurn: quarter, roll: roll ?? 0
    ).act(SIMD3<Float>(column.x, column.y, column.z))
    let shapes = a.blendShapes
    func b(_ key: ARFaceAnchor.BlendShapeLocation) -> Float { shapes[key]?.floatValue ?? 0 }
    let blink = SIMD2<Float>(b(.eyeBlinkLeft), b(.eyeBlinkRight))
    let eyes = EyeDirection.measure(a.leftEyeTransform.columns.2, a.rightEyeTransform.columns.2, blink: blink)
    let oldCenter = calibrationID == nil ? nil : centerTransition.reference(tracking.center, at: capture)
    if tracking.center.sample(orientation, position, manual: calibrationID != nil,
      eyeAngles: max(blink.x, blink.y) < 0.5 ? eyes : nil) {
      centerTransition = CenterTransition(origin: Studio.shared.current.tracking?.smoothCenter == false ? nil : oldCenter, start: capture)
      calibrationID = nil
      reportCalibration(nil)
      syncCamera()
      guard streaming else { return }
    }
    let reference = centerTransition.reference(tracking.center, at: capture)
    let v = RotationFilter.angles(
      orientation, center: reference?.rotation ?? orientation)
    if let eyes {
      lastGaze = EyeDirection.normalized(eyes, center: reference?.gaze ?? .zero)
    } else if min(blink.x, blink.y) < 0.8 {
      lastGaze = nil
    }
    face = [
      "ParamAngleX": v.x, "ParamAngleY": v.y, "ParamAngleZ": v.z, "ParamBodyAngleX": v.x,
      "ParamBodyAngleY": v.y, "ParamBodyAngleZ": v.z,
      "ParamEyeLOpen": 1 - blink.x, "ParamEyeROpen": 1 - blink.y,
      "ParamEyeBallX": lastGaze?.x ?? (b(.eyeLookOutLeft) - b(.eyeLookInLeft)),
      "ParamEyeBallY": lastGaze?.y ?? (b(.eyeLookUpLeft) - b(.eyeLookDownLeft)),
      "ParamMouthOpenY": b(.jawOpen),
      "ParamMouthForm": b(.mouthSmileLeft) + b(.mouthSmileRight) - b(.mouthFrownLeft)
        - b(.mouthFrownRight), "ParamBrowLY": b(.browInnerUp) - b(.browDownLeft),
      "ParamBrowRY": b(.browInnerUp) - b(.browDownRight),
    ]
    face.reserveCapacity(face.count + Self.blendShapes.count + 3)
    for (name, location) in Self.blendShapes {
      if let value = shapes[location] { face[name] = value.floatValue }
    }
    // Metres from the calibrated position; +x is the person's own left.
    let offset = position - (reference?.position ?? position)
    face["head.x"] = offset.x
    face["head.y"] = offset.y
    face["head.z"] = offset.z
    if Studio.shared.current.tracking?.protectMouth != false {
      mouthCover.update(MouthCover.foreground(frame, anchor: a), at: capture, face: &face)
      if mouthCover.amount > 0.5 { presence.deviceMoved(at: capture) }
    } else if mouthCover.amount > 0 { mouthCover = MouthCover() }
    callbackTime = microseconds(time)
    faceTime = microseconds(capture)
    tracking.face(received: now())
  }
  /// Frames before the commit announce capabilities; committed ones carry audio state.
  private var health: RenderHealth?
  private var nextHealth = 0.0
  private func sendFrame(_ packet: inout Packet, to id: UUID) {
    if id == committed {
      if requests[id]?.automaticRender == true {
        if now() >= nextHealth {
          nextHealth = now() + 2
          DispatchQueue.main.async { [weak self] in
            let device = UIDevice.current
            let monitoring = device.isBatteryMonitoringEnabled
            device.isBatteryMonitoringEnabled = true
            defer { device.isBatteryMonitoringEnabled = monitoring }
            let level = device.batteryLevel
            let sample = RenderHealth(
              battery: device.batteryState == .unplugged && level >= 0 ? Int(level * 100) : nil,
              lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
            work.async { self?.health = sample }
          }
        }
        packet.health = health
        if requests[id]?.mode.phone == true { packet.health?.renderMS = (now() - began) * 1000 }
      }
      Studio.shared.piggyback(&packet)
    } else if requests[id]?.videoVersion != 2 {
      packet.capabilities = .local
    }
    packet.videoVersion = requests[id]?.videoVersion
    peers[id]?.send(packet)
  }
  func frame() {
    let heat = ProcessInfo.processInfo.thermalState
    if heat == .critical {
      stop("端末が高温です")
      // Resuming after overheating takes an explicit retry.
      _ = tracking.fail(.failed("端末が高温です。冷えてから再試行してください。"))
      status(lastStatus)
      return
    }

    if encoding && now() - began > 1 {
      encoding = false
      engine = VideoEngine()
    }
    guard streaming else {
      if engine.used {
        engine = VideoEngine()
        encoding = false
      }
      return
    }
    let time = now()
    tracking.tick(at: time)
    let fresh = tracking.fresh(at: time)
    if (tracking.label(at: time), tracking.showsFace(at: time)) != shown { status(lastStatus) }
    let input = inputFrame(fresh: fresh)
    guard let avatar, let pose, requests.keys.contains(where: { !paused.contains($0) }) else {
      return
    }
    let values = pose.values(input, Studio.shared.projected(Studio.shared.current))
    seq += 1
    let n = seq
    if desktop == .windows, let id = committed, let link = peers[id], link.nativeAllowed,
       let p = requests[id], p.videoVersion == 2, p.hash == "auto", !paused.contains(id), p.usage != nil {
      let bg = CameraBackground.current
      if let model = native[id], let deadline = model.deadline, !model.failed, now() > deadline {
        model.retry(link,p)
      }
      if native[id]?.avatar !== avatar || native[id]?.background !== bg || native[id]?.fade != (Studio.shared.current.tracking?.fadeExit != false) {
        let model = WindowsModel(avatar,bg)
        native[id] = model
        model.prepare { [weak self,weak model,weak link] in
          guard let self, let model, let link, self.native[id] === model, self.committed == id,
            self.requests[id]?.usage == p.usage, !self.paused.contains(id) else { return }
          model.next(link,p)
        }
      }
    }
    func needsVideo(_ id:UUID,_ p:Packet) -> Bool {
      if desktop == .windows { return committed != id || native[id]?.ready != true }
      return p.mode.phone || known[id]?.contains(avatar.fingerprint) == false
    }
    var video = [UUID: UUID]()
    for (id, p) in requests where !paused.contains(id) && peers[id]?.busy == false {
      if desktop == .windows, committed == id, let model = native[id], model.ready,
         peers[id]?.nativeAllowed == true, let usage = p.usage {
        peers[id]?.send(Packet(kind:"frame",id:p.id,hash:model.revision,seq:n,values:values,
          heat:heat.rawValue,videoVersion:2,videoSession:p.videoSession,usage:usage,visibility:input.visibility))
      } else if needsVideo(id,p) {
        video[id] = p.id
      } else {
        var packet = Packet(
          kind: "frame", id: p.id, hash: avatar.fingerprint, seq: n, values: values,
          heat: heat.rawValue, visibility: input.visibility < 1 ? input.visibility : nil)
        packet.captured = input.faceTime
        sendFrame(&packet, to: id)
      }
    }
    if !requests.contains(where: { !paused.contains($0.key) && needsVideo($0.key,$0.value) }) {
      if engine.used {
        engine = VideoEngine()
        encoding = false
      }
      return
    }
    guard !video.isEmpty, !encoding else { return }
    encoding = true
    began = now()
    let requestsForVideo = requests.filter { needsVideo($0.key,$0.value) }.values
    var options: VideoOptions?
    if desktop == .mac, requestsForVideo.allSatisfy({ $0.videoVersion == 2 }) {
      options = requestsForVideo.first?.videoOptions ?? VideoOptions()
      if fallbackH264 || !requestsForVideo.allSatisfy({ $0.videoOptions?.hevc == true }) {
        options?.hevc = false
      }
      if fallbackH264 { options?.intra = true }
    }
    if desktop == .windows, requestsForVideo.allSatisfy({ $0.videoVersion == 2 }) {
      options = VideoOptions(quality:requestsForVideo.first?.videoOptions?.quality ?? 0,intra:true)
    }
    if engine.options != options { engine = VideoEngine(options) }
    let force = forceIDR
    forceIDR = false
    let limit = now() < limitUntil ? 2000000 : nil
    let current = engine
    let callback = callbackTime
    let poseEnd = microseconds(now())
    let usages = requests.compactMapValues { $0.usage }
    let targets = video
    let background = CameraBackground.current
    current.used = true
    renderQueue.async { [weak self] in
      current.render(avatar, values, n, background, input.visibility, force, limit) { data, renderEnd in
        work.async { [weak self] in
          guard let self, self.engine === current else { return }
          self.encoding = false
          if data == nil, current.options?.hevc == true {
            self.fallbackH264 = true
            return
          }
          for (id, g) in targets where self.requests[id]?.id == g {
            var packet = Packet(
              kind: data == nil ? "error" : "frame", id: g, seq: n, image: data,
              heat: heat.rawValue)
            if self.desktop == .windows {
              guard let usage = usages[id], self.requests[id]?.usage == usage, !self.paused.contains(id) else { continue }
              packet.videoVersion = self.requests[id]?.videoVersion
              packet.usage = usage
              packet.videoSession = self.videoSession.session
              self.peers[id]?.send(packet)
            } else {
              guard !self.paused.contains(id) else { continue }
              if self.requests[id]?.mode.phone == false { packet.hash = avatar.fingerprint }
              if let capture = input.faceTime, self.requests[id]?.operation == 3 {
                packet.timings = [callback,poseEnd,renderEnd,microseconds(now())].map {
                  UInt32(clamping:$0-capture)
                }
              }
              packet.captured = input.faceTime
              self.sendFrame(&packet, to: id)
            }
          }
        }
      }
    }
  }
}
final class VideoEngine {
  var used = false
  private var renderer: Renderer?
  private let codec: Codec
  let options: VideoOptions?
  init(_ options: VideoOptions? = nil) {
    self.options = options
    codec = Codec(options)
  }
  func render(
    _ avatar: Avatar, _ values: [Float], _ seq: UInt64, _ background: CameraBackground?, _ visibility: Float, _ force: Bool, _ limit: Int?, _ completion: @escaping (Data?,Int64) -> Void
  ) {
    if renderer == nil { renderer = try? Renderer(Avatar(avatar.file)) }
    guard let b = renderer?.draw(values, background: background, visibility: visibility, quality: options?.quality ?? 0) else {
      completion(nil,0)
      return
    }
    let end = microseconds(now())
    codec.encode(b, seq, force:force, limit:limit) { completion($0,end) }
  }
}
final class PhoneState: ObservableObject {
  @Published private(set) var computers = Computers()
  @Published private(set) var selected: UUID?
  @Published private(set) var available = Set<UUID>()
  @Published private(set) var failed = Set<UUID>()
  @Published private(set) var computerError: String?
  var current: Computer? { computers.entries.first { $0.id == selected } }
  var desktop: Desktop { current?.desktop ?? .mac }
  func togglePreview() {
    pausedForPC = false
    previewPlaying.toggle()
  }
  func reload() {
    do {
      computers = try Computers.load()
      computerError = nil
      if foreground { activate() }
    } catch { computerError = error.localizedDescription }
  }
  private func edit(_ change: (inout Computers) -> Void) {
    guard !registering else { return }
    do {
      var next = try Computers.load()
      change(&next)
      try next.save()
      computers = next
      computerError = nil
      if next.entries.isEmpty { stop() }
      else if foreground { activate() }
    } catch { computerError = error.localizedDescription }
  }
  func allowRendering(_ id:UUID,_ consent:Bool) {
    edit { list in
      if let i = list.entries.firstIndex(where:{ $0.id == id && $0.desktop == .windows }) {
        list.entries[i].windowsRendering = consent
      }
    }
  }
  func select(_ next: UUID?) {
    edit { $0.pinned = next }
  }
  func rename(_ id: UUID, _ name: String) {
    edit { list in
      guard let index = list.entries.firstIndex(where: { $0.id == id }) else { return }
      list.entries[index].name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    }
  }
  func remove(_ id: UUID) { edit { $0.remove(id) } }
  @Published var stream = VideoOptions()
  func setQuality(_ value:VideoOptions) {
    stream = value
    let t = tracker
    work.async { t.requestQuality(value) }
  }
  @Published var automatic = false
  var choice: Bool? { automatic ? nil : mode?.phone ?? false }
  @Published var route = Route.auto
  let flow = Enrollment()
  var enabled = true, foreground = false
  @Published var registering = false
  func activate() {
    foreground = true
    let t = tracker
    work.async { t.resumeLocal() }
    guard !registering, enabled, !computers.entries.isEmpty else { return }
    let list = computers
    work.async { t.start(list) }
  }
  func choose(_ r: Route, phone: Bool?) {
    guard var m = mode else { return }
    if let phone { m.phone = phone }
    let next = m
    let t = tracker
    work.async { t.request(next, route: r, automatic: phone == nil) }
  }
  @Published var message = "単体モード"
  @Published var camera: TrackingIssue?
  @Published var running = false
  @Published var previewPlaying = true
  private(set) var pausedForPC = false
  @Published var tracking = false
  @Published var calibration: String?
  @Published var live = false
  @Published var mount = "取得中"
  @Published var mode: Mode?
  let tracker = Tracker()
  init() {
    reload()
    tracker.hub.changed = { [weak self] selected, available, failed in
      DispatchQueue.main.async {
        self?.selected = selected
        self?.available = available
        self?.failed = failed
      }
    }
    tracker.pausePreview = { [weak self] in
      DispatchQueue.main.async {
        guard let self, self.previewPlaying else { return }
        self.pausedForPC = true
        self.previewPlaying = false
      }
    }
    tracker.calibrationState = { [weak self] value in
      DispatchQueue.main.async { self?.calibration = value }
    }
    tracker.qualityChanged = { [weak self] options in
      Studio.shared.preview.quality = options.quality
      DispatchQueue.main.async { self?.stream = options }
    }
    tracker.preference = { [weak self] r, automatic in
      DispatchQueue.main.async {
        self?.route = r
        self?.automatic = automatic
      }
    }
    flow.beginRegistration = { [weak self] in
      self?.registering = true
    }
    flow.cancelled = { [weak self] in
      guard let self else { return }
      self.registering = false
      if self.foreground { self.activate() }
    }
    flow.finished = { [weak self] _ in
      guard let self else { return }
      self.registering = false
      self.enabled = true
      self.reload()
    }
    tracker.mounted = { [weak self] text in DispatchQueue.main.async { self?.mount = text } }
    tracker.publish = { [weak self] text, running, mode, tracking, live, camera in
      DispatchQueue.main.async {
        self?.message = text
        self?.running = running
        self?.mode = mode
        self?.tracking = tracking
        self?.live = live
        self?.camera = camera
      }
    }
  }
  func stop(background: Bool = false) {
    let t = tracker
    work.async {
      t.stop(background ? "停止中" : "単体モード", background: background)
      // Stopping the listener while waiting for a Mac keeps the same preview owner.
      if !background && Studio.shared.localWatching { t.syncCamera() }
    }
  }
}
@main struct PhoneApp: App {
  @StateObject var state = PhoneState()
  @Environment(\.scenePhase) var phase
  var body: some Scene {
    WindowGroup {
      PhonePreview(state: state)
        .onChange(of: phase, initial: true) { _, p in
          if p == .active { state.activate() }
          if p == .background {
            state.foreground = false
            state.flow.cancel()
            state.stop(background: true)
          }
        }
        .onChange(of: state.running || state.tracking, initial:true) { _, v in
          UIApplication.shared.isIdleTimerDisabled = v
        }
    }
  }
}
private struct ConnectionButton: View {
  @ObservedObject var state: PhoneState
  @State private var confirmingStop = false

  var body: some View {
    if state.running {
      Button("接続を切って自動接続を停止", systemImage: "xmark.circle", role: .destructive) {
        confirmingStop = true
      }
      .confirmationDialog("PCとの接続を切って自動接続を停止しますか？", isPresented: $confirmingStop, titleVisibility: .visible) {
        Button("接続を切って自動接続を停止", role: .destructive) {
          state.enabled = false
          state.stop()
        }
      } message: {
        Text("PCへの配信も停止します。「自動接続を再開」で接続し直せます。")
      }
    } else {
      Button("自動接続を再開", systemImage: "link") {
        state.enabled = true
        state.activate()
      }
    }
  }
}

struct DesktopInstallHelp: View {
  @State private var desktop = Desktop.mac
  private let guide = URL(string: "https://gw31415.github.io/PuriCamera/")!
  var body: some View {
    List {
      Section("1. パソコンで開く") {
        Text("下のリンクをパソコンに送って、パソコンのブラウザで開きます。")
        ShareLink(item: guide) { Label("PC版の入手先を共有", systemImage: "square.and.arrow.up") }
        SwiftUI.Link("gw31415.github.io/PuriCamera/", destination: guide)
      }
      Section("2. パソコンにインストール") {
        Picker("インストール手順", selection: $desktop) {
          ForEach(Desktop.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented)
        if desktop == .mac {
          Text("MacではHomebrewがおすすめです。ターミナルで次のコマンドを実行すると、USB接続用のツールも入ります。")
          Text("brew install --cask gw31415/tap/puricamera").font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
          Text("Homebrewを使わない場合は、配布ページのZIPを展開し、PuriCameraをアプリケーションに移します。起動後、設定でカメラ拡張を有効にします。")
          Text("Appleシリコン搭載のMacとmacOS 14.4以降が必要です。")
        } else {
          Text("「Windows版をダウンロード」を選び、PuriCameraSetup.exeを実行します。インストール後、スタートメニューからPuriCameraを開きます。")
          Text("Windows 11 x64が必要です。")
        }
      }
      Section("3. iPhoneとつなぐ") {
        Text("まずは両方を同じネットワークにつなぎます。設定に戻り、iPhoneで「PCを追加」、PCで「ペアリング」を押してください。6桁の番号が一致したら両方で承認します。")
      }
    }.navigationTitle("PC版の入れ方")
  }
}

private struct PausedPreview: View {
  let desktop: Desktop?
  let resume: () -> Void
  @State private var compact = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    Button(action: resume) {
      VStack(spacing: 10) {
        Image(systemName: "play.circle").font(.largeTitle)
        if let desktop, !compact {
          Text(desktop.rawValue + "に接続しました").font(.headline)
          Text("省電力のため、iPhoneのプレビューを一時停止中").font(.subheadline)
        }
        Text("タップでプレビューを再開").font(.callout)
      }.multilineTextAlignment(.center).padding().contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white.opacity(compact ? 0.6 : 0.9))
    .accessibilityLabel("プレビューを再開")
    .task(id: desktop) {
      compact = false
      guard desktop != nil else { return }
      do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { compact = true }
    }
  }
}

private struct PhonePreview: View {
  @Environment(\.scenePhase) private var phase
  @ObservedObject var state: PhoneState
  @ObservedObject private var studio = Studio.shared
  @State private var settings = false
  @State private var token = UUID()

  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @State private var tools = false
  private var hideable: Bool {
    showPreview && state.camera == nil && !voiceOver && state.calibration == nil
  }

  private var showPreview: Bool {
    state.previewPlaying && !state.registering && !settings
      && studio.previewAvailable && studio.editorOwner == nil && previewVisible(phase)
  }

  private func sync() {
    studio.watch(token, showPreview ? studio.selection : nil)
  }

  var body: some View {
    ZStack {
      Color.clear
      if state.registering {
        ScrollView {
          PairControls(flow: state.flow, saved: "", forget: {}).padding()
        }.defaultScrollAnchor(.center)
      } else if let issue = state.camera {
        CameraNotice(issue: issue, tracker: state.tracker).padding()
      } else if !state.previewPlaying {
        PausedPreview(desktop: state.pausedForPC && state.mode != nil ? state.desktop : nil) {
          state.togglePreview()
        }
      }
    }
    .contentShape(Rectangle())
    .onTapGesture { if hideable { tools.toggle() } }
    .task(id: tools) {
      guard tools else { return }
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { tools = false }
    }
    .onChange(of: hideable) { tools = false }
    .animation(.easeInOut(duration: 0.18), value: tools)
    .safeAreaInset(edge: .top) {
      if !hideable || tools {
      HStack {
        Circle().fill(state.live ? .red : state.tracking ? .green : .secondary)
          .frame(width: 9, height: 9)
        Text(state.calibration ?? (state.live ? (state.current?.name ?? "PC") + "に配信中" : state.mode?.label ?? state.message))
          .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.75)
        Spacer()
        Button { settings = true } label: {
          Image(systemName: "gearshape").frame(width: 44, height: 44)
        }.accessibilityLabel("設定").disabled(state.registering)
      }.padding(.leading, 14).background(.regularMaterial, in: Capsule()).padding(.horizontal)
    }
    }
    .safeAreaInset(edge: .bottom) {
      if !state.registering && (!hideable || tools) {
        HStack(spacing: 0) {
          Button {
            state.togglePreview()
          } label: {
            Label(state.previewPlaying ? "プレビューを一時停止" : "プレビューを再生",
                  systemImage: state.previewPlaying ? "pause.fill" : "play.fill")
              .frame(width: 44, height: 44)
          }
          Button {
            let tracker = state.tracker
            work.async { tracker.requestCalibration() }
          } label: {
            Label("正面を再設定", systemImage: "faceid").frame(width: 44, height: 44)
          }.disabled(state.calibration == "正面を確認中")
          BackgroundButton(floating: true)
          if state.computers.entries.isEmpty {
            Button { settings = true } label: {
              Label("PCとペアリング", systemImage: "link").labelStyle(.titleAndIcon).font(.caption).padding(.horizontal, 8).frame(minHeight: 44)
            }
          } else {
            ConnectionButton(state: state).frame(width: 44, height: 44)
          }
        }.labelStyle(.iconOnly).buttonStyle(.plain).background(.regularMaterial, in: Capsule())
          .padding(.bottom, 8)
      }
    }
    // The picture uses the entire display. Only controls should inherit safe-area insets.
    .background {
      Color.black.overlay {
        if showPreview {
          Monitor(fullScreen: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("アバターのプレビュー")
            .accessibilityIdentifier("avatar-preview")
        }
      }.ignoresSafeArea()
    }
    .foregroundStyle(.white)
    .environment(\.colorScheme, .dark)
    .modifier(StudioAlert())
    .sheet(isPresented: Binding(
      get: { !settings && studio.showingBackgrounds },
      set: { if !$0 { studio.showingBackgrounds = false } }
    )) { BackgroundGallery() }
    .sheet(isPresented: $settings) {
      NavigationStack {
        List {
          Section("モデルと背景") {
            StreamingModelRow()
            BackgroundButton().buttonStyle(.plain).accessibilityIdentifier("settings-background")
          }
          Section("配信と接続") {
            if state.desktop == .windows {
              Text(state.message)
              Text("ペアリング済みのPCの「…」から、PCでの描画と映像のみの配信を切り替えられます。")
                .font(.caption).foregroundStyle(.secondary)
              Text("配信中はこの画面を前面に保ってください。")
                .font(.caption).foregroundStyle(.secondary)
            } else if state.mode != nil {
              RoutePicker(
                route: Binding(get: { state.route }, set: { state.choose($0, phone: state.choice) }),
                phone: Binding(get: { state.choice }, set: { state.choose(state.route, phone: $0) }))
              VideoControls(options:Binding(get:{ state.stream },set:state.setQuality))
              StreamingHint()
            } else if !state.computers.entries.isEmpty {
              Text(state.message)
              Text("PCに接続すると、描画する端末と接続方法を選べます。")
                .font(.caption).foregroundStyle(.secondary)
            }
            if !state.computers.entries.isEmpty && !state.registering { ConnectionButton(state: state) }
            if state.tracking { Text(state.mount) }
          }
          ComputerSettings(state: state)
          Section(Page.customizationTitle) {
            ForEach(Page.customization) { page in
              NavigationLink {
                PhoneSettingsPage(page: page, state: state).navigationTitle(page.rawValue)
              } label: {
                Label(page.rawValue, systemImage: page.icon)
              }
            }
          }
          Section("このアプリについて") {
            NavigationLink("プライバシーポリシー") {
              AppDocument(resource: "Privacy").navigationTitle("プライバシーポリシー")
            }
            NavigationLink("ライセンス") {
              AppDocument(resource: "Notices").navigationTitle("ライセンス")
            }
            SwiftUI.Link("サポート", destination: URL(string: "https://gw31415.github.io/PuriCamera/")!)
          }
        }.navigationTitle("設定").navigationBarTitleDisplayMode(.inline).toolbar {
          ToolbarItem(placement: .confirmationAction) { Button("閉じる") { settings = false } }
        }
      }.sheet(isPresented: $studio.showingBackgrounds) { BackgroundGallery() }
      .modifier(StudioAlert()).environmentObject(state)
    }
    .onChange(of: state.registering) { if state.registering { settings = false } }
    .onChange(of: showPreview, initial: true) { sync() }
    .onChange(of: studio.selection) { if showPreview { sync() } }
    .onDisappear { studio.watch(token, nil) }
  }
}

/// The camera failure and its remedy, for a Form on a page that watches the preview.
struct CameraSection: View {
  @EnvironmentObject private var state: PhoneState
  var body: some View {
    if let issue = state.camera {
      Section("カメラ") {
        CameraNotice(issue: issue, tracker: state.tracker, inForm: true)
      }
    }
  }
}

/// Scrolls only when landscape or large text leaves too little height, keeping retry reachable.
/// A Form already scrolls and draws its own background.
private struct CameraNotice: View {
  let issue: TrackingIssue
  let tracker: Tracker
  var inForm = false
  @Environment(\.openURL) private var openURL
  var body: some View {
    if inForm {
      content.frame(maxWidth: .infinity)
    } else {
      ViewThatFits(in: .vertical) {
        content
        ScrollView { content }.frame(minHeight: 88)
      }.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
  }
  private var content: some View {
    VStack(spacing: 8) {
      Text(issue.reason).font(.footnote).multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      if issue == .denied {
        Button("設定アプリを開く", systemImage: "gear") {
          if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }.buttonStyle(.bordered)
      } else if issue.canRetry {
        Button("再試行", systemImage: "arrow.clockwise") {
          let t = tracker
          work.async { t.retryCamera() }
        }.buttonStyle(.bordered)
      }
    }.padding(12)
  }
}

private struct PhoneSettingsPage: View {
  let page: Page
  @ObservedObject var state: PhoneState
  @Environment(\.scenePhase) private var phase
  @ObservedObject private var studio = Studio.shared
  @State private var token = UUID()
  @State private var visible = false
  private var active: Bool {
    visible && phase == .active && studio.editorOwner == nil
      && (page == .face || page == .parameters)
  }
  private func sync() { studio.watch(token, active ? studio.selection : nil) }
  var body: some View {
    Group {
      if page == .face || page == .parameters {
        GeometryReader { g in
          let wide = g.size.width > g.size.height
          let layout =
            wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
          layout {
            VStack(spacing: 8) {
              Monitor()
              if let issue = state.camera {
                CameraNotice(issue: issue, tracker: state.tracker).layoutPriority(1)
              }
            }.frame(
              maxWidth: wide ? g.size.width * 0.44 : .infinity,
              maxHeight: wide
                ? .infinity : min(g.size.height * (state.camera == nil ? 0.32 : 0.5), 360)
            ).padding(12)
            CommonPage(page: page)
          }
        }
      } else {
        CommonPage(page: page)
      }
    }
    .onAppear {
      visible = true
      sync()
    }
    .onDisappear {
      visible = false
      studio.watch(token, nil)
    }
    .onChange(of: active) { _, _ in sync() }
    .onChange(of: studio.selection) { _, _ in if active { sync() } }
  }
}

import PhotosUI

private struct AppDocument: View {
  let resource: String
  var body: some View {
    ScrollView {
      if let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
        let text = try? String(contentsOf: url, encoding: .utf8)
      {
        Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
      } else {
        Text("文書を読み込めませんでした。")
      }
    }
  }
}
