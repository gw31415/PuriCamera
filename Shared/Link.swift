import CryptoKit
import Foundation
import Network
import Security

let work = DispatchQueue(label: "dev.amas.PuriCamera.session", qos: .userInitiated)
let port: NWEndpoint.Port = 49722
let service = "_puricamera._tcp"
func now() -> Double { ProcessInfo.processInfo.systemUptime }
enum Pair {
  static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "peer",
    kSecAttrService as String: "dev.amas.PuriCamera.v1",
  ]
  static func load() -> String {
    var q = query
    q[kSecReturnData as String] = true
    var obj: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &obj) == errSecSuccess, let data = obj as? Data
    else { return "" }
    return data.base64EncodedString()
  }
  static func generate() -> String {
    SymmetricKey(size: .bits128).withUnsafeBytes { Data($0).base64EncodedString() }
  }
  static func save(_ code: String) throws {
    guard let data = Data(base64Encoded: code), data.count == 16 else {
      throw Failure("iPhoneのペアリングコードを入力してください")
    }
    var q = query
    q[kSecValueData as String] = data
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let result = SecItemAdd(q as CFDictionary, nil)
    if result == errSecDuplicateItem {
      guard
        SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == 0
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
struct Packet: Codable {
  var kind: String
  var id = UUID()
  var mode = Mode()
  var hash = ""
  var seq: UInt64 = 0
  var values: [Float] = []
  var image: Data?
  var heat = 0
  var policy: Route?
}
final class Link {
  let c: NWConnection
  var packet: ((Packet) -> Void)?
  var closed: ((String) -> Void)?
  var opened: (() -> Void)?
  private var sendingSample = false
  private var newestSample: Packet?
  var busy = false, dead = false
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
  func close(_ reason: String = "切断") {
    guard !dead else { return }
    dead = true
    c.cancel()
    let f = closed
    closed = nil
    packet = nil
    opened = nil
    f?(reason)
  }
  func send(_ p: Packet, sent: (() -> Void)? = nil) {
    if p.kind == "sample" && sendingSample {
      newestSample = p
      return
    }
    guard !dead, let bytes = try? JSONEncoder().encode(p), bytes.count <= 4_194_304 else { return }
    var n = UInt32(bytes.count).bigEndian
    let sample = p.kind == "sample"
    if sample { sendingSample = true }
    let frame = p.kind == "frame"
    if frame {
      guard !busy else { return }
      busy = true
    }
    c.send(
      content: withUnsafeBytes(of: &n) { Data($0) } + bytes,
      completion: .contentProcessed { [weak self] error in
        if frame { self?.busy = false }
        if sample, let self {
          self.sendingSample = false
          if let next = self.newestSample, error == nil {
            self.newestSample = nil
            self.send(next)
          }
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
        guard let p = try? JSONDecoder().decode(Packet.self, from: data) else {
          self.close()
          return
        }
        self.last = now()
        self.packet?(p)
        if !self.dead { self.read(4, true) }
      }
    }
  }
}
