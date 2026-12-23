import Foundation

struct Failure: Error { init(_ message: String) {} }
var p = Packet(
  kind: "frame", id: UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!, hash: "model",
  seq: 127, values: [-3.5, 0.25], videoVersion: 2, videoSession: UUID(), usage: UUID(),
  visibility: 0.5)
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try MediaWire.encode(p).write(to: folder.appendingPathComponent("values"))
p.values = [-60, 1]
try MediaWire.encode(p).write(to: folder.appendingPathComponent("wide"))
p.values = []
p.hash = ""
p.image =
  AccessUnit(
    hevc: false, reference: 0, parts: [Data([103]), Data([104]), Data([0, 0, 0, 2, 101, 1])]
  ).bytes
try MediaWire.encode(p).write(to: folder.appendingPathComponent("video"))
let values = (0..<128).map { sin(Float($0)) * 30 }
for binary in [false, true] {
  for frame in [false, true] {
    let packet = Packet(
      kind: "frame", hash: frame ? "" : String(repeating: "a", count: 64), seq: 42,
      values: frame ? [] : values,
      image: frame ? Data((0..<33333).map { UInt8(truncatingIfNeeded: $0) }) : nil,
      videoVersion: binary ? 2 : nil)
    var us = [Double]()
    var size = 0
    for i in 0..<1100 {
      let t = DispatchTime.now().uptimeNanoseconds
      let bytes = try MediaWire.encode(packet)
      let result = try MediaWire.decode(bytes)
      let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e3
      precondition(result.image == packet.image && result.values.count == packet.values.count)
      if i >= 100 { us.append(elapsed) }
      size = bytes.count + 4
    }
    us.sort()
    print(
      binary ? "v2" : "v1", frame ? "video" : "values", size, "bytes p50/p95 us", us[499], us[949])
  }
}
