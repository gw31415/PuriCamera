import Foundation
import IOKit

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
extension Session {
  func configure(_ route: Route, phone: Bool) {
    policy = route
    desiredPhone = phone
    UserDefaults.standard.set(route.rawValue, forKey: "route")
    UserDefaults.standard.set(phone, forKey: "phoneRender")
    nextAttempt = 0
    cooldown = 0
    failures = 0
    if let c = candidate {
      if c.waiting != nil { return }
      candidate = nil
      c.close()
    }
    reconcile()
  }
  func startAuto(_ key: String) {
    guard Data(base64Encoded: key)?.count == 16 else { return }
    code = key
    if watchdog == nil {
      let monitor = DispatchSource.makeTimerSource(queue: work)
      watchdog = monitor
      monitor.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(50))
      monitor.setEventHandler { [weak self] in self?.reconcile() }
      monitor.resume()
    }
  }
  func disable() {
    watchdog?.cancel()
    watchdog = nil
    stop("停止中")
    code = ""
  }
  func reconcile() {
    guard watchdog != nil else { return }
    let t = now()
    let devices = Cable.phones()
    if devices != connected {
      connected = devices
      cooldown = 0
      nextAttempt = 0
      failures = 0
    }
    if let c = candidate {
      if c.mode.usb && !devices.contains(c.usbID) {
        fail(c, "USB接続待ち")
      } else if policy == .auto && !c.mode.usb && !devices.isEmpty && t >= cooldown
        && c.waiting == nil
      {
        candidate = nil
        c.close()
      } else {
        return
      }
    }
    if let a = active, let l = a.link, t - l.last > 4 { fail(a, "応答待ち") }
    if let a = active, a.mode.usb, !devices.contains(a.usbID) {
      fail(a, "USB接続待ち")
      nextAttempt = 0
    }
    let wired = policy.useUSB(present: !devices.isEmpty, cooling: t < cooldown)
    if policy == .wired && devices.isEmpty {
      if active != nil { stop("USB接続待ち") }
      if t >= nextAttempt {
        update("USB接続待ち")
        nextAttempt = t + 5
      }
      return
    }
    // Keep the old authenticated session until the new route is acknowledged.
    // A failed manual request must not silently continue on the wrong route.

    let desired = Mode(phone: desiredPhone, usb: wired)
    if active?.mode == desired {
      if active?.sentPolicy != policy {
        active?.sentPolicy = policy
        if let a = active { a.link?.send(Packet(kind: "policy", id: a.id, policy: policy)) }
        update(paused ? "カメラの使用待ち" : "配信中")
      }
      return
    }
    guard t >= nextAttempt else { return }
    if wired, !devices.isEmpty { udid = devices[usbIndex % devices.count] }
    prepare(desired)
  }
  func retry(_ path: Path) {
    failures = min(failures + 1, 4)
    let t = now()
    nextAttempt = t + min(4, Double(failures) * 0.65)
    if path.mode.usb {
      usbIndex &+= 1
      if policy == .auto {
        cooldown = t + 8
        nextAttempt = t
      }
    }
  }
}
