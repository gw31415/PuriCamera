import CryptoKit
import Foundation
import Network
import SwiftUI
import os

enum Route: String, CaseIterable, Codable {
  case auto = "自動"
  case wireless = "ワイヤレス"
  case wired = "USB"
  func useUSB(present: Bool, cooling: Bool) -> Bool {
    switch self {
    case .auto: return present && !cooling
    case .wired: return true
    case .wireless: return false
    }
  }
}
extension Pair {
  static func remove() throws {
    let s = SecItemDelete(query as CFDictionary)
    guard s == errSecSuccess || s == errSecItemNotFound else { throw Failure("登録を解除できません") }
  }
  static func label(_ code: String) -> String {
    let digest = SHA256.hash(data: Data(("PuriCamera peer " + code).utf8))
    return digest.prefix(4).map { String(format: "%02X", $0) }.joined()
  }
}

// Commit both ephemeral public keys before either side reveals one.
// The six digits are a comparison value only, never a pairing secret.
final class Introduction {
  let key = Curve25519.KeyAgreement.PrivateKey()
  let phone: Bool
  var commitment: Data?
  private(set) var secret: SymmetricKey?
  private(set) var check: String?
  private(set) var approved = false, peerApproved = false
  var delivered = false
  init(phone: Bool) { self.phone = phone }
  var pub: Data { key.publicKey.rawRepresentation }
  var digest: Data { Data(SHA256.hash(data: pub)) }
  func reveal(_ other: Data) throws {
    guard secret == nil, other != pub, Data(SHA256.hash(data: other)) == commitment else {
      throw Failure("端末を確認できません")
    }
    let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: other)
    let shared = try key.sharedSecretFromKeyAgreement(with: remote)
    let transcript = phone ? pub + other : other + pub
    func derive(_ purpose: String, _ count: Int) -> SymmetricKey {
      shared.hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: transcript, sharedInfo: Data(("PuriCamera.v2." + purpose).utf8),
        outputByteCount: count)
    }
    secret = derive("transport", 16)
    let number = derive("comparison", 4).withUnsafeBytes {
      $0.loadUnaligned(as: UInt32.self).bigEndian
    }
    check = String(format: "%06u", number % 1_000_000)
  }
  private func confirmation(_ fromPhone: Bool) -> Data {
    Data((fromPhone ? "iPhone confirmed" : "Mac confirmed").utf8)
  }
  func approve() -> Data? {
    guard let secret, !approved else { return nil }
    approved = true
    return Data(HMAC<SHA256>.authenticationCode(for: confirmation(phone), using: secret))
  }
  func accept(_ proof: Data) throws {
    guard let secret, !peerApproved,
      HMAC<SHA256>.isValidAuthenticationCode(
        proof, authenticating: confirmation(!phone), using: secret)
    else { throw Failure("承認の照合に失敗しました") }
    peerApproved = true
  }
  var result: String? {
    guard approved && peerApproved else { return nil }
    return secret?.withUnsafeBytes { Data($0).base64EncodedString() }
  }
}

