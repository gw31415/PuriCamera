import Foundation

// Network byte order. The TLS record stream retains its outer UInt32 length.
// Parameters are complete snapshots. Video references live inside AccessUnit.
enum MediaWire {
  static let magic: UInt32 = 0x5055_5232  // PUR2
  static func encode(_ p: Packet) throws -> Data {
    if p.kind == "frame", p.videoVersion == 2, let session = p.videoSession, let usage = p.usage {
      var frame = p
      frame.videoSession = nil
      frame.usage = nil
      return Data(("PURW" + session.uuidString + usage.uuidString).utf8) + (try encode(frame))
    }
    guard p.kind == "frame", p.videoVersion == 2, p.videoSession == nil,
      p.usage == nil, p.capabilities == nil
    else { return try JSONEncoder().encode(p) }
    let hash = Data(p.hash.utf8)
    let lease = p.audioLease ?? Data()
    guard hash.count <= 1024, lease.count <= 65535, p.values.count <= 65535,
      p.values.allSatisfy({ $0.isFinite })
    else { throw Failure("不正なフレーム") }
    let half = p.values.allSatisfy { abs($0) < 31.999 }
    let timings = p.timings?.count == 4 ? p.timings : nil
    let extra = timings == nil ? 0 : 16
    var d = Data(capacity: 60 + extra + hash.count + lease.count + (p.image?.count ?? p.values.count * 4))
    func put<T: FixedWidthInteger>(_ n: T) {
      withUnsafeBytes(of: n.bigEndian) { d.append(contentsOf: $0) }
    }
    put(magic)
    withUnsafeBytes(of: p.id.uuid) { d.append(contentsOf: $0) }
    put(p.seq)
    put(UInt16(hash.count))
    put(UInt16(lease.count))
    put(UInt16(p.values.count))
    put(UInt8(clamping: p.heat))
    put(UInt8(half ? 1 : 0))
    put((p.visibility ?? 1).bitPattern)
    put(UInt8(clamping: p.health?.battery ?? 255))
    put(UInt8(p.health.map { $0.lowPower ? 1 : 0 } ?? 255))
    put(UInt16(extra))
    put((p.health?.renderMS ?? 0).bitPattern)
    put(p.captured ?? -1)
    if let timings { for us in timings { put(us) } }
    d.append(hash)
    d.append(lease)
    let offset = d.count
    d.count += p.values.count * (half ? 2 : 4)
    d.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
      for i in p.values.indices {
        let v = p.values[i]
        if half {
          out.storeBytes(
            of: Int16((v * 1024).rounded()).bigEndian, toByteOffset: offset + i * 2, as: Int16.self)
        } else {
          out.storeBytes(of: v.bitPattern.bigEndian, toByteOffset: offset + i * 4, as: UInt32.self)
        }
      }
    }
    if let image = p.image { d.append(image) }
    return d
  }

  static func decode(_ d: Data) throws -> Packet {
    guard d.first == 0x50 else { return try JSONDecoder().decode(Packet.self, from: d) }
    let bad = Failure("破損した映像パケット")
    guard d.count >= 60, d.count <= 4_194_304 else { throw bad }
    return try d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
      func read<T: FixedWidthInteger>(_ i: Int, _ type: T.Type) -> T {
        b.loadUnaligned(fromByteOffset: i, as: type).bigEndian
      }
      let hash = Int(read(28, UInt16.self))
      let lease = Int(read(30, UInt16.self))
      let count = Int(read(32, UInt16.self))
      let stride = b[35] == 1 ? 2 : 4
      let extra = Int(read(42, UInt16.self))
      guard extra == 0 || extra == 16 else { throw bad }
      let header = 60 + extra
      let start = header + hash + lease
      let end = start + count * stride
      let visibility = Float(bitPattern: read(36, UInt32.self))
      let ms = Double(bitPattern: read(44, UInt64.self))
      guard read(0, UInt32.self) == magic, b[35] <= 1, hash <= 1024, end <= b.count,
        ms.isFinite, (0...1).contains(visibility),
        let name = String(bytes: b[header..<(header + hash)], encoding: .utf8)
      else { throw bad }
      var p = Packet(
        kind: "frame", id: UUID(uuid: b.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)),
        hash: name, seq: read(20, UInt64.self), heat: Int(b[34]), videoVersion: 2)
      if extra == 16 { p.timings = (0..<4).map { read(60+$0*4, UInt32.self) } }
      let captured = read(52, Int64.self)
      if captured >= 0 { p.captured = captured }
      if visibility != 1 { p.visibility = visibility }
      if b[41] != 255 {
        p.health = RenderHealth(
          battery: b[40] == 255 ? nil : Int(b[40]), lowPower: b[41] == 1, renderMS: ms)
      }
      if lease > 0 { p.audioLease = Data(b[(header + hash)..<start]) }
      p.values.reserveCapacity(count)
      for i in 0..<count {
        let offset = start + i * stride
        let v =
          stride == 2
          ? Float(read(offset, Int16.self)) / 1024 : Float(bitPattern: read(offset, UInt32.self))
        guard v.isFinite else { throw bad }
        p.values.append(v)
      }
      if end < b.count { p.image = Data(b[end...]) }
      return p
    }
  }
}
