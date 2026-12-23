import Foundation
import IOKit
import IOKit.ps
import Network

// The peer-enabled browser can report the same Bonjour record before the
// LAN-only browser after an iPhone relaunch. Give LAN a bounded head start.
struct PeerWindow {
  private var deadline: Double?

  mutating func update(hasPeers: Bool, at time: Double) -> Double? {
    guard hasPeers else { deadline = nil; return nil }
    guard deadline == nil else { return nil }
    deadline = time + 0.4
    return 0.4
  }

  func waits(at time: Double, lanAvailable: Bool, lanFailed: Bool) -> Bool {
    !lanAvailable && !lanFailed && time < (deadline ?? 0)
  }
}

enum Cable {
  static func phones() -> [String] {
    var iterator: io_iterator_t = 0
    guard
      IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS
    else { return [] }
    defer { IOObjectRelease(iterator) }
    var devices = [String]()
    while true {
      let item = IOIteratorNext(iterator)
      if item == 0 { break }
      defer { IOObjectRelease(item) }
      func property(_ name: String) -> String? {
        IORegistryEntryCreateCFProperty(item, name as CFString, kCFAllocatorDefault, 0)?
          .takeRetainedValue() as? String
      }
      if property("USB Product Name")?.contains("iPhone") == true,
        let raw = property("USB Serial Number")
      {
        let id = raw.count == 24 ? String(raw.prefix(8)) + "-" + String(raw.dropFirst(8)) : raw
        devices.append(id)
      }
    }
    return devices.sorted()
  }
}

private func drainUSB(_ iterator: io_iterator_t) {
  while true {
    let item = IOIteratorNext(iterator)
    if item == 0 { break }
    IOObjectRelease(item)
  }
}
final class CableEvents {
  let port = IONotificationPortCreate(kIOMainPortDefault)
  var iterators = [io_iterator_t]()
  weak var session: Session?
  init(_ session: Session) {
    self.session = session
    guard let port else { return }
    IONotificationPortSetDispatchQueue(port, work)
    for event in [kIOFirstMatchNotification, kIOTerminatedNotification] {
      var it: io_iterator_t = 0
      let result = IOServiceAddMatchingNotification(
        port, event, IOServiceMatching("IOUSBHostDevice"),
        { context, iterator in
          drainUSB(iterator)
          guard let context else { return }
          let source = Unmanaged<CableEvents>.fromOpaque(context).takeUnretainedValue()
          source.session?.usbChanged()
        }, Unmanaged.passUnretained(self).toOpaque(), &it)
      if result == KERN_SUCCESS {
        iterators.append(it)
        drainUSB(it)
      }
    }
  }
  deinit {
    if let port { IONotificationPortDestroy(port) }
    for it in iterators { IOObjectRelease(it) }
  }
}
extension Session {
  // A new advertisement can arrive before the previous TCP session reports EOF.
  // Check that session once, without disconnecting it just because another phone appeared.
  private func phoneAnnounced() {
    if candidate == nil && active == nil { failedUSB.removeAll() }
    candidate?.newPhoneAnnouncement = true
    guard let path = active, path.connectionCheck == nil else { return }
    let check = UUID()
    path.newPhoneAnnouncement = true
    path.connectionCheck = check
    path.link?.send(Packet(kind: "ping", id: path.id))
    work.asyncAfter(deadline: .now() + 5) { [weak self, weak path] in
      guard let self, let path, self.active === path, path.connectionCheck == check else { return }
      self.fail(path, "iPhoneからの応答がありません")
    }
  }

  func configure(_ route: Route, phone: Bool?) {
    policy = route
    automaticRender = phone == nil
    selector = RenderSelector()
    // Idle streams have no frame telemetry. Apply the wireless default when
    // entering Auto instead of carrying over a manual iPhone selection.
    let preferLocal = paused && active?.mode.usb == false && macBattery() == nil
      && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
      && !macLoad.memoryBusy
    desiredPhone = phone ?? (preferLocal ? false : active?.mode.phone ?? false)
    UserDefaults.standard.set(automaticRender, forKey: "automaticRender")
    UserDefaults.standard.set(route.rawValue, forKey: "route")
    if let phone { UserDefaults.standard.set(phone, forKey: "phoneRender") }
    failedUSB.removeAll()
    attempted.removeAll()
    if let c = candidate {
      guard c.canDiscardCandidate else { return }
      candidate = nil
      c.close()
    }
    reconcile()
  }
  func usbChanged() {
    let devices = Cable.phones()
    guard devices != connected else { return }
    connected = devices
    failedUSB.removeAll()
    attempted.removeAll()
    reconcile()
  }
  func startAuto(_ key: String) {
    guard Data(base64Encoded: key)?.count == 16, discovery == nil else { return }
    code = key
    if cables == nil { cables = CableEvents(self) }
    connected = Cable.phones()
    browse(key, peers: false)
    schedulePeerSearch()
  }