final class Enrollment: ObservableObject {
  @Published var deadline = Date()
  @Published var busy = false
  @Published var digits = ""
  @Published var note = ""
  @Published var approved = false
  var beginRegistration: (() -> Void)?
  var cancelled: (() -> Void)?
  var finished: ((String) -> Void)?
  private var browser: NWBrowser?, listener: NWListener?, link: Link?
  private var attempt: Introduction?
  static let prefix = "PuriPair-"
  static func pairing(_ ep: NWEndpoint) -> Bool {
    if case .service(let name, _, _, _) = ep { return name.hasPrefix(prefix) }
    return false
  }
  private let type = service
  func begin() {
    guard !busy else { return }
    deadline = Date().addingTimeInterval(90)
    busy = true
    beginRegistration?()
    digits = ""
    note = "ペアリングする端末を探しています"
    approved = false
    work.async { [self] in
      #if os(iOS)
        let intro = Introduction(phone: true)
      #else
        let intro = Introduction(phone: false)
      #endif
      self.attempt = intro
      let params = NWParameters.tcp
      params.includePeerToPeer = true
      #if os(macOS)
        params.requiredInterfaceType = .wifi
      #else
        params.prohibitedInterfaceTypes = [.cellular]
      #endif
      #if os(iOS)
        do {
          let l = try NWListener(using: params)
          self.listener = l
          l.service = NWListener.Service(
            name: Self.prefix + String(UUID().uuidString.prefix(8)), type: self.type)
          l.newConnectionHandler = { [weak self] c in
            guard let self, self.attempt === intro, self.link == nil else {
              c.cancel()
              return
            }
            self.attach(c, intro)
          }
          l.stateUpdateHandler = { [weak self] state in
            if case .failed(let e) = state {
              self?.end(intro, "端末の検出に失敗しました（" + String(describing: e) + "）")
            }
          }
          l.start(queue: work)
        } catch {
          self.end(intro, error.localizedDescription)
          return
        }
      #else
        let b = NWBrowser(for: .bonjour(type: self.type, domain: nil), using: params)
        self.browser = b
        b.browseResultsChangedHandler = { [weak self] items, _ in
          guard let self, self.attempt === intro, self.link == nil,
            let ep = items.first(where: { Self.pairing($0.endpoint) })?.endpoint
          else { return }
          let outbound = NWParameters.tcp
          outbound.includePeerToPeer = true
          outbound.requiredInterfaceType = .wifi
          self.attach(NWConnection(to: ep, using: outbound), intro)
        }
        b.stateUpdateHandler = { [weak self] s in
          if case .failed(let e) = s {
            self?.end(intro, "端末の検出に失敗しました（" + String(describing: e) + "）")
          }
        }
        b.start(queue: work)
      #endif
      work.asyncAfter(deadline: .now() + 90) { [weak self, weak intro] in
        if let intro { self?.end(intro, "時間切れです") }
      }
    }
  }
  private func attach(_ connection: NWConnection, _ i: Introduction) {
    let l = Link(connection)
    link = l
    l.opened = { [weak l] in l?.send(Packet(kind: "commitKey", image: i.digest)) }
    l.closed = { [weak self] _ in self?.end(i, "接続が終了しました") }
    l.packet = { [weak self, weak l] p in
      guard let self, self.attempt === i, let l else { return }
      do {
        guard let bytes = p.image, bytes.count == 32 else { throw Failure("ペアリングのリクエストが正しくありません") }
        switch p.kind {
        case "commitKey" where i.commitment == nil:
          i.commitment = bytes
          l.send(Packet(kind: "reveal", image: i.pub))
        case "reveal":
          try i.reveal(bytes)
          let value = i.check ?? ""
          DispatchQueue.main.async {
            self.digits = value
            self.note = "iPhoneとMacに同じ番号が表示されたら「番号が一致」を押してください。"
          }
        case "approve":
          try i.accept(bytes)
          self.complete(i)
        default: throw Failure("登録手順が一致しません")
        }
      } catch { self.end(i, error.localizedDescription) }
    }
    l.start()
  }
  func confirm() {
    guard !digits.isEmpty, !approved else { return }
    approved = true
    note = "もう一方の端末でも番号を確認してください"
    work.async { [self] in
      guard let i = self.attempt, let bytes = i.approve(), let l = self.link else { return }
      l.send(Packet(kind: "approve", image: bytes)) { [weak self] in
        i.delivered = true
        self?.complete(i)
      }
    }
  }
  private func complete(_ i: Introduction) {
    guard attempt === i, i.delivered, let value = i.result else { return }
    do {
      try Pair.save(value)
      end(i, "登録済み", value)
    } catch { end(i, error.localizedDescription) }
  }
  func cancel() { work.async { if let i = self.attempt { self.end(i, "登録を取り消しました") } } }
  private func end(_ i: Introduction, _ message: String, _ value: String? = nil) {
    guard attempt === i else { return }
    attempt = nil
    browser?.cancel()
    listener?.cancel()
    browser = nil
    listener = nil
    link?.closed = nil
    link?.close()
    link = nil
    DispatchQueue.main.async {
      self.busy = false
      self.digits = ""
      self.note = message
      Logger().notice("Pair status: \(message,privacy:.public)")
      if let value { self.finished?(value) } else { self.cancelled?() }
    }
  }
}
struct PairControls: View {
  @ObservedObject var flow: Enrollment
  let saved: String
  let forget: () -> Void
  @State private var confirmRemoval = false
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if flow.busy {
        if !flow.digits.isEmpty {
          Text("両方の番号を確認").font(.headline)
          HStack(spacing: 5) {
            ForEach(Array(flow.digits.enumerated()), id: \.offset) { _, digit in
              Text(String(digit)).font(.title2.monospacedDigit().bold()).frame(
                maxWidth: 36, minHeight: 48
              ).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
          }
        }
        if flow.deadline > Date() {
          Text(
            timerInterval: flow.deadline.addingTimeInterval(-90)...flow.deadline, countsDown: true
          ).monospacedDigit().font(.caption)
        }
        Text(flow.note).font(.caption)
        HStack {
          if !flow.digits.isEmpty && !flow.approved { Button("番号が一致") { flow.confirm() } }
          Button("キャンセル") { flow.cancel() }
        }.buttonStyle(.bordered)
      } else {
        if !saved.isEmpty { Text("登録済み · " + Pair.label(saved)).font(.caption.monospaced()) }
        if !flow.note.isEmpty { Text(flow.note).font(.caption) }
        HStack {
          Button(saved.isEmpty ? "ペアリング" : "再ペアリング") { flow.begin() }
          if !saved.isEmpty { Button("登録解除", role: .destructive) { confirmRemoval = true } }
        }.buttonStyle(.bordered)
      }
    }.confirmationDialog("この端末の登録を解除しますか？", isPresented: $confirmRemoval) {
      Button("解除", role: .destructive) {
        flow.note = ""
        forget()
      }
    }
  }
}
