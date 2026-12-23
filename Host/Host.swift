import Combine
import VideoToolbox
import CoreMedia
import CoreVideo
import Network
import SwiftUI
import os

// One bounded playout queue per stream. Schedule only while packets are pending.
private final class Playout {
  private var pending = [(Double, Packet)]()
  private var wake: DispatchWorkItem?
  private var last = 0.0
  private var jitter = 0.0
  func reset() {
    wake?.cancel()
    wake = nil
    pending.removeAll()
    last = 0
    jitter = 0
  }
  func enqueue(_ packet: Packet, usb: Bool, output: @escaping (Packet) -> Void) {
    let t = now()
    if t - last > 0.20 { reset() }
    if last > 0 {
      jitter = 0.85 * jitter + 0.15 * min(0.08, abs(t - last - 1.0 / 30))
    }
    last = t
    let target = usb ? min(0.005, jitter) : min(0.020, 0.005 + 2 * jitter)
    pending.append((t, packet))
    if pending.count > 1 { pending.removeFirst() }
    if wake == nil { schedule(t + target, output) }
  }
  private func schedule(_ deadline: Double, _ output: @escaping (Packet) -> Void) {
    let task = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.wake = nil
      let time = now()
      self.pending.removeAll { time - $0.0 > 0.050 }
      guard !self.pending.isEmpty else { return }
      let (_, p) = self.pending.removeFirst()

      output(p)
    }
    wake = task
    work.asyncAfter(deadline: .now() + max(0, deadline - now()), execute: task)
  }
}
final class Path {
  fileprivate let frames = Playout(), samples = Playout()
  var info: Packet?
  var capabilities: Capabilities?
  var usbID = "", idleStart = false
  var newPhoneAnnouncement = false
  var connectionCheck: UUID?
  var sentAutomatic = false
  var sentPolicy: Route?
  let id = UUID(), mode: Mode
  var link: Link?, proxy: Process?
  var endpoint: WirelessEndpoint?, commitSent = false
  var infrastructure: Bool { endpoint?.infrastructure == true }
  var waitingForSelection = false, selected = false
  let gpu = DispatchQueue(label: "avatar.path", qos: .userInitiated)
  var renderer: Renderer?, codec = Codec(), drawing = false
  var backlog = [Packet]()
  var received: UInt64 = 0
  var lastRequest = -1.0
  var missingHash: String?
  var failedRenderer: String?
  var calibration: (start:Double, token:UInt64)?
  var samplesRTT = [(Double,Double)]()
  var pipeline = [Double]()
  var pendingCapture: (Int64,Double)?
  var estimatedDelay: Double?
  func probe() {
    let token = UInt64.random(in:1...UInt64.max)
    calibration = (now(),token)
    link?.send(Packet(kind:"clockProbe",id:id,seq:token))
  }
  func calibrate(_ p:Packet) {
    guard p.id == id, let c = calibration, c.token == p.seq, let remote = p.operation else { return }
    calibration = nil
    let dt = now()-c.start
    guard dt < 0.1 else { return }
    samplesRTT.append((dt,c.start+dt/2-Double(remote)/1e6))
    if samplesRTT.count > 15 { samplesRTT.removeFirst() }
  }
  func record(_ stamp:Int64, capture:Int64?) {
    guard let capture, let best = samplesRTT.min(by: { $0.0 < $1.0 }) else { return }
    pendingCapture = (stamp, Double(capture)/1e6+best.1)
  }
  func receipt(_ stamp:Int64) {
    guard let c = pendingCapture, c.0 == stamp else { return }
    pendingCapture = nil
    let delay = (now()-c.1)*1000
    guard (0...1000).contains(delay) else { return }
    #if DEBUG
    Logger().debug("PuriAck \(stamp),\(Int64(delay*1000))")
    #endif
    pipeline.append(delay)
    if pipeline.count > 150 { pipeline.removeFirst() }
  }
  func summary() -> String {
    guard pipeline.count >= 5 else { return "" }
    let s = pipeline.sorted()
    let median = s[s.count/2]
    estimatedDelay = median
    return String(format:"  撮影→拡張受信（推定）p50 %.1f / p95 %.1f ms",median,s[s.count*95/100])
  }
  var failures = 0
  var gpuTime = 0.0
  var hold = 0.0
  var waiting: Int64?, sequence: UInt64 = 0
  // A rejected frame gets no receipt. Only a newer candidate frame may retry
  // after the extension's 250 ms freshness window. Keep the active path gated.
  func allowsFrame(from path: Path, at time: CMTime) -> Bool {
    guard let waiting else { return true }
    return self === path && !commitSent && time.seconds >= Double(waiting) / 1e6 + 0.300
  }
  // Idle candidates skip the camera wait but may own phone subscriptions before the ACK.
  var canDiscardCandidate: Bool { waiting == nil && !commitSent }
  init(_ m: Mode) { mode = m }
  func close() {

    frames.reset()
    samples.reset()
    link?.closed = nil
    link?.close()
    if let proxy, proxy.isRunning { proxy.terminate() }
    proxy = nil
  }
  deinit { close() }
}
// One Bonjour service can be visible to both browsers. A failed LAN attempt
// must not consume the peer-enabled attempt for that same service.
struct WirelessEndpoint: Hashable {
  let service: NWEndpoint
  let infrastructure: Bool
}

