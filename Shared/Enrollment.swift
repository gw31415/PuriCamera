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
  static func remove(_ desktop: Desktop = .mac) throws {
    let s = SecItemDelete(query(desktop) as CFDictionary)
    guard s == errSecSuccess || s == errSecItemNotFound else { throw Failure("ペアリングを解除できません") }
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
  var previousProof: Data?
  // Bind a replacement to this pairing only. A name or IP never proves identity.
  static func replacementProof(old: String, new: String) -> Data? {
    guard let key = Data(base64Encoded: old), key.count == 16 else { return nil }
    return Data(HMAC<SHA256>.authenticationCode(for: Data(("PuriCamera.replace.v1." + new).utf8),
      using: SymmetricKey(data: key)))
  }
  var desktop: Desktop
  init(phone: Bool, desktop: Desktop = .mac) {
    self.phone = phone
    self.desktop = desktop
  }
  var pub: Data { key.publicKey.rawRepresentation }
  var digest: Data { Data(SHA256.hash(data: pub)) }
  func reveal(_ other: Data) throws {
    guard secret == nil, other != pub, Data(SHA256.hash(data: other)) == commitment else {
      throw Failure("端末を確認できません")
    }
    let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: other)
    let shared = try key.sharedSecretFromKeyAgreement(with: remote)
    let transcript = phone ? pub + other : other + pub
    let domain = desktop == .windows ? "PuriCamera.v2.windows." : "PuriCamera.v2."
    func derive(_ purpose: String, _ count: Int) -> SymmetricKey {
      shared.hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: transcript, sharedInfo: Data((domain + purpose).utf8),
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

#if os(macOS)
enum USBForward {
  static func start(_ udid: String, to destination: NWEndpoint.Port) throws -> (Process, UInt16) {
    let p = Process()
    let local = UInt16.random(in: 50000...62000)
    p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/iproxy")
    p.arguments = ["-l", "-s", "127.0.0.1"] + (udid.isEmpty ? [] : ["-u", udid])
      + ["\(local):\(destination.rawValue)"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    return (p, local)
  }
}
#endif

final class Enrollment: ObservableObject {
  @Published var deadline = Date()
  @Published var busy = false
  @Published var digits = ""
  @Published var note = ""
  @Published var approved = false
  var beginRegistration: (() -> Void)?
  var cancelled: (() -> Void)?
  var finished: ((String) -> Void)?
  private var browser: NWBrowser?, link: Link?
  private var listeners = [NWListener]()
  static let pairingPort: NWEndpoint.Port = 49723
  #if os(macOS)
    @Published var pairingRoute = Route.auto
    var usbPhones: () -> [String] = { [] }
    var forwardUSB = USBForward.start
    private var proxy: Process?
    private var localPort: NWEndpoint.Port?
  #endif
  private var attempt: Introduction?
  static let prefix = "PuriPair-"
  static func pairing(_ ep: NWEndpoint) -> Bool {
    if case .service(let name, _, _, _) = ep { return name.hasPrefix(prefix) }
    return false
  }
  var desktop = Desktop.mac
  private var type: String { desktop.discovery }
  func begin() {
    guard !busy else { return }
    deadline = Date().addingTimeInterval(90)
    busy = true
    beginRegistration?()
    digits = ""
    note = "ペアリングする端末を探しています"
    approved = false
    #if os(macOS)
      let route = pairingRoute
    #endif
    work.async { [self] in
      #if os(iOS)
        let intro = Introduction(phone: true, desktop: desktop)
      #else
        let intro = Introduction(phone: false)
      #endif
      self.attempt = intro
      #if os(macOS)
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        params.requiredInterfaceType = .wifi
      #endif
      #if os(iOS)
        do {
          for platform in Desktop.allCases {
            let options = NWParameters.tcp
            options.includePeerToPeer = platform == .mac
            options.prohibitedInterfaceTypes = [.cellular]
            options.allowLocalEndpointReuse = true
            let l = try NWListener(using: options, on: platform == .mac ? Self.pairingPort : 49724)
            listeners.append(l)
            l.service = NWListener.Service(
              name: Self.prefix + String(UUID().uuidString.prefix(8)), type: platform.discovery)
            l.newConnectionHandler = { [weak self] c in
              guard let self, self.attempt === intro, self.link == nil else {
                c.cancel()
                return
              }
              intro.desktop = platform
              DispatchQueue.main.async { self.desktop = platform }
              self.attach(c, intro)
            }
            l.stateUpdateHandler = { [weak self] state in
              if case .failed(let e) = state {
                self?.end(intro, "端末の検出に失敗しました（" + String(describing: e) + "）")
              }
            }
            l.start(queue: work)
          }
        } catch {
          self.end(intro, error.localizedDescription)
          return
        }
      #else
        if route != .wireless {
          let phones = self.usbPhones()
          if phones.count > 1 {
            self.end(intro, "ペアリングするiPhoneだけをUSBで接続してください")
            return
          }
          if let id = phones.first {
            do {
              let (process, local) = try self.forwardUSB(id, Self.pairingPort)
              self.proxy = process
              self.localPort = NWEndpoint.Port(rawValue: local)
              DispatchQueue.main.async {
                self.note = "USB接続中のiPhoneで「ペアリング」を押してください"
              }
              self.tryUSB(intro)
              return
            } catch {
              if route == .wired {
                self.end(intro, "USB転送を開始できません。iproxyのインストールを確認してください")
                return
              }
            }
          } else if route == .wired {
            self.end(intro, "iPhoneをデータケーブルで接続し、Macを信頼してから再試行してください")
            return
          }
        }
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
  #if os(macOS)
    // iproxy may accept locally and close before the phone starts listening.
    // Retry only until the first peer commitment, never during confirmation.
    private func tryUSB(_ i: Introduction) {
      work.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        guard let self, self.attempt === i, self.link == nil, let port = self.localPort else { return }
        guard self.proxy?.isRunning == true else {
          self.end(i, "USB転送が停止しました。接続を確認して再試行してください")
          return
        }
        let c = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        self.attach(c, i)
        work.asyncAfter(deadline: .now() + 3) { [weak self] in
          guard let self, self.link?.c === c, i.commitment == nil else { return }
          self.link?.close()
        }
      }
    }
  #endif

  private func attach(_ connection: NWConnection, _ i: Introduction) {
    let l = Link(connection)
    link = l
    l.opened = { [weak l] in l?.send(Packet(kind: "commitKey", image: i.digest, videoVersion: i.desktop == .windows ? 1 : nil)) }
    l.closed = { [weak self, weak l] _ in
      guard let self, self.attempt === i, self.link === l else { return }
      #if os(macOS)
        if self.proxy != nil, i.commitment == nil {
          self.link = nil
          self.tryUSB(i)
          return
        }
      #endif
      self.end(i, "接続が終了しました")
    }
    l.packet = { [weak self, weak l] p in
      guard let self, self.attempt === i, let l else { return }
      do {
        guard let bytes = p.image, bytes.count == 32 else { throw Failure("ペアリングのリクエストが正しくありません") }
        switch p.kind {
        case "commitKey" where i.commitment == nil:
          guard p.videoVersion == (i.desktop == .windows ? 1 : nil) else {
            throw Failure("PCとiPhoneのアプリを更新してください")
          }
          i.commitment = bytes
          l.send(Packet(kind: "reveal", image: i.pub))
        case "reveal":
          try i.reveal(bytes)
          let value = i.check ?? ""
          DispatchQueue.main.async {
            self.digits = value
            self.note = "両方の端末で番号が一致することを確認してください。"
          }
        case "approve":
          try i.accept(bytes)
          i.previousProof = p.previousProof
          self.complete(i)
        default: throw Failure("ペアリングの手順が一致しません")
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
      var packet = Packet(kind: "approve", image: bytes)
      #if os(macOS)
        if let key = i.secret {
          let next = key.withUnsafeBytes { Data($0).base64EncodedString() }
          packet.previousProof = Introduction.replacementProof(old: Pair.load(), new: next)
        }
      #endif
      l.send(packet) { [weak self] in
        i.delivered = true
        self?.complete(i)
      }
    }
  }
  private func complete(_ i: Introduction) {
    guard attempt === i, i.delivered, let value = i.result else { return }
    do {
      #if os(iOS)
        var computers = try Computers.load()
        var computer = Computer(desktop: i.desktop, code: value)
        if i.desktop == .windows { computer.windowsRendering = true }
        try computers.add(computer, proof: i.previousProof)
        try computers.save()
      #else
        try Pair.save(value, for: i.desktop)
      #endif
      end(i, "ペアリング済み", value)
    } catch { end(i, error.localizedDescription) }
  }
  func cancel() { work.async { if let i = self.attempt { self.end(i, "ペアリングをキャンセルしました") } } }
  private func end(_ i: Introduction, _ message: String, _ value: String? = nil) {
    guard attempt === i else { return }
    attempt = nil
    #if os(macOS)
      if let proxy, proxy.isRunning { proxy.terminate() }
      proxy = nil
      localPort = nil
    #endif
    browser?.cancel()
    listeners.forEach { $0.cancel() }
    browser = nil
    listeners.removeAll()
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
          Text("iPhoneと\(flow.desktop.rawValue)の番号を確認").font(.headline)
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
        #if os(iOS)
          if !flow.digits.isEmpty && !flow.approved {
            Text("この\(flow.desktop.rawValue)で描画するため、今後の接続時も選択中のモデル、背景画像、顔の動きを送ります。転送できる素材だけをお使いください。")
            if flow.desktop == .mac {
              Text("設定や校正・学習の統計値も同期します。").font(.caption)
            }
            Button("番号を確認して送信を許可") { flow.confirm() }.buttonStyle(.borderedProminent)
          }
        #endif
        HStack {
          #if os(macOS)
            if !flow.digits.isEmpty && !flow.approved { Button("番号が同じです") { flow.confirm() } }
          #endif
          Button("キャンセル") { flow.cancel() }.disabled(flow.approved)
        }.buttonStyle(.bordered)
      } else {
        if saved.isEmpty {
          Text("iPhoneとPCをUSBデータケーブルまたは同じネットワークで接続します。iPhoneで「PCを追加」、PCで「ペアリング」を押してください。番号が一致した場合だけ、両方で承認します。")
            .font(.callout)
        }
        #if os(macOS)
          Picker("ペアリング方法", selection: $flow.pairingRoute) {
            ForEach(Route.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }.pickerStyle(.segmented)
          if flow.pairingRoute == .auto {
            Text("ペアリング開始時にUSBで接続しているiPhoneを優先します。").font(.caption)
          }
        #endif
        if !saved.isEmpty { Text("ペアリング済み・" + Pair.label(saved)).font(.caption.monospaced()) }
        if !flow.note.isEmpty { Text(flow.note).font(.caption) }
        HStack {
          #if os(iOS)
            Button("PCを追加", systemImage: "plus") { flow.begin() }
          #else
            Button(saved.isEmpty ? "ペアリング" : "再ペアリング") { flow.begin() }
          #endif
          if !saved.isEmpty { Button("ペアリングを解除", role: .destructive) { confirmRemoval = true } }
        }.buttonStyle(.bordered)
      }
    }.confirmationDialog("この端末だけペアリングを解除しますか？", isPresented: $confirmRemoval, titleVisibility: .visible) {
      Button("解除", role: .destructive) {
        flow.note = ""
        forget()
      }
    }
  }
}
