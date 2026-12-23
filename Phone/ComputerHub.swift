import CryptoKit
import Foundation
import Network
#if os(iOS)
import dnssd
#endif

// Owned by work. Only admitted links get a media handler. Waiting links can
// report demand, but cannot send commands to Tracker or subscribe to Studio.
final class ComputerHub {
  private final class Route {
    let computer: Computer
    let link: Link
    var offer: ComputerOffer?
    var request: UUID?
    var admitted = false
    init(_ computer: Computer, _ connection: NWConnection) {
      self.computer = computer
      link = Link(connection)
    }
  }
  private var listeners = [UUID: NWListener]()
  #if os(iOS)
  private var lanServices = [UUID: DNSServiceRef]()
  #endif
  private var routes = [UUID: Route]()
  private var permissions = Set<UUID>()
  private var keys = [UUID: String]()
  private var pinned: UUID?
  private var last = UserDefaults.standard.string(forKey: "lastComputer").flatMap(UUID.init)
  private(set) var selected: UUID?
  private var scheduled = false
  weak var tracker: Tracker?
  var changed: (UUID?, Set<UUID>, Set<UUID>) -> Void = { _, _, _ in }
  private var failures = Set<UUID>()
  var running: Bool { !listeners.isEmpty }

  func update(_ list: Computers) {
    pinned = list.pinned
    let grants = Set(list.entries.filter { $0.desktop == .windows && $0.windowsRendering == true }.map(\.id))
    let updated = Dictionary(uniqueKeysWithValues: list.entries.map { ($0.id, $0.code) })
    let ids = Set(updated.keys)
    failures.formIntersection(ids)
    for id in Array(listeners.keys) where updated[id] != keys[id] {
      clearLAN(id)
      listeners.removeValue(forKey: id)?.cancel()
    }
    for route in Array(routes.values) where permissions.contains(route.computer.id) != grants.contains(route.computer.id) {
      route.link.close()
    }
    permissions = grants
    keys = updated
    for route in Array(routes.values) where updated[route.computer.id] != route.computer.code {
      route.link.close()
    }
    for pc in list.entries where listeners[pc.id] == nil {
      do {
        let params = Pair.parameters(pc.code, pc.desktop == .mac)
        #if os(macOS)
        // The command-line integration test never exposes its fixture keys on LAN.
        params.requiredInterfaceType = .loopback
        #endif
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Pair.streamPort(pc.code))!)
        listeners[pc.id] = listener
        advertise(pc)
        listener.newConnectionHandler = { [weak self, weak listener] c in
          guard let self, let listener, self.listeners[pc.id] === listener else { c.cancel(); return }
          self.connect(c, pc)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
          guard let self, let listener, self.listeners[pc.id] === listener else { return }
          if case .failed = state {
            self.clearLAN(pc.id)
            self.listeners[pc.id] = nil
            self.failures.insert(pc.id)
            self.tracker?.status("PCの待ち受けを開始できません")
            self.notify()
          }
        }
        failures.remove(pc.id)
        listener.start(queue: work)
      } catch { failures.insert(pc.id) }
    }
    reconcile()
  }

  private func clearLAN(_ id: UUID) {
    #if os(iOS)
    if let ref = lanServices.removeValue(forKey: id) { DNSServiceRefDeallocate(ref) }
    #endif
  }

  // Keep the listener and TLS session alive. Once the Mac confirms a LAN
  // route, publish on infrastructure only until the last route disconnects.
  private func advertiseLAN(_ pc: Computer) {
    #if os(iOS)
    guard lanServices[pc.id] == nil, let listener = listeners[pc.id] else { return }
    let nonce = String(UUID().uuidString.prefix(16)).replacingOccurrences(of: "-", with: "")
    var ref: DNSServiceRef?
    guard DNSServiceRegister(&ref, 0, 0, Pair.macService(pc.code, nonce: nonce),
      service, "local.", nil, Pair.streamPort(pc.code).bigEndian, 0, nil, nil, nil) == 0,
      let ref else { return }
    lanServices[pc.id] = ref
    listener.service = nil
    #endif
  }

  private func advertise(_ pc: Computer) {
    clearLAN(pc.id)
    #if os(iOS)
    guard let listener = listeners[pc.id] else { return }
    if pc.desktop == .mac {
      let nonce = String(UUID().uuidString.prefix(16)).replacingOccurrences(of: "-", with: "")
      listener.service = NWListener.Service(name: Pair.macService(pc.code, nonce: nonce), type: service)
    } else {
      let nonce = UUID().uuidString
      let key = SymmetricKey(data: Data(base64Encoded: pc.code)!)
      let discovery = HMAC<SHA256>.authenticationCode(for: Data("PuriCamera.discovery.v1".utf8), using: key)
      let proof = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: SymmetricKey(data: discovery))
      listener.service = NWListener.Service(name: "PuriPhone-" + nonce, type: windowsService,
        txtRecord: NWTXTRecord(["proof": Data(proof).base64EncodedString()]))
    }
    #endif
  }

  private func connect(_ c: NWConnection, _ pc: Computer) {
    let pending = routes.values.filter { $0.computer.id == pc.id && $0.offer == nil }
    if pending.count >= 6 { pending.min { $0.link.last < $1.link.last }?.link.close() }
    let id = UUID(), route = Route(pc, c)
    routes[id] = route
    route.link.closed = { [weak self] _ in
      guard let self, let removed = self.routes.removeValue(forKey: id) else { return }
      if removed.offer != nil && !self.routes.values.contains(where: {
        $0.computer.id == removed.computer.id && $0.offer != nil
      }) { self.advertise(removed.computer) }
      self.schedule()
    }
    route.link.packet = { [weak self, weak route] p in
      guard let self, let route else { return }
      if p.kind == "bulk", route.request == nil,
        let owner = self.routes.values.first(where: {
          $0.admitted && $0.request == p.id && $0.computer.id == pc.id && ($0.offer?.usb == true || $0.link.nativeAllowed)
        }) {
        self.routes[id] = nil
        owner.link.bindBulk(route.link, id:p.id, server:true)
        return
      }
      guard p.kind == "offer", p.seq <= 1, route.request == nil || route.request == p.id else {
        route.link.close()
        return
      }
      let first = route.offer == nil
      if first && self.routes.values.filter({ $0.computer.id == pc.id && $0.offer != nil }).count >= 4 {
        route.link.close()
        return
      }
      if first, pc.desktop == .mac, !p.mode.usb, p.operation == 1 {
        self.advertiseLAN(pc)
      }
      let camera = p.seq == 0
      let changed = first || route.offer?.camera != camera
      route.request = p.id
      route.offer = ComputerOffer(computer: pc.id, usb: p.mode.usb, camera: camera)
      if !route.admitted {
        route.link.send(Packet(kind: "standby", id: p.id))
      } else if pc.desktop == .mac {
        route.link.send(Packet(kind: "alive", id: p.id))
      }
      if changed { self.schedule() }
    }
    route.link.start()
    watch(id)
  }

  private func watch(_ id: UUID) {
    work.asyncAfter(deadline: .now() + 5) { [weak self] in
      guard let self, let route = self.routes[id], !route.admitted || route.computer.desktop == .mac else { return }
      if route.offer == nil || now() - route.link.last >= 6 { route.link.close(); return }
      self.watch(id)
    }
  }

  func schedule() {
    guard !scheduled else { return }
    scheduled = true
    work.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
      self?.scheduled = false
      self?.reconcile()
    }
  }

  private func reconcile() {
    let offers = routes.values.compactMap(\.offer)
    let busy = routes.values.contains { $0.admitted && $0.offer?.camera == true }
    let winner = ComputerOffer.choose(offers, pinned: pinned, streaming: busy ? selected : nil, last: last)
    if selected != winner {
      selected = nil
      for r in Array(routes.values) where r.admitted { r.link.close() }
      tracker?.resetOwner()
      selected = winner
    }
    for r in Array(routes.values) where r.computer.id == winner && !r.admitted {
      guard let request = r.request, let tracker else { continue }
      r.admitted = true
      let offer = r.link.packet
      r.link.nativeAllowed = r.computer.desktop == .windows && permissions.contains(r.computer.id)
      tracker.accept(r.link, desktop: r.computer.desktop)
      let media = r.link.packet
      r.link.packet = { [weak self, weak r] p in
        guard let self, let r, self.selected == r.computer.id else { return }
        if p.kind == "offer" { offer?(p) } else { media?(p) }
      }
      r.link.send(Packet(kind: "selected", id: request, videoVersion: r.computer.desktop == .mac || r.link.nativeAllowed ? 2 : nil))
    }
    notify()
  }

  func remember() {
    guard let selected, selected != last else { return }
    last = selected
    UserDefaults.standard.set(selected.uuidString, forKey: "lastComputer")
  }
  private func notify() {
    changed(selected, Set(routes.values.compactMap { $0.offer?.computer }), failures)
  }
  func stop() {
    for id in Array(listeners.keys) { clearLAN(id) }
    listeners.values.forEach { $0.cancel() }
    listeners.removeAll()
    keys.removeAll()
    for route in Array(routes.values) { route.link.close() }
    selected = nil
    failures.removeAll()
    notify()
  }
}