final class Session {
  var peerDiscovery: NWBrowser?
  var peerWindow = PeerWindow()
  var peerEndpoints = Set<WirelessEndpoint>()
  var lanEndpoints = Set<WirelessEndpoint>()
  var discovery: NWBrowser?, cables: CableEvents?
  var nearby = Set<WirelessEndpoint>(), attempted = Set<WirelessEndpoint>(), failedUSB = Set<String>()
  private var wirelessBackoff = 1.0
  private var usbRetryDelay = [String: Double]()
  var automaticRender = false
  var selector = RenderSelector()
  lazy var macLoad = MacLoad()
  var policy = Route.auto, desiredPhone = false
  var stall: DispatchSourceTimer?
  var connected = [String]()
  var preference: (Route, Bool?) -> Void = { _, _ in }
  var active: Path?, candidate: Path?, avatar: Avatar?
  var code = "", udid = ""
  let camera = CameraOut()
  let standby = CameraStandby()
  var paused = false
  var lastSequence: UInt64 = 0
  var signal: (String, Mode?, Bool) -> Void = { _, _, _ in }
  var retryAvailable: (Bool) -> Void = { _ in }
  var metrics: (String) -> Void = { _ in }
  var videoOptions: VideoOptions {
    let d = UserDefaults.standard
    return VideoOptions(quality:d.integer(forKey:"streamQuality"),
      hevc:(d.object(forKey:"useHEVC") == nil || d.bool(forKey:"useHEVC")) && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
      intra:d.bool(forKey:"intraOnly"))
  }
  func updateQuality() {
    for r in [active,candidate].compactMap({ $0 }) where r.selected {
      r.link?.send(Packet(kind:"quality",id:r.id,videoOptions:videoOptions))
    }
  }
  var frameCount = 0, mediaBytes = 0
  var lastWall = now(), lastCPU = clock()
  func report(_ p: Packet, _ r: Path) {
    let tick = clock()
    let wall = now()
    let cpu = 100 * Double(tick - lastCPU) / Double(CLOCKS_PER_SEC) / max(0.001, wall - lastWall)
    let elapsed = wall - lastWall
    let latency = r.summary()
    let fps = Double(frameCount)/elapsed
    if r.mode.phone && (fps < 24 || (r.estimatedDelay ?? 0) > (r.mode.usb ? 50 : 80)) {
      r.link?.send(Packet(kind:"reduce",id:r.id))
    }
    lastCPU = tick
    lastWall = wall
    if automaticRender, candidate == nil, let health = p.health,
      selector.shouldSwitch(at: wall, mode: r.mode, remote: health, heat: p.heat,
                            gpu: r.gpuTime, load: macLoad, receivedFPS: (r.estimatedDelay ?? 0) > (r.mode.usb ? 75 : 120) ? min(19,fps) : fps) {
      desiredPhone = !r.mode.phone
      reconcile()
    }
    let heat = [0: "通常", 1: "温かい", 2: "高温", 3: "過熱"][p.heat] ?? "不明"
    let gpu = r.mode.phone ? "—" : String(format: "%.1f ms", r.gpuTime)
    let summary = String(
        format: "Host CPU %.0f%%   Metal %@\n受信 %.0f fps   %.3f Mbps   iPhone %@", cpu, gpu,
        Double(frameCount) / elapsed, Double(mediaBytes) * 8e-6 / elapsed, heat) + latency
    metrics(summary)
    #if DEBUG
    Logger().debug("Puri media \(summary,privacy:.public)")
    #endif
  }
  func update(_ s: String) { signal(s, active?.mode, candidate != nil) }
  func stop(_ s: String) {
    stall?.cancel()
    stall = nil
    Studio.shared.attach(nil)
    candidate?.close()
    active?.close()
    active = nil
    candidate = nil
    lastSequence = 0
    paused = false
    refreshCamera()
    update(s)
  }
  func fail(_ r: Path, _ reason: String) {
    guard candidate === r || active === r else { return }
    if automaticRender, candidate === r, let active, active.mode.usb == r.mode.usb,
      active.mode.phone != r.mode.phone {
      // A failed renderer handoff does not invalidate the working transport.
      selector.handoffFailed(at: now())
      desiredPhone = active.mode.phone
    } else {
      if r.mode.usb && !r.newPhoneAnnouncement {
        failedUSB.insert(r.usbID)
        retryCable(r.usbID)
      }
      if let ep = r.endpoint, nearby.contains(ep) {
        attempted.insert(ep)
        retryWireless(ep)
      }
    }
    work.async { [weak self] in self?.reconcile() }
    if candidate === r {
      if r.waiting != nil {
        camera.stop()
        if active != nil {
          do {
            try camera.start()
          } catch {
            stop(error.localizedDescription)
            return
          }
        }
      }
      candidate = nil
      r.close()
      if let a = active {
        // Without a candidate commit the iPhone never left this route. After one it may have,
        // and every commit drops its subscriptions, so announce this route again.
        if r.commitSent {
          a.link?.send(Packet(kind: "commit", id: a.id))
          Studio.shared.attach(
            { [weak a] packet in a?.link?.send(packet) }, session: a.id, peer: a.capabilities)
          // The Mac keeps its session, so attaching does not announce the microphone.
          Microphone.shared.reannounce()
        }
        if !paused { armStall() }
      }
      if active == nil || (policy != .auto && active?.mode.usb != r.mode.usb) {
        stop(reason)
      } else {
        update(reason)
      }
    } else if active === r {
      active = nil
      refreshCamera()
      Studio.shared.attach(nil)
      r.close()
      if candidate == nil {
        if discovery != nil && policy == .auto && r.mode.usb {
          // Do not reset the CMIO sink while falling back to nearby.
          lastSequence = 0

          update("ワイヤレスに切り替え中")
        } else {
          stop(reason)
        }
      } else {
        update("再接続中")
      }
    }
  }
  // A listener may recover while its Bonjour record remains unchanged.
  private func retryWireless(_ endpoint: WirelessEndpoint) {
    guard let discovery else { return }
    let delay = wirelessBackoff
    wirelessBackoff = min(30,delay * 2)
    work.asyncAfter(deadline:.now()+delay) { [weak self, weak discovery] in
      guard let self, let discovery, self.discovery === discovery,
        self.policy != .wired, self.nearby.contains(endpoint),
        self.attempted.remove(endpoint) != nil else { return }
      if self.active == nil && self.candidate == nil { self.reconcile() }
    }
  }
  // No Bonjour event arrives when a USB-only iPhone returns from background.
  private func retryCable(_ id: String) {
    guard let discovery, connected.contains(id) else { return }
    let delay = usbRetryDelay[id] ?? 1
    usbRetryDelay[id] = min(30, delay * 2)
    work.asyncAfter(deadline: .now() + delay) { [weak self, weak discovery] in
      guard let self, let discovery, self.discovery === discovery,
        self.policy != .wireless, self.connected.contains(id),
        self.active == nil, self.candidate == nil, self.failedUSB.remove(id) != nil else { return }
      self.reconcile()
    }
  }
  func prepare(_ m: Mode) {
    guard candidate == nil, active?.mode != m else { return }

    let r = Path(m)
    r.usbID = udid
    if !m.usb {
      r.endpoint = lanEndpoints.subtracting(attempted).first ?? nearby.subtracting(attempted).first
    }
    candidate = r
    update("準備中　" + m.label)
    do {

      guard let f = Studio.shared.file else { throw Failure("モデルがありません") }
      if avatar?.fingerprint != f.id { avatar = try Avatar(f) }
      try camera.start()
      r.usbID = udid
      work.asyncAfter(deadline: .now() + (m.usb ? 3 : 5)) { [weak self, weak r] in
        guard let self, let r, self.candidate === r, !r.waitingForSelection, !r.selected else { return }
        self.fail(r, "接続の切り替えが時間内に完了しませんでした")
      }
      if m.usb {
        let (p, local) = try USBForward.start(udid, to: NWEndpoint.Port(rawValue: Pair.streamPort(code))!)
        r.proxy = p
        work.asyncAfter(deadline: .now() + 0.35) { [weak self, weak r] in
          guard let self, let r, self.candidate === r else { return }
          guard p.isRunning else {
            self.fail(r, "USBでの転送を開始できませんでした")
            return
          }
          self.connect(r, .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: local)!))
        }
      } else {
        guard let ep = r.endpoint else { throw Failure("接続待ち") }
        connect(r, ep.service)
      }
    } catch { fail(r, error.localizedDescription) }
  }
  func offer(_ r: Path) {
    guard let link = r.link, link.c.state == .ready else { return }
    link.send(Packet(kind: "offer", id: r.id, mode: r.mode, seq: camera.idle ? 1 : 0, operation: r.infrastructure ? 1 : nil))
  }
  private func heartbeat(_ r: Path) {
    work.asyncAfter(deadline: .now() + 2) { [weak self, weak r] in
      guard let self, let r, self.candidate === r || self.active === r, let link = r.link else { return }
      guard now() - link.last < 7 else { link.close(); return }
      self.offer(r)
      if r.selected { r.probe() }
      self.heartbeat(r)
    }
  }
  private func selected(_ r: Path) {
    guard r === candidate, !r.selected, let a = avatar else { return }
    if r.mode.usb { usbRetryDelay[r.usbID] = nil }
    r.selected = true
    r.waitingForSelection = false
    r.idleStart = camera.idle
    r.sentAutomatic = automaticRender
    r.sentPolicy = policy
    #if DEBUG
    let timingRequest: UInt64? = 3
    #else
    let timingRequest: UInt64? = nil
    #endif
    r.link?.send(Packet(
      kind: "prepare", id: r.id, mode: r.mode, hash: a.fingerprint, seq: r.idleStart ? 1 : 0,
      image: Data(Studio.shared.files.map(\.id).joined(separator: ",").utf8),
      automaticRender: automaticRender, policy: policy, capabilities: .local, videoVersion: 2, operation: timingRequest, videoOptions:videoOptions))
    work.asyncAfter(deadline: .now() + (r.mode.usb ? 3 : 5)) { [weak self, weak r] in
      guard let self, let r, self.candidate === r else { return }
      self.fail(r, "接続の切り替えが時間内に完了しませんでした")
    }
  }
  func connect(_ r: Path, _ endpoint: NWEndpoint) {
    let p = Pair.parameters(code, !r.mode.usb && !r.infrastructure)
    if !r.mode.usb { p.requiredInterfaceType = .wifi }
    let l = Link(NWConnection(to: endpoint, using: p))
    r.link = l
    l.opened = { [weak self, weak r] in
      guard let self, let r else { return }
      self.offer(r)
      if r.selected { r.probe() }
      self.heartbeat(r)
    }
    l.closed = { [weak self, weak r, weak l] s in
      guard let self, let r, r.link === l else { return }
      self.fail(r, s)
    }
    work.asyncAfter(deadline: .now() + 1.5) { [weak l, weak r] in
      if let r, let l, r.link === l, l.c.state != .ready, !r.mode.usb { l.close("接続先を変更") }
    }
    l.packet = { [weak self, weak r] p in
      guard let self, let r else { return }
      if !r.selected {
        guard p.id == r.id else { return }
        if p.kind == "selected" {
          if r.mode.usb, p.videoVersion == 2 {
            let params = Pair.parameters(self.code, false)
            params.serviceClass = .background
            r.link?.bindBulk(Link(NWConnection(to:endpoint, using:params)), id:r.id, server:false)
          }
          self.selected(r)
        }
        else if p.kind == "standby", !r.waitingForSelection {
          r.waitingForSelection = true
          self.update("iPhoneで接続先の選択を待っています")
        }
        return
      }
      if !r.mode.usb && (p.kind == "mediaPort" || p.kind == "syncPort") {
        r.link?.realtime.connect(p)
        return
      }
      if r === self.active && p.kind == "frame" {
        self.frameCount += 1
        self.mediaBytes += r.link?.receivedBytes ?? 0
        if now() - self.lastWall >= 1 {
          self.report(p, r)
          self.frameCount = 0
          self.mediaBytes = 0
        }
      }
      self.receive(p, r)
    }
    l.start()
  }
  func syncDemand() {
    if let r = candidate {
      guard r.selected else { offer(r); return }
      if camera.idle && !r.idleStart, r.link?.c.state == .ready {
        r.idleStart = true
        r.link?.send(Packet(kind: "pause"))
        sendCommit(r)
      }
      return
    }
    guard let a = active else { return }
    let idle = camera.idle
    guard paused != idle else { return }
    a.frames.reset()
    a.pipeline.removeAll(); a.estimatedDelay = nil; a.pendingCapture = nil
    a.backlog.removeAll()
    paused = idle
    lastWall = now()
    lastCPU = clock()
    mediaBytes = 0
    frameCount = 0
    a.link?.send(Packet(kind: idle ? "pause" : "resume"))
    if idle {
      stall?.cancel()
      stall = nil
    } else {
      armStall()
    }
    update(idle ? "通話・配信アプリでカメラに「PuriCamera」を選んでください" : "配信中")
  }
  func armStall() {
    if stall == nil {
      let deadline = DispatchSource.makeTimerSource(queue: work)
      deadline.setEventHandler { [weak self] in
        guard let self, let a = self.active, !self.paused, self.candidate == nil else { return }
        self.fail(a, "映像またはカメラ拡張からの応答が途切れました")
      }
      stall = deadline
      deadline.resume()
    }
    stall?.schedule(deadline: .now() + 3)
  }
  func received() {
    if let r = candidate, let w = r.waiting, !r.commitSent, camera.ack >= w {
      sendCommit(r)
    } else if let active, !paused {
      if active.pendingCapture != nil { active.receipt(camera.ack) }
      armStall()
    }
  }
  private func sendCommit(_ r: Path) {
    guard !r.commitSent else { return }
    r.commitSent = true
    r.link?.send(Packet(kind: "commit", id: r.id))
  }
  func commit(_ r: Path) {
    guard r === candidate, r.link?.dead == false else { return }
    let old = active
    active = r
    r.probe()
    Studio.shared.attach(
      { [weak r] packet in r?.link?.send(packet) }, session: r.id, peer: r.capabilities)
    if let info = r.info { Studio.shared.receive(info) }
    paused = r.idleStart
    attempted.removeAll()
    candidate = nil
    wirelessBackoff = 1
    lastSequence = r.sequence
    r.waiting = nil
    old?.close()
    lastWall = now()
    lastCPU = clock()
    mediaBytes = 0
    frameCount = 0
    if !paused { armStall() }
    reconcile()
    update(paused ? "通話・配信アプリでカメラに「PuriCamera」を選んでください" : "配信中")
  }
  func receive(_ p: Packet, _ r: Path) {
    guard r === active || r === candidate else { return }
    // Any traffic on this authenticated connection confirms the old session is alive.
    r.connectionCheck = nil
    r.newPhoneAnnouncement = false
    if p.kind == "requestQuality", r === active, p.id == r.id, let options = p.videoOptions,
      (0...3).contains(options.quality) {
      let d = UserDefaults.standard
      d.set(options.quality,forKey:"streamQuality")
      d.set(options.hevc,forKey:"useHEVC")
      d.set(options.intra,forKey:"intraOnly")
      updateQuality()
      return
    }
    if p.kind == "clockReply" { r.calibrate(p); return }
    if p.kind == "studio" { r.info = p }
    if p.id == r.id, let capabilities = p.capabilities { r.capabilities = capabilities }
    if r === active && p.id == r.id && p.kind == "frame" { Studio.shared.observe(p) }
    if p.kind.hasPrefix("audio") {
      if r === active { Microphone.shared.receive(p) }
      return
    }
    if p.kind == "sample" {
      guard r === active else { return }
      Studio.shared.observe(p)
      r.samples.enqueue(p, usb: r.mode.usb) { [weak self, weak r] packet in
        guard let self, let r, r === self.active else { return }
        Studio.shared.receive(packet)
      }
      return
    }
    if p.kind.hasPrefix("model") || ["backgroundGet", "backgroundData", "studio", "rejected", "centerStatus"].contains(p.kind) {
      if r === active { Studio.shared.receive(p) }
      return
    }
    if p.kind == "mismatch" {
      fail(r, "モデルが一致しません")
      return
    }
    guard p.id == r.id else { return }
    if p.kind == "ready", r === candidate, r.idleStart {
      sendCommit(r)
      return
    }
    if p.kind == "request", r === active {
      let route = p.policy ?? policy
      let choice = p.automaticRender == true ? nil : p.mode.phone
      preference(route, choice)
      configure(route, phone: choice)
      return
    }
    if p.kind == "ack" {
      if r === candidate && (r.idleStart || r.commitSent) { commit(r) }
      return
    }
    if p.kind == "error" {
      fail(r, "iPhoneの映像変換に失敗しました")
      return
    }
    guard p.kind == "frame", p.seq > r.received, !paused || r === candidate else { return }
    var p = p
    p.arrival = now()
    r.received = p.seq
    if !r.mode.phone, !p.hash.isEmpty {
      let available = Studio.shared.files.contains { $0.id == p.hash } && r.failedRenderer != p.hash
      if !available || p.image != nil {
        if r.missingHash != p.hash || available {
          r.link?.send(Packet(kind:available ? "modelAvailable" : "modelUnavailable",id:r.id,hash:p.hash))
          r.missingHash = available ? nil : p.hash
        }
        if !available && p.image == nil { return }
      }
    }
    if r === candidate || p.image != nil {
      r.frames.reset()
      draw(p, r)
      return
    }
    r.frames.enqueue(p, usb: r.mode.usb) { [weak self, weak r] packet in
      guard let self, let r, r === self.active else { return }
      self.draw(packet, r)
    }
  }
  private func draw(_ p: Packet, _ r: Path) {
    guard p.seq > r.sequence, !paused || r === candidate, candidate?.allowsFrame(from: r, at: hostClock()) != false else { return }
    if r.drawing {
      // Independent frames supersede old work. Retain a bounded decode chain
      // for predictive video and never evict a recovery IDR for a dependent unit.
      if p.image.map(AccessUnit.isDependent) != true { r.backlog.removeAll() }
      if r.backlog.count < 3 { r.backlog.append(p) }
      else if now()-r.lastRequest > 0.15 {
        r.lastRequest = now()
        r.link?.send(Packet(kind:"keyframe",id:r.id))
      }
      return
    }
    let decodeStart = now()
    let matched = p.hash.isEmpty ? Studio.shared.file : Studio.shared.files.first { $0.id == p.hash }
    // A newly selected iPhone model may still be transferring on the first frames.
    let source = matched ?? Studio.shared.files.first(where: \.bundled)
    let background = CameraBackground.current
    let entrance = standby.entrance()
    let quality = r.mode.phone ? nil : UserDefaults.standard.integer(forKey: "streamQuality")
    r.drawing = true
    r.gpu.async { [weak self] in
      let image: CVPixelBuffer?
      if p.image != nil {
        image = p.image.flatMap { r.codec.decode($0, seq:p.seq) }
      } else {
        if let source, r.renderer?.avatar.fingerprint != source.id {
          r.renderer = try? Renderer(Avatar(source))
        }
        image = source == nil ? nil : r.renderer?.draw(matched == nil ? r.renderer?.avatar.base ?? [] : p.values, background: background, visibility: p.visibility ?? 1, quality: quality)
      }
      let output = image.map { entrance?($0) ?? $0 }
      let gpuTime = p.image == nil ? (r.renderer?.gpuTime ?? 0) : 0
      work.async { [weak self] in
        guard let self, r === self.active || r === self.candidate else { return }
        r.gpuTime = gpuTime
        r.drawing = false
        guard let image = output else {
          if p.image != nil {
            if now()-r.lastRequest > 0.10 {
              r.failures += 1
              r.lastRequest = now()
              r.link?.send(Packet(kind:"keyframe",id:r.id,seq:UInt64(r.failures)))
            }
            while let first = r.backlog.first, first.image.map(AccessUnit.isDependent) == true {
              r.backlog.removeFirst()
            }
            if !r.backlog.isEmpty { self.draw(r.backlog.removeFirst(),r) }
            return
          }
          if !p.hash.isEmpty, p.videoVersion == 2 {
            r.failedRenderer = p.hash
            r.link?.send(Packet(kind:"modelUnavailable",id:r.id,hash:p.hash))
            return
          }
          self.fail(r, "映像の生成に失敗しました")
          return
        }
        r.failures = 0
        self.deliver(image, p.seq, r, capture:p.captured, packet:p, start:decodeStart)
        if !r.backlog.isEmpty { self.draw(r.backlog.removeFirst(),r) }
      }
    }
  }
  func deliver(_ image: CVPixelBuffer, _ n: UInt64, _ r: Path, capture:Int64?, packet:Packet, start:Double) {
    guard !paused || r === candidate, candidate?.allowsFrame(from: r, at: hostClock()) != false else { return }
    if r === candidate {
      if r.hold == 0 { r.hold = now() }
      guard n >= lastSequence else { return }
    } else if let c = candidate, c.hold > 0 {
      if now() - c.hold < 0.1 { return }
      c.hold = 0
    }
    if r === candidate, let pending = r.waiting, camera.ack >= pending {
      sendCommit(r)
      return
    }
    if let stamp = camera.send(image) {
      if Studio.shared.current.tracking?.fadeExit != false { standby.delivered(image) }
      r.record(stamp,capture:capture)
      #if DEBUG
      if let origin = r.pendingCapture, origin.0 == stamp, let arrival = packet.arrival {
        if n % 30 == 0, let data = packet.image, data.count > 2 {
          Logger().debug("Puri media codec \(data[data.startIndex+2])")
        }
        let timing = packet.timings?.map { String($0) }.joined(separator:",") ?? "0,0,0,0"
        let key = packet.image.map { AccessUnit.isDependent($0) ? "P" : "I" } ?? "M"
        let path = packet.datagram == true ? "Q" : "T"
        let value = "\(stamp),\(key),\(path),\(packet.image?.count ?? 0),\(timing),\(microseconds(arrival-origin.1)),\(microseconds(start-arrival)),\(microseconds(now()-start))"
        Logger().debug("PuriStage \(value,privacy:.public)")
      }
      #endif
      r.sequence = n
      if r === candidate {
        r.waiting = stamp
      } else {
        lastSequence = n
      }
    }
  }
}
final class HostState: ObservableObject {
  static let shared = HostState()
  let engine = Session(), activation = Activation()
  @Published var destination: Page? = .settings
  @Published var extensionReady = false
  func checkExtension() {
    work.async { [engine] in
      if engine.camera.queue == nil { engine.refreshCamera() }
      let probe = CameraOut()
      let ready = probe.available
      DispatchQueue.main.async { self.extensionReady = ready }
    }
  }
  @Published var route =
    Route(rawValue: UserDefaults.standard.string(forKey: "route") ?? "") ?? .auto
  @Published var phone: Bool? = (UserDefaults.standard.object(forKey: "automaticRender") as? Bool ?? true)
    ? nil : UserDefaults.standard.bool(forKey: "phoneRender")
  @Published var enabled = false
  @Published var registering = false
  private var resumeAfterCancel = false
  let flow = Enrollment()
  @Published var current: Mode?
  @Published var busy = false
  @Published var canRetry = false
  @Published var stats = ""
  @Published var extensionStatus = ""
  @Published var message = "停止中"
  @Published var code = Pair.load()

