import CoreVideo
import Network
import SwiftUI
import os

extension Mode {
  var label: String { (phone ? "iPhone描画" : "Mac描画") + " · " + (usb ? "USB" : "近接") }
}
final class Path {
  var usbID = "", idleStart = false
  var sentPolicy: Route?
  let id = UUID(), mode: Mode
  var link: Link?, proxy: Process?
  var endpoint: NWEndpoint?, commitSent = false
  let gpu = DispatchQueue(label: "avatar.path", qos: .userInitiated)
  var renderer: Renderer?, codec = Codec(), drawing = false, latest: Packet?
  var gpuTime = 0.0
  var hold = 0.0
  var waiting: Int64?, sequence: UInt64 = 0
  init(_ m: Mode) { mode = m }
  func close() {

    link?.closed = nil
    link?.close()
    if let proxy, proxy.isRunning { proxy.terminate() }
    proxy = nil
  }
  deinit { close() }
}
final class Session {
  var discovery: NWBrowser?, cables: CableEvents?
  var nearby = Set<NWEndpoint>(), attempted = Set<NWEndpoint>(), failedUSB = Set<String>()
  var policy = Route.auto, desiredPhone = false
  var stall: DispatchSourceTimer?
  var connected = [String]()
  var preference: (Route, Bool) -> Void = { _, _ in }
  var active: Path?, candidate: Path?, avatar: Avatar?
  var code = "", udid = ""
  let camera = CameraOut()
  var paused = false
  var lastSequence: UInt64 = 0
  var signal: (String, Mode?, Bool) -> Void = { _, _, _ in }
  var metrics: (String) -> Void = { _ in }
  var frameCount = 0
  var lastWall = now(), lastCPU = clock()
  func report(_ p: Packet, _ r: Path) {
    let tick = clock()
    let wall = now()
    let cpu = 100 * Double(tick - lastCPU) / Double(CLOCKS_PER_SEC) / max(0.001, wall - lastWall)
    let elapsed = wall - lastWall
    lastCPU = tick
    lastWall = wall
    let heat = [0: "通常", 1: "温かい", 2: "高温", 3: "過熱"][p.heat] ?? "不明"
    let gpu = r.mode.phone ? "—" : String(format: "%.1f ms", r.gpuTime)
    metrics(
      String(
        format: "Host CPU %.0f%%   Metal %@\n受信 %.0f fps   iPhone %@", cpu, gpu,
        Double(frameCount) / elapsed, heat))
  }
  func update(_ s: String) { signal(s, active?.mode, candidate != nil) }
  func stop(_ s: String) {
    stall?.cancel()
    stall = nil
    camera.stop()
    candidate?.close()
    active?.close()
    active = nil
    candidate = nil
    lastSequence = 0
    paused = false
    update(s)
  }
  func fail(_ r: Path, _ reason: String) {
    guard candidate === r || active === r else { return }
    if r.mode.usb { failedUSB.insert(r.usbID) }
    if let ep = r.endpoint, nearby.contains(ep) { attempted.insert(ep) }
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
        a.link?.send(Packet(kind: "commit", id: a.id))
        if !paused { armStall() }
      }
      if active == nil || (policy != .auto && active?.mode.usb != r.mode.usb) {
        stop(reason)
      } else {
        update(reason)
      }
    } else if active === r {
      active = nil
      r.close()
      if candidate == nil {
        if discovery != nil && policy == .auto && r.mode.usb {
          // Do not reset the CMIO sink while falling back to nearby.
          lastSequence = 0

          update("近接に切替中")
        } else {
          stop(reason)
        }
      } else {
        update("再接続中")
      }
    }
  }
  func prepare(_ m: Mode) {
    guard candidate == nil, active?.mode != m else { return }

    let r = Path(m)
    r.usbID = udid
    if !m.usb { r.endpoint = nearby.subtracting(attempted).first }
    candidate = r
    update("準備中　" + m.label)
    do {

      if avatar == nil { avatar = try Avatar() }
      try camera.start()
      r.usbID = udid
      work.asyncAfter(deadline: .now() + (m.usb ? 3 : 5)) { [weak self, weak r] in
        guard let self, let r, self.candidate === r else { return }
        self.fail(r, "切替タイムアウト")
      }
      if m.usb {
        let p = Process()
        let local = UInt16.random(in: 50000...62000)
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/iproxy")
        p.arguments =
          ["-l", "-s", "127.0.0.1"] + (udid.isEmpty ? [] : ["-u", udid]) + ["\(local):49722"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        r.proxy = p
        work.asyncAfter(deadline: .now() + 0.35) { [weak self, weak r] in
          guard let self, let r, self.candidate === r else { return }
          guard p.isRunning else {
            self.fail(r, "USB転送を開始できません")
            return
          }
          self.connect(r, .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: local)!))
        }
      } else {
        guard let ep = r.endpoint else { throw Failure("接続待ち") }
        r.endpoint = ep
        connect(r, ep)
      }
    } catch { fail(r, error.localizedDescription) }
  }
  func connect(_ r: Path, _ endpoint: NWEndpoint) {
    let p = Pair.parameters(code, !r.mode.usb)
    if !r.mode.usb { p.requiredInterfaceType = .wifi }
    let l = Link(NWConnection(to: endpoint, using: p))
    r.link = l
    l.opened = { [weak self, weak r] in
      guard let self, let r, let a = self.avatar else { return }
      r.idleStart = self.camera.idle
      r.sentPolicy = self.policy
      r.link?.send(
        Packet(
          kind: "prepare", id: r.id, mode: r.mode, hash: a.fingerprint, seq: r.idleStart ? 1 : 0,
          policy: self.policy))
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
      if r === self.active && p.kind == "frame" {
        self.frameCount += 1
        if now() - self.lastWall >= 1 {
          self.report(p, r)
          self.frameCount = 0
        }
      }
      self.receive(p, r)
    }
    l.start()
  }
  func syncDemand() {
    if let r = candidate {
      if camera.idle && !r.idleStart, r.link?.c.state == .ready {
        r.idleStart = true
        r.link?.send(Packet(kind: "pause"))
        r.link?.send(Packet(kind: "commit", id: r.id))
      }
      return
    }
    guard let a = active else { return }
    let idle = camera.idle
    guard paused != idle else { return }
    paused = idle
    a.link?.send(Packet(kind: idle ? "pause" : "resume"))
    if idle {
      stall?.cancel()
      stall = nil
    } else {
      armStall()
    }
    update(idle ? "カメラの使用待ち" : "配信中")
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
      r.commitSent = true
      r.link?.send(Packet(kind: "commit", id: r.id))
    } else if active != nil && !paused {
      armStall()
    }
  }
  func commit(_ r: Path) {
    guard r === candidate, r.link?.dead == false else { return }
    let old = active
    active = r
    paused = r.idleStart
    attempted.removeAll()
    candidate = nil
    lastSequence = r.sequence
    r.waiting = nil
    old?.close()
    if !paused { armStall() }
    reconcile()
    update(paused ? "カメラの使用待ち" : "配信中")
  }
  func receive(_ p: Packet, _ r: Path) {
    guard r === active || r === candidate else { return }
    if p.kind == "mismatch" {
      fail(r, "モデルが一致しません")
      return
    }
    guard p.id == r.id else { return }
    if p.kind == "ready", r === candidate, r.idleStart {
      r.link?.send(Packet(kind: "commit", id: r.id))
      return
    }
    if p.kind == "request", r === active {
      let route = p.policy ?? policy
      preference(route, p.mode.phone)
      configure(route, phone: p.mode.phone)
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
    guard p.kind == "frame", p.seq > r.sequence, !paused || r === candidate else { return }
    if candidate?.waiting != nil { return }
    if r.drawing {
      r.latest = p
      return
    }
    r.drawing = true
    r.gpu.async { [weak self] in
      let image: CVPixelBuffer?
      if r.mode.phone {
        image = p.image.flatMap(r.codec.decode)
      } else {
        if r.renderer == nil { r.renderer = try? Renderer(Avatar()) }
        image = r.renderer?.draw(p.values)
      }
      let gpuTime = r.renderer?.gpuTime ?? 0
      work.async { [weak self] in
        guard let self, r === self.active || r === self.candidate else { return }
        r.gpuTime = gpuTime
        r.drawing = false
        guard let image else {
          self.fail(r, "映像の生成に失敗しました")
          return
        }
        self.deliver(image, p.seq, r)
        if let next = r.latest {
          r.latest = nil
          self.receive(next, r)
        }
      }
    }
  }
  func deliver(_ image: CVPixelBuffer, _ n: UInt64, _ r: Path) {
    guard !paused || r === candidate, candidate?.waiting == nil else { return }
    if r === candidate {
      if r.hold == 0 { r.hold = now() }
      guard n >= lastSequence else { return }
    } else if let c = candidate, c.hold > 0 {
      if now() - c.hold < 0.1 { return }
      c.hold = 0
    }
    if let stamp = camera.send(image) {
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
  @Published var route =
    Route(rawValue: UserDefaults.standard.string(forKey: "route") ?? "") ?? .auto
  @Published var phone = UserDefaults.standard.bool(forKey: "phoneRender")
  @Published var enabled = false
  @Published var registering = false
  private var resumeAfterCancel = false
  let flow = Enrollment()
  @Published var current: Mode?
  @Published var busy = false
  @Published var stats = ""
  @Published var message = "停止中"
  @Published var code = Pair.load()

  init() {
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
      self?.message = s
      Logger().notice("Puri status \(s,privacy:.public)")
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
  func change(_ r: Route, _ f: Bool) {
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
final class LaunchDelegate: NSObject, NSApplicationDelegate {
  let activation = Activation()
  func applicationDidFinishLaunching(_ notification: Notification) {
    HostState.shared.start()
    if CommandLine.arguments.contains("--activate-camera") {
      activation.note = { Logger().notice("Puri status \($0,privacy:.public)") }
      activation.install()
    }
  }
}
@main struct HostApp: App {
  @NSApplicationDelegateAdaptor(LaunchDelegate.self) var delegate
  @StateObject var state = HostState.shared
  var body: some Scene {
    MenuBarExtra("PuriCamera", systemImage: state.current == nil ? "video" : "video.fill") {
      VStack(alignment: .leading, spacing: 14) {
        Text("PuriCamera").font(.title2.bold())
        Text(state.current?.label ?? "未接続").font(.headline)
        if !state.stats.isEmpty { Text(state.stats).font(.caption.monospacedDigit()) }
        Text(state.registering ? "ペアリング中" : state.message).foregroundStyle(.secondary)
        if !state.code.isEmpty && !state.registering {
          Picker(
            "描画", selection: Binding(get: { state.phone }, set: { state.change(state.route, $0) })
          ) {
            Text("Mac").tag(false)
            Text("iPhone").tag(true)
          }.pickerStyle(.segmented)
          Picker(
            "接続", selection: Binding(get: { state.route }, set: { state.change($0, state.phone) })
          ) {
            ForEach(Route.allCases, id: \.self) { r in Text(r.rawValue).tag(r) }
          }.pickerStyle(.segmented)
          if state.enabled {
            Button("再接続") { state.change(state.route, state.phone) }
            Button("停止") { state.stop() }
          } else {
            Button("自動接続を再開") { state.start() }
          }
        }
        PairControls(flow: state.flow, saved: state.code, forget: state.forget)
        Divider()
        HStack {
          Button("カメラ拡張を有効化") { state.activation.install() }
          Spacer()
          Button("終了") {
            let e = state.engine
            work.sync { e.disable() }
            NSApp.terminate(nil)
          }
        }
      }.padding(18).frame(width: 340)
    }.menuBarExtraStyle(.window)
  }
}