  // Keep the infrastructure browser running. Continuous peer discovery can
  // interrupt LAN traffic periodically even with an established QUIC path.
  private func schedulePeerSearch() {
    guard let discovery, peerDiscovery == nil, policy != .wired else { return }
    work.asyncAfter(deadline: .now() + 1.5) { [weak self, weak discovery] in
      guard let self, let discovery, self.discovery === discovery,
        self.active == nil, self.candidate == nil, self.policy != .wired, self.peerDiscovery == nil else { return }
      self.browse(self.code, peers: true)
    }
  }

  private func browse(_ key: String, peers: Bool) {
    let p = NWParameters.tcp
    p.includePeerToPeer = peers
    p.requiredInterfaceType = .wifi
    let browser = NWBrowser(for: .bonjour(type: service, domain: nil), using: p)
    if peers { peerDiscovery = browser } else { discovery = browser }
    browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
      guard let self, let browser, (peers ? self.peerDiscovery : self.discovery) === browser else { return }
      let endpoints = Set(results.map { $0.endpoint }.filter {
        guard case .service(let name, _, _, _) = $0 else { return false }
        let parts = name.split(separator: "-")
        return parts.count == 3 && name == Pair.macService(key, nonce: String(parts[1]))
      }.map { WirelessEndpoint(service: $0, infrastructure: !peers) })
      if peers {
        self.peerEndpoints = endpoints
        if let delay = self.peerWindow.update(hasPeers: !endpoints.isEmpty, at: now()) {
          work.asyncAfter(deadline: .now() + delay) { [weak self, weak browser] in
            guard let self, let browser, self.peerDiscovery === browser else { return }
            self.reconcile()
          }
        }
      } else { self.lanEndpoints = endpoints }
      let available = self.lanEndpoints.union(self.peerEndpoints)
      guard available != self.nearby else { return }
      if !available.subtracting(self.nearby).isEmpty { self.phoneAnnounced() }
      self.nearby = available
      self.attempted.formIntersection(available)
      self.reconcile()
    }
    browser.start(queue: work)
  }
  private func stopPeerSearch() {
    peerDiscovery?.cancel()
    peerDiscovery = nil
    peerEndpoints.removeAll()
    peerWindow = PeerWindow()
    nearby = lanEndpoints
    attempted.formIntersection(nearby)
  }

  func disable() {
    stopPeerSearch()
    lanEndpoints.removeAll()
    discovery?.cancel()
    discovery = nil
    retryAvailable(false)
    nearby.removeAll()
    stop("停止中")
    code = ""
  }
  func reconcile() {
    guard discovery != nil else { return }
    // Reapplying the same preferences only helps if it clears a failed attempt.
    defer {
      if policy == .wired || active?.mode.usb == true || active?.infrastructure == true {
        stopPeerSearch()
      } else if active == nil && candidate == nil {
        // Even a visible LAN service may be unreachable on an isolated WLAN.
        if !lanEndpoints.isEmpty, lanEndpoints.isSubset(of: attempted), peerDiscovery == nil {
          browse(code, peers: true)
        } else {
          schedulePeerSearch()
        }
      }
      let usbRetry = policy != .wireless && !failedUSB.isDisjoint(with: connected)
        && (active?.mode.usb != true || active?.mode.phone != desiredPhone)
      let wirelessRetry = policy != .wired && !attempted.isDisjoint(with: nearby)
        && (active == nil || active?.mode.phone != desiredPhone)
      retryAvailable(usbRetry || wirelessRetry)
    }
    let available = connected.filter { !failedUSB.contains($0) }
    let wired = policy.useUSB(present: !available.isEmpty, cooling: false)
    if let c = candidate {
      if c.mode.usb && !connected.contains(c.usbID) {
        fail(c, "USBでiPhoneを接続してください")
        return
      }
      if wired && !c.mode.usb && c.canDiscardCandidate {
        candidate = nil
        c.close()
      } else {
        return
      }
    }
    if let a = active, a.mode.usb, !connected.contains(a.usbID) {
      fail(a, "USBでiPhoneを接続してください")
      return
    }
    let desired = Mode(phone: desiredPhone, usb: wired)
    if active?.mode == desired {
      if let a = active, a.sentPolicy != policy || a.sentAutomatic != automaticRender {
        a.sentAutomatic = automaticRender
        a.sentPolicy = policy
        a.link?.send(Packet(kind: "policy", id: a.id, automaticRender: automaticRender, policy: policy))
      }
      syncDemand()
      return
    }
    if wired, let first = available.first {
      udid = first
    } else if policy == .wired || nearby.subtracting(attempted).isEmpty {
      let status = policy == .wired ? "USBでiPhoneを接続してください" : "iPhoneの接続を待っています"
      if active == nil || policy != .auto { stop(status) } else { update(status) }
      return
    }
    if !wired, active == nil, peerWindow.waits(at: now(),
      lanAvailable: !lanEndpoints.subtracting(attempted).isEmpty,
      lanFailed: !lanEndpoints.isDisjoint(with: attempted)) { return }
    prepare(desired)
  }
}

