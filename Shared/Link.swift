import CryptoKit
import Foundation
import Network
import Security

let work = DispatchQueue(label: "dev.amas.PuriCamera.session", qos: .userInitiated)
let service = "_puricamera._tcp"
// Only elapsed time since this app started timing events may reach the peer.
#if os(iOS)
  let appTimeOrigin = ProcessInfo.processInfo.systemUptime
  func now() -> Double {
    let origin = appTimeOrigin
    return ProcessInfo.processInfo.systemUptime - origin
  }
#else
  func now() -> Double { ProcessInfo.processInfo.systemUptime }
#endif
let windowsService = "_puriwin._tcp"
enum Desktop: String, Codable, CaseIterable {
  case mac = "Mac", windows = "Windows"
  var account: String { self == .mac ? "peer" : "windows.peer.v1" }
  var discovery: String { self == .mac ? service : windowsService }
}
enum Pair {
  // Routing only. Each listener still requires its own TLS pre-shared key.
  static func streamPort(_ code: String) -> UInt16 {
    let tag = HMAC<SHA256>.authenticationCode(for: Data("PuriCamera.port.v1".utf8),
      using: SymmetricKey(data: Data(base64Encoded: code)!))
    return 20000 + tag.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian % 28000 }
  }
  static func macService(_ code: String, nonce: String) -> String {
    let tag = HMAC<SHA256>.authenticationCode(for: Data(("PuriCamera.mac.v1." + nonce).utf8),
      using: SymmetricKey(data: Data(base64Encoded: code)!))
    return "PuriPhone-" + nonce + "-" + tag.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  static func query(_ desktop: Desktop) -> [String: Any] { [
    kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: desktop.account,
    kSecAttrService as String: "dev.amas.PuriCamera.v1",
  ] }
  static func load(_ desktop: Desktop = .mac) -> String {
    var q = query(desktop)
    q[kSecReturnData as String] = true
    var obj: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &obj) == errSecSuccess, let data = obj as? Data
    else { return "" }
    return data.base64EncodedString()
  }
  static func generate() -> String {
    SymmetricKey(size: .bits128).withUnsafeBytes { Data($0).base64EncodedString() }
  }
  static func save(_ code: String, for desktop: Desktop = .mac) throws {
    guard let data = Data(base64Encoded: code), data.count == 16 else {
      throw Failure("iPhoneのペアリングコードを入力してください")
    }
    var q = query(desktop)
    q[kSecValueData as String] = data
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let result = SecItemAdd(q as CFDictionary, nil)
    if result == errSecDuplicateItem {
      guard
        SecItemUpdate(query(desktop) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == 0
      else { throw Failure("Keychain更新失敗") }
    } else if result != 0 {
      throw Failure("Keychain保存失敗")
    }
  }
  static func parameters(_ code: String, _ wireless: Bool) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    let key = Data(base64Encoded: code) ?? Data()
    precondition(key.count == 16)
    key.withUnsafeBytes { configurePeer(options, $0.bindMemory(to: UInt8.self).baseAddress!) }
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
    let p = NWParameters(tls: tls, tcp: tcp)
    p.includePeerToPeer = wireless
    p.prohibitedInterfaceTypes = [.cellular]
    return p
  }
}
struct Mode: Codable, Equatable {
  var phone = false, usb = false
}
struct RenderHealth: Codable {
  var battery: Int?
  var lowPower: Bool
  var renderMS: Double = 0

  var conserving: Bool { lowPower || (battery.map { $0 <= 20 } ?? false) }
}

