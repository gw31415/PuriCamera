import CryptoKit
import Foundation
import Network
import Security

// Ephemeral P-256 certificate. Its exact DER is pinned over the authenticated
// TCP session. A separate, one-use capability authenticates the connecting peer.
struct MediaIdentity {
  let identity: sec_identity_t
  let certificate: Data
  init?() {
    func tlv(_ tag: UInt8, _ body: Data) -> Data {
      let n = body.count
      let length: [UInt8] =
        n < 128 ? [UInt8(n)] : n < 256 ? [129, UInt8(n)] : [130, UInt8(n >> 8), UInt8(n & 255)]
      return Data([tag] + length) + body
    }
    func seq(_ parts: Data...) -> Data { tlv(48, parts.reduce(Data(), +)) }
    let key = P256.Signing.PrivateKey()
    let signature = seq(Data([6, 8, 42, 134, 72, 206, 61, 4, 3, 2]))
    let name = seq(tlv(49, seq(Data([6, 3, 85, 4, 3]), tlv(12, Data("PuriCamera".utf8)))))
    let dates = seq(tlv(23, Data("240101000000Z".utf8)), tlv(23, Data("491231235959Z".utf8)))
    let algorithm = seq(
      Data([6, 7, 42, 134, 72, 206, 61, 2, 1, 6, 8, 42, 134, 72, 206, 61, 3, 1, 7]))
    let pub = seq(algorithm, tlv(3, Data([0]) + key.publicKey.x963Representation))
    let tbs = seq(Data([2, 1, 1]), signature, name, dates, name, pub)
    guard let signed = try? key.signature(for: tbs) else { return nil }
    let der = seq(tbs, signature, tlv(3, Data([0]) + signed.derRepresentation))
    let attrs =
      [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
      as CFDictionary
    guard let sk = SecKeyCreateWithData(key.x963Representation as CFData, attrs, nil),
      let cert = SecCertificateCreateWithData(nil, der as CFData),
      let pair = SecIdentityCreate(nil, cert, sk), let identity = sec_identity_create(pair)
    else { return nil }
    self.identity = identity
    certificate = der
  }

  static func parameters(_ server: MediaIdentity?, pin: Data, datagram: Bool) -> NWParameters {
    let opts = NWProtocolQUIC.Options(alpn: [datagram ? "puri-media-2" : "puri-sync-2"])
    if datagram {
      opts.isDatagram = true
      opts.maxDatagramFrameSize = 1200
    }
    let tls = opts.securityProtocolOptions
    if let server {
      sec_protocol_options_set_local_identity(tls, server.identity)
    } else {
      sec_protocol_options_set_verify_block(
        tls,
        { _, trust, complete in
          let t = sec_trust_copy_ref(trust).takeRetainedValue()
          let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate]
          complete(chain?.first.map { SecCertificateCopyData($0) as Data == pin } == true)
        }, work)
    }
    let p = NWParameters(quic: opts)
    p.prohibitedInterfaceTypes = [.cellular]
    p.serviceClass = datagram ? .interactiveVideo : .background
    return p
  }
}

// A distinct sequence space per traffic class prevents an audio sample from
// superseding a fragmented video frame. Keep only the newest incomplete unit.
struct Fragments {
  static let stride = 1080
  static let kinds = ["frame", "sample", "audioFeatures"]
  private var sequence: UInt64 = 0
  private var expiry = 0.0
  private var chunks = [Data?]()
  private var missing = 0

  static func split(_ data: Data, lane: Int, sequence: UInt64) -> [Data] {
    let count = (data.count + stride - 1) / stride
    guard (1...256).contains(count) else { return [] }
    return (0..<count).map { i in
      var b = Data([2, UInt8(lane), UInt8(i), UInt8(count - 1)])
      withUnsafeBytes(of: sequence.bigEndian) { b.append(contentsOf: $0) }
      b.append(data.dropFirst(i * stride).prefix(stride))
      return b
    }
  }
  mutating func accept(_ d: Data, at t: Double) -> Data? {
    guard d.count > 12, d.count <= 12 + Self.stride, d.first == 2 else { return nil }
    let i = Int(d[d.startIndex + 2])
    let count = Int(d[d.startIndex + 3]) + 1
    let seq = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self).bigEndian }
    guard i < count, i == count - 1 || d.count == 12 + Self.stride, seq >= sequence else {
      return nil
    }
    if seq > sequence {
      sequence = seq
      expiry = t + 0.045
      chunks = Array(repeating: nil, count: count)
      missing = count
    }
    guard t <= expiry, chunks.count == count, chunks[i] == nil else { return nil }
    chunks[i] = Data(d.dropFirst(12))
    missing -= 1
    guard missing == 0 else { return nil }
    var out = Data(capacity: count * Self.stride)
    for chunk in chunks { out.append(chunk!) }
    chunks.removeAll()
    return out
  }
}

final class Realtime {
  weak var owner: Link?
  private var listeners = [NWListener]()
  private var pending = [UUID: NWConnection]()
  private var connection: NWConnection?
  private var serial: UInt64 = 0
  private var incoming = Array(repeating: Fragments(), count: 3)
  private var sentAt = [Int: Double]()
  private var lastSent = [Int: Double]()
  private var waiting = [Int: UInt64]()
  private var outstanding = [Int: Int]()
  private(set) var acknowledged = false
  private var lastAck = [Int: Double]()
  init(_ owner: Link) { self.owner = owner }