  init() {
    work.async { [engine] in engine.setupCamera() }
    flow.usbPhones = Cable.phones
    flow.beginRegistration = { [weak self] in
      guard let self else { return }
      self.registering = true
      self.resumeAfterCancel = self.enabled
      self.stop()
    }
    flow.cancelled = { [weak self] in
      guard let self else { return }
      self.registering = false
      if self.resumeAfterCancel { self.start() }
    }
    flow.finished = { [weak self] key in
      guard let self else { return }
      self.registering = false
      self.code = key
      self.start()
    }
    engine.preference = { [weak self] route, phone in
      DispatchQueue.main.async {
        self?.route = route
        self?.phone = phone
      }
    }
    engine.metrics = { [weak self] text in DispatchQueue.main.async { self?.stats = text } }
    activation.note = { [weak self] s in
      self?.extensionStatus = s
      self?.checkExtension()
      Logger().notice("Puri status \(s,privacy:.public)")
    }
    engine.retryAvailable = { [weak self] available in
      DispatchQueue.main.async { self?.canRetry = available }
    }
    engine.signal = { [weak self] s, m, b in
      DispatchQueue.main.async {
        Logger().notice("Puri status \(s,privacy:.public)")
        self?.message = s
        if self?.current != m { self?.stats = "" }
        self?.current = m
        self?.busy = b

      }
    }
  }
  func start() {
    guard !code.isEmpty, !enabled else { return }
    enabled = true
    let e = engine
    let k = code
    let r = route
    let f = phone
    work.async {
      e.startAuto(k)
      e.configure(r, phone: f)
    }
  }
  func change(_ r: Route, _ f: Bool?) {
    route = r
    phone = f
    let e = engine
    work.async { e.configure(r, phone: f) }
  }
  func stop() {
    enabled = false
    let e = engine
    work.async { e.disable() }
  }
  func forget() {
    stop()
    do {
      try Pair.remove()
      code = ""
    } catch { flow.note = error.localizedDescription }
  }
}
@MainActor
final class WorkspaceWindow: NSObject, NSWindowDelegate {
  static let shared = WorkspaceWindow()
  private var window: NSWindow?