struct VideoOptions: Codable, Equatable {
  var quality = 0
  var hevc = false
  var intra = false
  var bitrate: Int { [1: 3000000, 2: 5000000, 3: 2000000][quality] ?? 4000000 }
}
struct Packet: Codable {
  var kind: String
  var id = UUID()
  var mode = Mode()
  var hash = ""
  var seq: UInt64 = 0
  var values: [Float] = []
  var image: Data?
  var heat = 0
  var automaticRender: Bool?
  var health: RenderHealth?
  var policy: Route?
  var capabilities: Capabilities?
  var input: WireInput?
  var audioLease: Data?
  /// modelStart: the receiver's copy the sender means to replace, as an attached-file manifest.
  /// Empty or absent on a new install. Legacy peers cannot replace an existing copy.
  var replacing: String?
  var videoVersion: Int?
  var videoSession: UUID?
  var usage: UUID?
  var operation: UInt64?
  var visibility: Float?
  var previousProof: Data?
  var videoOptions: VideoOptions?
  var captured: Int64?
  var timings: [UInt32]?
  var arrival: Double?
  var datagram: Bool?
}
final class Link {
  let c: NWConnection
  var packet: ((Packet) -> Void)?
  var closed: ((String) -> Void)?
  var opened: (() -> Void)?
  /// Kinds that keep one packet in flight and only the newest one waiting, each on its own.
  private static let latestOnly: Set<String> = ["sample", "audioFeatures"]
  private var sending = Set<String>()
  private var newest = [String: Packet]()
  var busy = false, dead = false
  lazy var realtime = Realtime(self)
  var nativeAllowed = false
  var receivedBytes = 0
  var last = now()
  init(_ c: NWConnection) { self.c = c }
  func start() {
    c.stateUpdateHandler = { [weak self] state in
      guard let self, !self.dead else { return }
      switch state {
      case .ready:
        self.opened?()
        self.read(4, true)
      case .failed(let e): self.close(e.localizedDescription)
      case .cancelled: self.close("接続終了")
      default: break
      }
    }
    c.start(queue: work)
  }
  // Only bulk payloads may cross the auxiliary authenticated channel.
  private static let bulkKinds: Set<String> = ["modelData", "backgroundData", "studio", "modify", "asset"]
  private var bulk: Link?
  private(set) var bulkReady = false
  func dropBulk() { bulk?.close() }
  func bindBulk(_ channel: Link, id: UUID, server: Bool, started: Bool = false) {
    guard !dead, bulk == nil else { channel.close(); return }
    bulk = channel
    bulkReady = server
    channel.packet = { [weak self, weak channel] p in
      guard let self, let channel, self.bulk === channel else { return }
      if !self.bulkReady && p.kind == "bulkReady" && p.id == id {
        self.bulkReady = true
      } else if self.bulkReady && Self.bulkKinds.contains(p.kind) {
        self.packet?(p)
      } else { channel.close() }
    }
    channel.closed = { [weak self] _ in self?.bulk = nil; self?.bulkReady = false }
    if started { channel.read(4,true) }
    if server { channel.send(Packet(kind:"bulkReady",id:id)) }
    else if !started {
      channel.opened = { [weak channel] in channel?.send(Packet(kind:"bulk",id:id)) }
      channel.start()
    }
  }
  func close(_ reason: String = "切断") {
    guard !dead else { return }
    dead = true
    realtime.stop()
    bulk?.close()
    c.cancel()
    let f = closed
    closed = nil
    packet = nil
    opened = nil
    f?(reason)
  }
  func send(_ p: Packet, sent: (() -> Void)? = nil) {
    if bulkReady, let bulk, Self.bulkKinds.contains(p.kind) {
      bulk.send(p, sent: sent)
      return
    }
    if sending.contains(p.kind) {
      newest[p.kind] = p
      return
    }
    guard !dead, let bytes = try? MediaWire.encode(p), bytes.count <= 4_194_304 else { return }
    if sent == nil && realtime.send(p,bytes) { return }
    var n = UInt32(bytes.count).bigEndian
    let kind = p.kind
    let latest = Self.latestOnly.contains(kind)
    if latest { sending.insert(kind) }
    let frame = p.kind == "frame"
    if frame {
      guard !busy else { return }
      busy = true
    }
    c.send(
      content: withUnsafeBytes(of: &n) { Data($0) } + bytes,
      completion: .contentProcessed { [weak self] error in
        if frame { self?.busy = false }
        if latest, let self {
          self.sending.remove(kind)
          if error == nil, let next = self.newest.removeValue(forKey: kind) { self.send(next) }
        }
        if let error { self?.close(error.localizedDescription) } else { sent?() }
      })
  }
  private func read(_ size: Int, _ header: Bool) {
    c.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, error in
      guard let self, !self.dead else { return }
      guard error == nil, let data, data.count == size else {
        self.close()
        return
      }
      if header {
        let n = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (1...4_194_304).contains(n) else {
          self.close()
          return
        }
        self.read(n, false)
      } else {
        guard let p = try? MediaWire.decode(data) else {
          self.close()
          return
        }
        self.last = now()
        self.receivedBytes = size + 4
        if p.kind == "mediaAck" || p.kind == "mediaOK" { self.realtime.feedback(p) }
        else { self.packet?(p) }
        if !self.dead { self.read(4, true) }
      }
    }
  }
}

// Windows v1 has its own packet allowlist. Never route these packets to Studio.
struct VideoSession {
  private(set) var session: UUID?
  private(set) var routes = [UUID: UUID]()
  private var lastCommit: (UInt64, UUID)?
  mutating func join(_ link: UUID, _ p: Packet) -> UUID? {
    guard p.kind == "videoHello", p.videoVersion == 1,
      routes.count < 2, routes[link] == nil, !routes.values.contains(p.id),
      p.videoSession == session else { return nil }
    let token = session ?? UUID()
    session = token
    routes[link] = p.id
    return token
  }
  func matches(_ link: UUID, _ p: Packet) -> Bool {
    routes[link] == p.id && session == p.videoSession
  }
  mutating func commit(_ link: UUID, _ p: Packet) -> Bool {
    guard matches(link, p), let n = p.operation, n > 0 else { return false }
    if let (last, previous) = lastCommit, n <= last { return n == last && previous == link }
    lastCommit = (n, link)
    return true
  }
  mutating func leave(_ link: UUID) {
    routes.removeValue(forKey: link)
    if routes.isEmpty { self = VideoSession() }
  }
}
