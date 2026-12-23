import Foundation

// Per admitted route. Never created until this specific PC has permission.
// Assets have no filenames. The receiver keeps a single in-memory model.
final class WindowsModel {
  let avatar: Avatar
  let background: CameraBackground?
  let fade = Studio.shared.current.tracking?.fadeExit != false
  private(set) var revision = UUID().uuidString
  var ready = false
  var offset = 0
  var bytes = Data()
  var failed = false
  init(_ avatar: Avatar, _ background: CameraBackground?) {
    self.avatar = avatar
    self.background = background
  }
  func prepare(_ done: @escaping () -> Void) {
    let file = avatar.file
    let image = background?.data ?? Data()
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var result = Data()
      func append(_ data: Data) throws {
        guard result.count + data.count + 4 <= 128 << 20 else { throw Failure("モデルが大きすぎます") }
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { result.append(contentsOf: $0) }
        result.append(data)
      }
      do {
        try append(file.moc)
        try append(image)
        for url in file.textures { try append(Data(contentsOf: url, options: .mappedIfSafe)) }
        work.async { [result] in
          guard let self else { return }
          self.bytes = result
          done()
        }
      } catch { work.async { self?.failed = true } }
    }
  }
  var deadline: Double?
  var done = false
  private var retries = 0
  func retry(_ link: Link, _ p:Packet) {
    link.dropBulk()
    deadline = nil
    guard retries < 2 else { bytes.removeAll(); failed = true; return }
    retries += 1
    offset = 0
    done = false
    revision = UUID().uuidString
    next(link,p)
  }
  func next(_ link: Link, _ p: Packet) {
    guard !failed, !link.dead, link.nativeAllowed, offset < bytes.count else { return }
    let chunk = bytes[offset..<min(offset + 49152, bytes.count)]
    var out = Packet(
      kind: "asset", id: p.id, hash: revision, seq: UInt64(offset),
      image: Data(chunk), heat: fade ? 1 : 0, videoSession: p.videoSession, usage: p.usage,
      operation: UInt64(bytes.count))
    offset += chunk.count
    done = offset == bytes.count
    deadline = now() + (done ? 10 : 3)
    out.videoVersion = 2
    link.send(out)
  }
}
