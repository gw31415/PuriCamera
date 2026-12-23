import CoreVideo
import Network
import SwiftUI
import os

// One bounded playout queue per stream. Schedule only while packets are pending.
private final class Playout {
  private var pending = [(Double, Packet)]()
  private var next = 0.0
  private var wake: DispatchWorkItem?
  private var last = 0.0
  private var jitter = 0.0
  func reset() {
    wake?.cancel()
    wake = nil
    pending.removeAll()
    next = 0
    last = 0
    jitter = 0
  }
  func enqueue(_ packet: Packet, output: @escaping (Packet) -> Void) {
    let t = now()
    if t - last > 0.20 { reset() }
    if last > 0 {
      jitter = 0.85 * jitter + 0.15 * min(0.08, abs(t - last - 1.0 / 30))
    }
    last = t
    if next == 0 { next = t + 0.025 }
    pending.append((t, packet))
    if pending.count > 4 { pending.removeFirst() }
    if wake == nil { schedule(output) }
  }
  private func schedule(_ output: @escaping (Packet) -> Void) {
    let task = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.wake = nil
      let time = now()
      self.pending.removeAll { time - $0.0 > 0.115 }
      guard !self.pending.isEmpty else {
        self.next = 0
        return
      }
      let (arrival, p) = self.pending.removeFirst()
      let target = min(0.064, 0.018 + 2 * self.jitter)
      let correction = max(-0.006, min(0.004, (target - (time - arrival)) * 0.12))
      self.next = time + 1.0 / 30 + correction
      if !self.pending.isEmpty { self.schedule(output) }
      output(p)
    }
    wake = task
    work.asyncAfter(deadline: .now() + max(0, next - now()), execute: task)
  }
}
final class Path {
  fileprivate let frames = Playout(), samples = Playout()
  var info: Packet?
  var capabilities: Capabilities?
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
  var retryAvailable: (Bool) -> Void = { _ in }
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
    Studio.shared.attach(nil)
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
  func prepare(_ m: Mode) {
    guard candidate == nil, active?.mode != m else { return }

    let r = Path(m)
    r.usbID = udid
    if !m.usb { r.endpoint = nearby.subtracting(attempted).first }
    candidate = r
    update("準備中　" + m.label)
    do {

      guard let f = Studio.shared.file else { throw Failure("モデルがありません") }
      if avatar?.fingerprint != f.id { avatar = try Avatar(f) }
      try camera.start()
      r.usbID = udid
      work.asyncAfter(deadline: .now() + (m.usb ? 3 : 5)) { [weak self, weak r] in
        guard let self, let r, self.candidate === r else { return }
        self.fail(r, "接続の切り替えが時間内に完了しませんでした")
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
            self.fail(r, "USBでの転送を開始できませんでした")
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
          image: Data(Studio.shared.files.map(\.id).joined(separator: ",").utf8),
          policy: self.policy, capabilities: .local))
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
        sendCommit(r)
      }
      return
    }
    guard let a = active else { return }
    let idle = camera.idle
    guard paused != idle else { return }
    a.frames.reset()
    a.latest = nil
    paused = idle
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
    } else if active != nil && !paused {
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
    Studio.shared.attach(
      { [weak r] packet in r?.link?.send(packet) }, session: r.id, peer: r.capabilities)
    if let info = r.info { Studio.shared.receive(info) }
    paused = r.idleStart
    attempted.removeAll()
    candidate = nil
    lastSequence = r.sequence
    r.waiting = nil
    old?.close()
    if !paused { armStall() }
    reconcile()
    update(paused ? "通話・配信アプリでカメラに「PuriCamera」を選んでください" : "配信中")
  }
  func receive(_ p: Packet, _ r: Path) {
    guard r === active || r === candidate else { return }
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
      r.samples.enqueue(p) { [weak self, weak r] packet in
        guard let self, let r, r === self.active else { return }
        Studio.shared.receive(packet)
      }
      return
    }
    if p.kind.hasPrefix("model") || ["studio", "rejected", "centerStatus"].contains(p.kind) {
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
    if r === candidate {
      draw(p, r)
      return
    }
    r.frames.enqueue(p) { [weak self, weak r] packet in
      guard let self, let r, r === self.active else { return }
      self.draw(packet, r)
    }
  }
  private func draw(_ p: Packet, _ r: Path) {
    guard p.seq > r.sequence, !paused || r === candidate, candidate?.waiting == nil else { return }
    if r.drawing {
      r.latest = p
      return
    }
    let source = p.hash.isEmpty ? Studio.shared.file : Studio.shared.files.first { $0.id == p.hash }
    r.drawing = true
    r.gpu.async { [weak self] in
      let image: CVPixelBuffer?
      if r.mode.phone {
        image = p.image.flatMap(r.codec.decode)
      } else {
        if let source, r.renderer?.avatar.fingerprint != source.id {
          r.renderer = try? Renderer(Avatar(source))
        }
        image = source == nil ? nil : r.renderer?.draw(p.values)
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
          self.draw(next, r)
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
  @Published var destination: Page? = .settings
  @Published var extensionReady = false
  func checkExtension() {
    work.async {
      let probe = CameraOut()
      let ready = probe.available
      DispatchQueue.main.async { self.extensionReady = ready }
    }
  }
  @Published var route =
    Route(rawValue: UserDefaults.standard.string(forKey: "route") ?? "") ?? .auto
  @Published var phone = UserDefaults.standard.bool(forKey: "phoneRender")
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
  @ObservedObject var state = HostState.shared
  var body: some Scene {
    MenuBarExtra("PuriCamera", systemImage: state.current == nil ? "video" : "video.fill") {
      QuickMenu(state: state)
    }.menuBarExtraStyle(.window)
    Window("PuriCamera", id: "studio") {
      Workspace(state: state).frame(minWidth: 650, minHeight: 470)
    }.defaultSize(width: 880, height: 620)
  }
}
struct QuickMenu: View {
  @ObservedObject var state: HostState
  @ObservedObject var studio = Studio.shared
  @Environment(\.openWindow) var openWindow
  func open(_ p: Page) {
    state.destination = p
    openWindow(id: "studio")
    NSApp.activate(ignoringOtherApps: true)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label("PuriCamera", systemImage: "faceid").font(.title2.bold())
        Spacer()
        Button {
          open(.settings)
        } label: {
          Image(systemName: "gearshape")
        }.buttonStyle(.plain).help("設定")
      }
      InlineModel(compact: true).frame(height: 148)
        .frame(maxWidth: .infinity, alignment: .leading).padding(14).background(
          LinearGradient(
            colors: [.cyan.opacity(0.16), .indigo.opacity(0.15), .pink.opacity(0.12)],
            startPoint: .topLeading, endPoint: .bottomTrailing),
          in: RoundedRectangle(cornerRadius: 16))
      HStack {
        Circle().fill(state.current == nil ? Color.secondary : .green).frame(width: 8, height: 8)
        Text(state.message).font(
          .callout.weight(.medium)
        ).fixedSize(
          horizontal: false, vertical: true)
        Spacer()
        if let m = state.current { Text(m.label).font(.caption).foregroundStyle(.secondary) }
      }
      if state.code.isEmpty || state.registering {
        Button("ペアリングを開く", systemImage: "link") { open(.pair) }.buttonStyle(.borderedProminent)
      } else {
        Button {
          studio.recenter()
        } label: {
          Label(studio.centerLabel, systemImage: "faceid").frame(maxWidth: .infinity)
        }.controlSize(.large).disabled(!studio.connected || studio.centerBusy)
        Divider()
        RoutePicker(
          route: Binding(get: { state.route }, set: { state.change($0, state.phone) }),
          phone: Binding(get: { state.phone }, set: { state.change(state.route, $0) }))
        HStack {
          if state.enabled {
            if state.canRetry && !state.busy {
              Button {
                state.change(state.route, state.phone)
              } label: {
                Label("接続を再試行", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
              }
            }
            Button(role: .destructive) {
              state.stop()
            } label: {
              Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
          } else {
            Button("自動接続を再開", systemImage: "power") { state.start() }
          }
        }.controlSize(.large)
      }
      Divider()
      HStack {
        if state.extensionReady {
          Label("カメラ拡張は有効です", systemImage: "checkmark.circle").foregroundStyle(.green)
        } else {
          Button("カメラ拡張を設定", systemImage: "puzzlepiece.extension") { open(.settings) }
            .foregroundStyle(Color.accentColor)
        }
        Spacer()
        Button("終了", systemImage: "power") {
          work.sync { state.engine.disable() }
          NSApp.terminate(nil)
        }
      }.buttonStyle(.plain).font(.callout)
    }.padding(18).frame(width: 364).onAppear { state.checkExtension() }
  }
}
struct Workspace: View {
  @ObservedObject var state: HostState
  @ObservedObject var studio = Studio.shared
  @Environment(\.scenePhase) var phase
  var body: some View {
    NavigationSplitView {
      List(Page.allCases, selection: $state.destination) { p in
        Label(p.rawValue, systemImage: p.icon).tag(p)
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
                if !state.extensionReady { Button("カメラ拡張を有効化") { state.activation.install() } }
                Button("システム設定を開く") {
                  if let url = URL(
                    string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
                  {
                    NSWorkspace.shared.open(url)
                  }
                }
              }
              Section("接続状況") {
                Text(state.message)
                if !state.stats.isEmpty { Text(state.stats).monospacedDigit() }
              }
            }.formStyle(.grouped).onAppear { state.checkExtension() }
          case .pair:
            VStack(spacing: 20) {
              Image(systemName: "macbook.and.iphone").font(.system(size: 52)).foregroundStyle(.blue)
              Text("iPhoneとペアリング").font(.title.bold())
              PairControls(flow: state.flow, saved: state.code, forget: state.forget)
            }.padding(30)
          default: CommonPage(page: p)
          }
        }.navigationTitle(p.rawValue)
      }.id(p)
    }.modifier(StudioAlert()).onChange(of: phase) { _, v in
      if v == .active { state.checkExtension() }
    }
  }
}
