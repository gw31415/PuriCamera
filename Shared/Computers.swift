import Foundation
import Security

struct Computer: Codable, Identifiable, Equatable {
  let id: UUID
  let desktop: Desktop
  var code: String
  var name: String
  var windowsRendering: Bool?

  init(desktop: Desktop, code: String) {
    id = UUID()
    self.desktop = desktop
    self.code = code
    name = desktop.rawValue + " · " + Pair.label(code)
  }
}

// One Keychain item keeps the entire list atomic, including an empty list after
// the last removal. Never fall back to legacy keys after a read error.
struct Computers: Codable {
  var entries = [Computer]()
  var pinned: UUID?

  mutating func add(_ computer: Computer, proof: Data? = nil) throws {
    let match = entries.firstIndex {
      proof != nil && $0.desktop == computer.desktop
        && Introduction.replacementProof(old: $0.code, new: computer.code) == proof
    }
    guard !entries.indices.contains(where: {
      $0 != match && Pair.streamPort(entries[$0].code) == Pair.streamPort(computer.code)
    }) else { throw Failure("既存の接続先と重複しました。もう一度ペアリングしてください") }
    if let match {
      let old = entries[match]
      if old.name == old.desktop.rawValue + " · " + Pair.label(old.code) {
        entries[match].name = computer.name
      }
      entries[match].code = computer.code
      entries[match].windowsRendering = computer.windowsRendering
    } else {
      entries.append(computer)
    }
  }
  mutating func remove(_ id: UUID) {
    entries.removeAll { $0.id == id }
    if pinned == id { pinned = nil }
  }
  #if os(iOS)
  private static var query: [String: Any] {
    var q = Pair.query(.mac)
    q[kSecAttrAccount as String] = "phone.computers.v1"
    return q
  }
  private static func read(_ query: [String: Any]) throws -> Data? {
    var q = query
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes = result as? Data else {
      throw Failure("PCの登録を読み込めません。ロック解除後に再試行してください")
    }
    return bytes
  }
  static func load() throws -> Computers {
    if let bytes = try read(query) {
      let list = try JSONDecoder().decode(Self.self, from: bytes)
      guard list.entries.allSatisfy({ Data(base64Encoded: $0.code)?.count == 16 }),
        Set(list.entries.map(\.id)).count == list.entries.count else {
        throw Failure("PCの登録情報を確認できません")
      }
      return list
    }
    var list = Computers()
    for desktop in Desktop.allCases {
      if let data = try read(Pair.query(desktop)), data.count == 16 {
        try list.add(Computer(desktop: desktop, code: data.base64EncodedString()))
      }
    }
    try list.save()
    for desktop in Desktop.allCases { try? Pair.remove(desktop) }
    return list
  }
  func save() throws {
    let bytes = try JSONEncoder().encode(self)
    var q = Self.query
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    q[kSecValueData as String] = bytes
    var status = SecItemAdd(q as CFDictionary, nil)
    if status == errSecDuplicateItem {
      status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
    }
    guard status == errSecSuccess else { throw Failure("PCの登録を保存できません") }
  }
  #endif
}

struct ComputerOffer {
  let computer: UUID
  let usb: Bool
  var camera: Bool

  // A manual choice is exclusive even while offline. An active stream cannot
  // be preempted by another computer advertising a better transport.
  static func choose(_ offers: [ComputerOffer], pinned: UUID?, streaming: UUID?, last: UUID?) -> UUID? {
    if let pinned { return offers.contains { $0.computer == pinned } ? pinned : nil }
    if let streaming, offers.contains(where: { $0.computer == streaming }) { return streaming }
    func rank(_ offer: ComputerOffer) -> Int {
      (offer.camera ? 4 : 0) + (offer.usb ? 2 : 0) + (offer.computer == last ? 1 : 0)
    }
    return offers.max {
      let a = rank($0), b = rank($1)
      return a == b ? $0.computer.uuidString > $1.computer.uuidString : a < b
    }?.computer
  }
}