private func macBattery() -> Int? {
  guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
  else { return nil }
  for source in sources {
    guard let data = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
            as? [String: Any],
      data[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
      data[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
      let level = data[kIOPSCurrentCapacityKey] as? Int,
      let full = data[kIOPSMaxCapacityKey] as? Int, full > 0
    else { continue }
    return 100 * level / full
  }
  return nil
}

// Sample system CPU ticks, not clock(), which measures just this process.
final class MacLoad {
  private let pressure = DispatchSource.makeMemoryPressureSource(
    eventMask: [.normal, .warning, .critical], queue: work)
  private(set) var memoryBusy = false
  private var previous: [UInt32]?

  init() {
    pressure.setEventHandler { [weak self] in
      guard let self else { return }
      memoryBusy = !pressure.data.intersection([.warning, .critical]).isEmpty
    }
    pressure.activate()
  }

  deinit { pressure.cancel() }

  func cpuBusy() -> Bool {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return false }
    let ticks = info.cpu_ticks
    let current = [ticks.0, ticks.1, ticks.2, ticks.3]
    defer { previous = current }
    guard let previous else { return false }
    let delta = zip(current, previous).map { Double($0 &- $1) }
    let total = delta.reduce(0, +)
    // Reserve one logical processor's worth of headroom for the serial render queue.
    return total > 0 && delta[Int(CPU_STATE_IDLE)] * Double(ProcessInfo.processInfo.activeProcessorCount) < total
  }
}

struct RenderSelector {
  private var retryAfter = 0.0
  mutating func handoffFailed(at time: Double) { retryAfter = time + 30 }

  private var since: Double?
  private var last = 0.0
  private var cooldown = 0.0
  private var previous: Mode?
  // Don't move back just because the idle renderer no longer reports expensive frames.
  private var slowPhone: Bool?
  private var degradedSince: Double?
  private var avoidVideoUntil = 0.0

  mutating func shouldSwitch(at time: Double, mode: Mode, remote: RenderHealth, heat: Int,
                             gpu: Double, load: MacLoad, receivedFPS: Double) -> Bool {
    let process = ProcessInfo.processInfo
    let local = RenderHealth(battery: macBattery(), lowPower: process.isLowPowerModeEnabled,
                             renderMS: gpu)
    return evaluate(at: time, mode: mode, mac: local, phone: remote,
                    macHot: process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                    phoneHot: heat >= ProcessInfo.ThermalState.serious.rawValue,
                    cpuBusy: load.cpuBusy(), memoryBusy: load.memoryBusy, receivedFPS: receivedFPS)
  }

  mutating func evaluate(at time: Double, mode: Mode, mac: RenderHealth, phone: RenderHealth,
                         macHot: Bool = false, phoneHot: Bool = false,
                         cpuBusy: Bool = false, memoryBusy: Bool = false, receivedFPS: Double? = nil) -> Bool {
    guard time >= retryAfter else { return false }
    defer { last = time; previous = mode }
    if previous != mode || time - last > 3 { since = nil }
    if previous?.usb != mode.usb || time - last > 30 { slowPhone = nil }
    if previous?.usb != mode.usb || time - last > 30 { avoidVideoUntil = 0 }
    // Delivered frame rate includes encoding and transport, not just link capacity.
    if previous != mode || time - last > 3 || !mode.phone || (receivedFPS ?? 30) >= 20 {
      degradedSince = nil
    }
    if mode.phone, let receivedFPS, receivedFPS < 20 {
      degradedSince = degradedSince ?? time
    }
    if macHot || phoneHot {
      since = nil
      guard macHot != phoneHot, mode.phone == phoneHot else { return false }
      cooldown = time + 30
      return true
    }

    if let degradedSince, time - degradedSince >= 5, time >= cooldown {
      self.degradedSince = nil
      since = nil
      avoidVideoUntil = time + 60
      cooldown = time + 30
      return true
    }
    if !mode.phone && time < avoidVideoUntil {
      since = nil
      return false
    }

    let overBudget = (mode.phone ? phone : mac).renderMS > 1000.0 / 30
    let target: Bool
    // macOS can keep Low Power Mode enabled on AC. In that case use actual
    // thermal and workload signals to decide whether to offload.
    let protectMac = mac.battery != nil && mac.conserving
    if protectMac != phone.conserving {
      target = protectMac
    } else if (cpuBusy || memoryBusy) && !phone.conserving && !(mode.phone && overBudget) {
      target = true
    } else if overBudget {
      target = !mode.phone
    } else if let slowPhone {
      target = !slowPhone
    } else if !mode.usb {
      // Only the phone renderer needs to stream H.264 over Wi-Fi.
      target = false
    } else if (mac.battery == nil) != (phone.battery == nil) {
      target = phone.battery == nil
    } else {
      target = mode.phone
    }

    guard time >= cooldown, target != mode.phone else {
      since = nil
      return false
    }
    guard let start = since else {
      since = time
      return false
    }
    guard time - start >= 5 else { return false }
    if overBudget { slowPhone = mode.phone }
    since = nil
    cooldown = time + 30
    return true
  }
}
