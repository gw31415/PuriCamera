import Foundation
import IOKit
import Network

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
  func configure(_ route: Route, phone: Bool) {
    policy = route
    desiredPhone = phone
    UserDefaults.standard.set(route.rawValue, forKey: "route")
    UserDefaults.standard.set(phone, forKey: "phoneRender")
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
    camera.demandChanged = { [weak self] in self?.syncDemand() }
    camera.received = { [weak self] in self?.received() }
    let p = NWParameters.tcp
    p.includePeerToPeer = true
    p.requiredInterfaceType = .wifi
    let browser = NWBrowser(for: .bonjour(type: service, domain: nil), using: p)
    discovery = browser
    browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
      guard let self, let browser, self.discovery === browser else { return }
      let endpoints = Set(results.map { $0.endpoint }.filter { !Enrollment.pairing($0) })
      guard endpoints != self.nearby else { return }
      if !endpoints.subtracting(self.nearby).isEmpty { self.failedUSB.removeAll() }
      self.nearby = endpoints
      self.attempted.formIntersection(endpoints)
      self.reconcile()
    }
    browser.start(queue: work)
  }
  func disable() {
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
      if let a = active, a.sentPolicy != policy {
        a.sentPolicy = policy
        a.link?.send(Packet(kind: "policy", id: a.id, policy: policy))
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
    prepare(desired)
  }
}