  func stop() {
    for l in listeners { l.cancel() }
    for c in pending.values { c.cancel() }
    pending.removeAll()
    connection?.cancel()
    connection = nil
  }

  func listen() {
    guard let identity = MediaIdentity() else { return }
    for media in [true, false] {
      let p = MediaIdentity.parameters(identity, pin: Data(), datagram: media)
      guard let l = try? NWListener(using: p) else { continue }
      listeners.append(l)
      let id = UUID()
      let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
      l.stateUpdateHandler = { [weak self, weak l] state in
        guard case .ready = state, let port = l?.port else { return }
        self?.owner?.send(
          Packet(
            kind: media ? "mediaPort" : "syncPort", id: id,
            seq: UInt64(port.rawValue), image: identity.certificate, previousProof: token))
      }
      l.newConnectionHandler = { [weak self, weak l] c in
        guard let self, self.pending.count < 4 else {
          c.cancel()
          return
        }
        let key = UUID()
        self.pending[key] = c
        c.start(queue: work)
        let authenticate: (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = {
          [weak self, weak c] d, _, _, error in
          guard let self, let c, self.pending.removeValue(forKey: key) != nil else { return }
          guard error == nil, d == token, let parent = self.owner, !parent.dead else {
            c.cancel()
            return
          }
          l?.cancel()
          if media {
            self.install(c)
            self.acknowledged = true
            parent.send(Packet(kind: "mediaOK", id: id))
          } else {
            parent.bindBulk(Link(c), id: id, server: true, started: true)
          }
        }
        if media {
          c.receiveMessage(completion: authenticate)
        } else {
          c.receive(minimumIncompleteLength: 32, maximumLength: 32, completion: authenticate)
        }
      }
      l.start(queue: work)
    }
    work.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self else { return }
      for l in self.listeners { l.cancel() }
      for c in self.pending.values { c.cancel() }
      self.pending.removeAll()
    }
  }

  func connect(_ p: Packet) {
    guard let parent = owner, case .hostPort(let host, _) = parent.c.currentPath?.remoteEndpoint,
      let raw = UInt16(exactly: p.seq), let port = NWEndpoint.Port(rawValue: raw),
      let pin = p.image, pin.count <= 2048, let token = p.previousProof, token.count == 32,
      pending[p.id] == nil
    else { return }
    let media = p.kind == "mediaPort"
    let params = MediaIdentity.parameters(nil, pin: pin, datagram: media)
    let c = NWConnection(host: host, port: port, using: params)
    pending[p.id] = c
    c.start(queue: work)
    c.send(
      content: token,
      completion: .contentProcessed { [weak self, weak c] e in
        guard let self, let c, let parent = self.owner,
          self.pending.removeValue(forKey: p.id) != nil
        else { return }
        guard e == nil, !parent.dead else {
          c.cancel()
          return
        }
        if media {
          self.install(c)
        } else {
          parent.bindBulk(Link(c), id: p.id, server: false, started: true)
        }
      })
    work.asyncAfter(deadline: .now() + 3) { [weak self] in
      self?.pending.removeValue(forKey: p.id)?.cancel()
    }
  }

  private func install(_ c: NWConnection) {
    connection = c
    read(c)
  }
  func feedback(_ p: Packet) {
    if p.kind == "mediaOK" { acknowledged = true }
    if p.kind == "mediaAck", let first = waiting[p.heat], p.seq >= first, p.seq <= serial {
      sentAt[p.heat] = nil
      waiting[p.heat] = nil
    }
  }
  private func read(_ c: NWConnection) {
    c.receiveMessage { [weak self, weak c] d, _, _, e in
      guard let self, let c, self.connection === c, let parent = self.owner else { return }
      guard e == nil, let d else {
        self.stop()
        return
      }
      defer { self.read(c) }
      guard d.count > 12 else { return }
      let lane = Int(d[d.startIndex + 1])
      let t = now()
      guard lane < self.incoming.count,
        let bytes = self.incoming[lane].accept(d, at: t),
        var packet = try? MediaWire.decode(bytes), packet.kind == Fragments.kinds[lane]
      else { return }
      if t - (self.lastAck[lane] ?? -1) > 0.12 {
        self.lastAck[lane] = t
        let n = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self).bigEndian }
        parent.send(Packet(kind: "mediaAck", seq: n, heat: lane))
      }
      parent.last = t
      parent.receivedBytes = bytes.count + (Int(d[d.startIndex + 3]) + 1) * 12
      packet.datagram = true
      parent.packet?(packet)
    }
  }

  func send(_ packet: Packet, _ bytes: Data) -> Bool {
    guard acknowledged, let c = connection, c.state == .ready,
      let lane = Fragments.kinds.firstIndex(of: packet.kind),
      packet.capabilities == nil, packet.audioLease == nil
    else { return false }
    let t = now()
    if t - (lastSent[lane] ?? 0) > 0.5 { sentAt[lane] = nil }
    lastSent[lane] = t
    if let first = sentAt[lane], t - first > 0.55 {
      stop()
      return false
    }
    guard outstanding[lane, default: 0] == 0 else { return false }
    serial &+= 1
    let batch = Fragments.split(bytes, lane: lane, sequence: serial)
    guard !batch.isEmpty else { return false }
    if sentAt[lane] == nil {
      sentAt[lane] = t
      waiting[lane] = serial
    }
    outstanding[lane] = batch.count
    c.batch {
      for d in batch {
        c.send(
          content: d,
          completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.outstanding[lane, default: 0] -= 1
            if error != nil { self.stop() }
          })
      }
    }
    return true
  }
}