  func open(_ page: Page) {
    let state = HostState.shared
    state.destination = page
    if window == nil {
      let panel = NSWindow(contentViewController: NSHostingController(
        rootView: Workspace(state: state).frame(minWidth: 650, minHeight: 470)))
      panel.title = "PuriCamera"
      panel.styleMask.insert(.resizable)
      panel.setContentSize(NSSize(width: 880, height: 620))
      panel.center()
      panel.isReleasedWhenClosed = false
      panel.delegate = self
      window = panel
    }
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  func windowWillClose(_ notification: Notification) {
    window = nil
  }
}

@MainActor
final class LaunchDelegate: NSObject, NSApplicationDelegate {
  let activation = Activation()
  private lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var connection: AnyCancellable?
  func applicationWillFinishLaunching(_ notification: Notification) {
    _ = HostState.shared
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    if let button = item.button {
      button.target = self
      button.action = #selector(clicked)
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      connection = HostState.shared.$current.sink { [weak button] mode in
        button?.image = NSImage(systemSymbolName: mode == nil ? "video" : "video.fill",
                                accessibilityDescription: "PuriCamera")
      }
    }
    HostState.shared.start()
    let update = CommandLine.arguments.contains("--update-camera")
    if update || CommandLine.arguments.contains("--activate-camera") {
      activation.note = { message in
        Logger().notice("Puri status \(message,privacy:.public)")
        DispatchQueue.main.async { HostState.shared.checkExtension() }
      }
      activation.install(update: update)
    }
  }

