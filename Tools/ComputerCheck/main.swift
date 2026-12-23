// The real phone admission gate and TLS links, with a synthetic media handler.
// No saved pairing, camera, or microphone is needed.
import Foundation
import Network

struct Failure: Error { init(_ message: String) {} }
final class Tracker {
  var links = [Link]()
  func status(_ text: String) {}
  func resetOwner() { precondition(links.allSatisfy(\.dead)); links.removeAll() }
  func accept(_ link: Link, desktop: Desktop) {
    links.append(link)
    link.packet = { [weak link] p in
      if p.kind == "prepare" { link?.send(Packet(kind: "frame", id: p.id)) }
    }
  }
}

func wait(_ label: String, _ predicate: () -> Bool) {
  let limit = Date().addingTimeInterval(15)
  while !work.sync(execute: predicate) {
    precondition(Date() < limit, label)
    Thread.sleep(forTimeInterval: 0.02)
  }
}
let mac = Computer(desktop: .mac, code: "AAAAAAAAAAAAAAAAAAAAAA==")
let second = Computer(desktop: .mac, code: "AQEBAQEBAQEBAQEBAQEBAQ==")
let windows = Computer(desktop: .windows, code: "AgICAgICAgICAgICAgICAg==")
precondition(Pair.streamPort(mac.code) == 40130)
let a = ComputerOffer(computer: mac.id, usb: false, camera: false)
let b = ComputerOffer(computer: second.id, usb: true, camera: false)
let c = ComputerOffer(computer: windows.id, usb: false, camera: true)
for offers in [[a,b,c],[c,b,a],[b,a,c]] {
  precondition(ComputerOffer.choose(offers, pinned: nil, streaming: mac.id, last: nil) == mac.id)
  precondition(ComputerOffer.choose(offers, pinned: nil, streaming: nil, last: second.id) == windows.id)
  precondition(ComputerOffer.choose(offers, pinned: second.id, streaming: mac.id, last: nil) == second.id)
}
precondition(ComputerOffer.choose([a,b], pinned: nil, streaming: nil, last: mac.id) == second.id)
precondition(ComputerOffer.choose([a,b], pinned: windows.id, streaming: nil, last: mac.id) == nil)
precondition(ComputerOffer.choose([a,ComputerOffer(computer: second.id, usb: false, camera: false)],
  pinned: nil, streaming: nil, last: second.id) == second.id)
var list = Computers()
for pc in [mac,second,windows] { try list.add(pc) }
precondition((try? list.add(mac)) == nil)
var repaired = list
repaired.pinned = mac.id
repaired.entries[0].name = "Studio Mac"
let replacement = Computer(desktop: .mac, code: "AwMDAwMDAwMDAwMDAwMDAw==")
let proof = Introduction.replacementProof(old: mac.code, new: replacement.code)
try repaired.add(replacement, proof: proof)
precondition(repaired.entries.count == 3 && repaired.pinned == mac.id)
precondition(repaired.entries.first?.name == "Studio Mac" && repaired.entries.first?.code == replacement.code)
precondition(!repaired.entries.contains { $0.code == mac.code })
var updatedPC = Computer(desktop: .windows, code: "BAQEBAQEBAQEBAQEBAQEBA==")
updatedPC.windowsRendering = true
try repaired.add(updatedPC, proof: Introduction.replacementProof(old: windows.code, new: updatedPC.code))
precondition(repaired.entries[2].id == windows.id && repaired.entries[2].windowsRendering == true)
precondition(list.entries[2].windowsRendering == nil)
let snapshot = try JSONEncoder().encode(list)
list = try JSONDecoder().decode(Computers.self, from: snapshot)
precondition(list.entries.count == 3)
let tracker = Tracker(), hub = ComputerHub()
work.sync {
  hub.tracker = tracker
  hub.update(list)
}
final class Client {
  let link: Link
  let id = UUID()
  var selected = false, standby = false, frame = false
  init(_ pc: Computer, usb: Bool, camera: Bool) {
    let params = Pair.parameters(pc.code, false)
    params.requiredInterfaceType = .loopback
    link = Link(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Pair.streamPort(pc.code))!, using: params))
    link.opened = { [weak self] in self?.offer(usb, camera) }
    link.packet = { [weak self] p in
      guard let self else { return }
      if p.kind == "selected" { self.selected = true }
      if p.kind == "standby" { self.standby = true }
      if p.kind == "frame" { self.frame = true }
    }
    link.start()
  }
  func offer(_ usb: Bool, _ camera: Bool) {
    link.send(Packet(kind: "offer", id: id, mode: Mode(usb: usb), seq: camera ? 0 : 1))
  }
}
let one = work.sync { Client(mac, usb: false, camera: true) }
wait("first Mac selected") { one.selected }
let two = work.sync { Client(second, usb: true, camera: true) }
let three = work.sync { Client(windows, usb: false, camera: true) }
wait("authenticated wait") { two.standby && three.standby }
work.sync { one.offer(false, false) }
wait("USB takes over after idle") { two.selected && one.link.dead }
work.sync {
  precondition(!three.selected && tracker.links.count == 1)
  two.link.send(Packet(kind: "prepare", id: two.id))
  three.link.send(Packet(kind: "prepare", id: three.id))
}
wait("unselected prepare refused") { two.frame && three.link.dead }
work.sync {
  precondition(!three.frame)
  list.pinned = windows.id
  hub.update(list)
}
wait("manual pin disconnects active peer") { two.link.dead && hub.selected == nil }
let four = work.sync { Client(windows, usb: false, camera: false) }
wait("pinned Windows selected") { four.selected }
work.sync {
  precondition(tracker.links.last?.nativeAllowed == false)
  list.entries[2].windowsRendering = true
  hub.update(list)
}
wait("grant renews route") { four.link.dead }
let five = work.sync { Client(windows,usb:false,camera:true) }
wait("permission enabled") { five.selected && tracker.links.last?.nativeAllowed == true }
work.sync {
  list.entries[2].windowsRendering = false
  hub.update(list)
}
wait("revocation closes stream") { five.link.dead }
let six = work.sync { Client(windows,usb:false,camera:true) }
wait("permission disabled") { six.selected && tracker.links.last?.nativeAllowed == false }
work.sync {
  list.remove(windows.id)
  precondition(list.pinned == nil && list.entries.count == 2)
  hub.update(list)
}
wait("removed Windows disconnected") { six.link.dead && hub.selected == nil }
work.sync { hub.stop() }
print("Multi-PC TLS admission, priorities, failover, manual pin, deletion and isolation passed")
