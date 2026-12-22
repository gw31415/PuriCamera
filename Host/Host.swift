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
  let id = UUID(), mode: Mode, started = now()
  var link: Link?, browser: NWBrowser?, proxy: Process?
  var options = [NWEndpoint](), attempted = Set<NWEndpoint>()
  let gpu = DispatchQueue(label: "avatar.path", qos: .userInitiated)
  var renderer: Renderer?, codec = Codec(), drawing = false, latest: Packet?
  var gpuTime = 0.0
  var since = 0.0, hold = 0.0, lastCommit = 0.0
  var waiting: Int64?, sequence: UInt64 = 0, ack = false, lastFrame = now()
  init(_ m: Mode) { mode = m }
  func close() {
    browser?.cancel()
    link?.closed = nil
    link?.close()
    if let proxy, proxy.isRunning { proxy.terminate() }
    proxy = nil
  }
  deinit { close() }
}
final class Session {
  var watchdog: DispatchSourceTimer?
  var policy = Route.auto, desiredPhone = false
  var nextAttempt = 0.0, cooldown = 0.0, failures = 0, usbIndex = 0
  var connected = [String]()
  var preference: (Route, Bool) -> Void = { _, _ in }
  var active: Path?, candidate: Path?, avatar: Avatar?
  var code = "", udid = ""
  let camera = CameraOut()
  var lastArrival = 0.0, receiptID: Int64 = 0, idleSince = 0.0, paused = false
  var timer: DispatchSourceTimer?, lastPing = 0.0, lastSequence: UInt64 = 0
  var signal: (String, Mode?, Bool) -> Void = { _, _, _ in }
  var metrics: (String) -> Void = { _ in }
  var lastWall = now(), lastCPU = clock()
  func report(_ p: Packet, _ r: Path) {
    let tick = clock()
    let wall = now()
    let cpu = 100 * Double(tick - lastCPU) / Double(CLOCKS_PER_SEC) / max(0.001, wall - lastWall)
    lastCPU = tick
    lastWall = wall
    let heat = [0: "通常", 1: "温かい", 2: "高温", 3: "過熱"][p.heat] ?? "不明"
    let gpu = r.mode.phone ? "—" : String(format: "%.1f ms", r.gpuTime)
    metrics(
      String(
        format: "Host CPU %.0f%%   Metal %@\n往復 %.0f ms   iPhone %@", cpu, gpu,
        max(0, wall * 1000 - Double(p.seq)), heat))
  }
  func update(_ s: String) { signal(s, active?.mode, candidate != nil) }
  func stop(_ s: String) {
    timer?.cancel()
    timer = nil
    camera.stop()
    candidate?.close()
    active?.close()
    active = nil
    candidate = nil
    lastSequence = 0
    receiptID = 0
    paused = false
    idleSince = 0
    update(s)
  }
  func fail(_ r: Path, _ reason: String) {
    guard candidate === r || active === r else { return }
    retry(r)
    if candidate === r {
      if r.waiting != nil {
        camera.stop()
        if let a = active {
          do {
            try camera.start()
            a.ack = false
            a.lastFrame = now()
            lastArrival = now()
            receiptID = 0
          } catch {
            stop(error.localizedDescription)
            return
          }
        }
      }
      candidate = nil
      r.close()
      active?.ack = false
      if active == nil || (policy != .auto && active?.mode.usb != r.mode.usb) {
        stop(reason)
      } else {
        update(reason)
      }
    } else if active === r {
      active = nil
      r.close()
      if candidate == nil {
        if watchdog != nil && policy == .auto && r.mode.usb {
          // Do not reset the CMIO sink while falling back to nearby.
          lastSequence = 0
          nextAttempt = 0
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

    idleSince = 0
    let r = Path(m)
    candidate = r
    update("準備中　" + m.label)
    do {

      if avatar == nil { avatar = try Avatar() }
      try camera.start()
      r.usbID = udid
      if timer == nil {
        let t = DispatchSource.makeTimerSource(queue: work)
        timer = t
        t.schedule(deadline: .now(), repeating: .milliseconds(15))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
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
        let p = NWParameters.tcp
        p.includePeerToPeer = true
        p.requiredInterfaceType = .wifi
        let browser = NWBrowser(for: .bonjour(type: service, domain: nil), using: p)
        r.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak r] results, _ in
          guard let self, let r, self.candidate === r else { return }
          r.options = results.map { $0.endpoint }.filter { !Enrollment.pairing($0) }
          self.attempt(r)
        }
        browser.start(queue: work)
      }
    } catch { fail(r, error.localizedDescription) }
  }
  func attempt(_ r: Path) {
    guard r === candidate, r.link == nil,
      let ep = r.options.first(where: { !r.attempted.contains($0) })
    else { return }
    r.attempted.insert(ep)
    connect(r, ep)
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
      if r === self.candidate, !r.mode.usb, r.waiting == nil, !r.drawing, r.hold == 0 {
        r.latest = nil
        r.link = nil
        self.attempt(r)
      } else {
        self.fail(r, s)
      }
    }
    work.asyncAfter(deadline: .now() + 1.5) { [weak l, weak r] in
      if let r, let l, r.link === l, l.c.state != .ready, !r.mode.usb { l.close("接続先を変更") }
    }
    l.packet = { [weak self, weak r] p in if let r { self?.receive(p, r) } }
    l.start()
  }
  func poll() {
    let t = now()
    if let r = candidate {
      if r.idleStart && r.ack {
        commit(r)
      } else if let w = r.waiting {
        if camera.ack >= w {
          if r.ack {
            commit(r)
          } else if t - r.since > 0.6 {
            fail(r, "確定応答なし")
          } else if t - r.lastCommit >= 0.1 {
            r.lastCommit = t
            r.link?.send(Packet(kind: "commit", id: r.id))
          }
        } else if t - r.since > 0.22 {
          fail(r, "拡張から応答がありません")
        }
      } else if t - r.started > (r.mode.usb ? 3 : 5) {
        fail(r, active == nil ? "iPhoneの接続待ち" : "切替タイムアウト")
      }
    }
    if t - lastPing > 0.5 {
      lastPing = t
      if let a = active, candidate == nil {
        if camera.idle {
          if idleSince == 0 { idleSince = t }
          if !paused, t - idleSince >= 2 {
            paused = true
            a.link?.send(Packet(kind: "pause"))
            update("カメラの使用待ち")
          }
        } else {
          idleSince = 0
          if paused {
            paused = false
            a.link?.send(Packet(kind: "resume"))
            lastArrival = t
            a.lastFrame = t
            update("配信中")
          }
        }
        if !paused {
          let stamp = camera.ack
          if stamp > receiptID {
            receiptID = stamp
            lastArrival = t
          }
          if t - a.lastFrame > 3 || t - lastArrival > 3 {
            fail(a, "映像またはカメラ拡張からの応答が途切れました")
            return
          }
        }
      }
      for r in [active, candidate].compactMap({ $0 }) where r.link?.c.state == .ready {
        r.link?.send(
          Packet(kind: r === active && !r.ack ? "commit" : "ping", id: r.id, seq: UInt64(t * 1000)))
      }
    }
  }
  func commit(_ r: Path) {
    guard r === candidate, r.link?.dead == false else { return }
    let old = active
    active = r
    paused = r.idleStart
    failures = 0
    nextAttempt = 0
    candidate = nil
    lastSequence = r.sequence
    lastArrival = now()
    r.waiting = nil
    old?.close()
    update(paused ? "カメラの使用待ち" : "配信中")
  }
  func receive(_ p: Packet, _ r: Path) {
    guard r === active || r === candidate else { return }
    if p.kind == "mismatch" {
      fail(r, "モデルが一致しません")
      return
    }
    guard p.id == r.id else { return }
    if p.kind == "pong", r === active {
      report(p, r)
      return
    }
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
      r.ack = true
      return
    }
    if p.kind == "error" {
      fail(r, "iPhoneの映像変換に失敗しました")
      return
    }
    guard p.kind == "frame", p.seq > r.sequence, !paused || r === candidate else { return }
    r.lastFrame = now()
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
        r.since = now()
        r.lastCommit = 0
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