  @objc private func clicked() {
    let event = NSApp.currentEvent
    guard event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true else {
      FloatingPreview.shared.toggle()
      return
    }
    guard let button = item.button else { return }
    let menu = NSMenu()
    menu.addItem(withTitle: "ペアリング…", action: #selector(pair), keyEquivalent: "").target = self
    menu.addItem(withTitle: "設定…", action: #selector(settings), keyEquivalent: ",").target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "終了", action: #selector(quit), keyEquivalent: "q").target = self
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
  }
  @objc private func pair() { WorkspaceWindow.shared.open(.pair) }
  @objc private func settings() { WorkspaceWindow.shared.open(.settings) }
  @objc private func quit() {
    work.sync { HostState.shared.engine.disable() }
    NSApp.terminate(nil)
  }
}
@main struct HostApp: App {
  @NSApplicationDelegateAdaptor(LaunchDelegate.self) var delegate
  var body: some Scene {
    Settings { EmptyView() }
  }
}
struct Workspace: View {
  @ObservedObject var state: HostState
  @ObservedObject var studio = Studio.shared
  @Environment(\.scenePhase) var phase
  var body: some View {
    NavigationSplitView {
      List(selection: $state.destination) {
        Label(Page.settings.rawValue, systemImage: Page.settings.icon).tag(Page.settings)
        Section(Page.customizationTitle) {
          ForEach(Page.customization) { p in
            Label(p.rawValue, systemImage: p.icon).tag(p)
          }
        }
        Section {
          Label(Page.pair.rawValue, systemImage: Page.pair.icon).tag(Page.pair)
        }
      }.navigationSplitViewColumnWidth(min: 153, ideal: 180)
    } detail: {
      let p = state.destination ?? .settings
      NavigationStack {
        Group {
          switch p {
          case .settings:
            Form {
              Section("カメラ拡張") {
                Label(
                  state.extensionReady ? "有効" : "カメラ拡張を有効にしてください",
                  systemImage: state.extensionReady
                    ? "checkmark.circle.fill" : "puzzlepiece.extension")
                if !state.extensionStatus.isEmpty { Text(state.extensionStatus) }
                if !state.extensionReady { Button("カメラ拡張を有効にする") { state.activation.install() } }
                Button("システム設定を開く") {
                  if let url = URL(
                    string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
                  {
                    NSWorkspace.shared.open(url)
                  }
                }
              }
              Section("モデルと背景") {
                StreamingModelRow()
                BackgroundButton().buttonStyle(.plain).modifier(BackgroundDrop())
                Text("背景はモデルごとに保存します。プレビューに画像をドロップして追加できます。")
                  .font(.caption).foregroundStyle(.secondary)
              }
              Section("配信と接続") {
                Text(state.message)
                if state.code.isEmpty && !state.registering {
                  Button("ペアリング") { state.destination = .pair }
                  PhoneInstallHelp()
                  Text("iPhoneの設定で「PCを追加」を押し、両方で番号を確認してください。")
                    .font(.caption).foregroundStyle(.secondary)
                } else if !state.registering {
                  RoutePicker(
                    route: Binding(get: { state.route }, set: { state.change($0, state.phone) }),
                    phone: Binding(get: { state.phone }, set: { state.change(state.route, $0) }))
                  VideoPreferences { [engine = state.engine] in
                    work.async { engine.updateQuality() }
                  }
                  if state.enabled {
                    if state.canRetry && !state.busy {
                      Button("接続を再試行") { state.change(state.route, state.phone) }
                    }
                    Button("接続を切って自動接続を停止", role: .destructive) { state.stop() }
                  } else {
                    Button("自動接続を再開") { state.start() }
                  }
                }
                StreamingHint()
                if !state.stats.isEmpty { Text(state.stats).monospacedDigit() }
              }
            }.formStyle(.grouped).onAppear { state.checkExtension() }
          case .pair:
            VStack(spacing: 20) {
              Image(systemName: "macbook.and.iphone").font(.system(size: 52)).foregroundStyle(.blue)
              Text("iPhoneとのペアリング").font(.title.bold())
              PairControls(flow: state.flow, saved: state.code, forget: state.forget)
              if !state.registering { PhoneInstallHelp() }
            }.padding(30)
          default: CommonPage(page: p)
          }
        }.navigationTitle(p.rawValue)
      }.id(p)
    }.sheet(isPresented: $studio.showingBackgrounds) { BackgroundGallery() }
    .modifier(StudioAlert()).onChange(of: phase) { _, v in
      if v == .active { state.checkExtension() }
    }
  }
}

private struct PhoneInstallHelp: View {
  @State private var showing = false
  var body: some View {
    Button("iPhone版の入れ方", systemImage: "qrcode") { showing = true }
      .popover(isPresented: $showing) {
        VStack(spacing: 12) {
          Text("iPhoneにインストール").font(.headline)
          Image("iphone-guide").interpolation(.none).resizable().frame(width: 188, height: 188)
            .accessibilityHidden(true)
          Text("MacのXcodeを使います。QRコードで同じ手順をiPhoneでも確認できます。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          SwiftUI.Link("このMacで手順を開く", destination: URL(string: "https://github.com/gw31415/PuriCamera/blob/main/docs/development.md")!)
        }.frame(width: 236).padding(20)
      }
  }
}

private struct VideoPreferences: View {
  @AppStorage("streamQuality") var quality = 0
  @AppStorage("intraOnly") var intra = false
  @AppStorage("useHEVC") var hevc = true
  let change: () -> Void
  var body: some View {
    VideoControls(options:Binding(get:{
      VideoOptions(quality:quality,hevc:hevc,intra:intra)
    },set:{ next in
      quality = next.quality
      hevc = next.hevc
      intra = next.intra
      change()
    }))
  }
}
