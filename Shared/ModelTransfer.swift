import Foundation
import ZIPFoundation

final class ModelTransfer {
  let id: UUID
  let hash: String
  /// Attached-file manifest of the content on the wire. The Mac sets it to what it sends, iOS to
  /// what the Mac advertised before the offer. Nil when the remote announced none, as v0.1 does.
  var expected: String?
  /// Mac: the iPhone copy this offer was made against, as sent in `Packet.replacing`.
  var replacing: String?
  /// iOS: manifest of the local copy when the offer was accepted. Nil when the model was missing.
  var previous: String?
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString + ".zip")
  var stream: FileHandle?
  var offset: UInt64 = 0
  var total: UInt64 = 0
  var timeout: DispatchWorkItem?
  init(_ hash: String, id: UUID = UUID()) {
    self.hash = hash
    self.id = id
  }
  deinit {
    timeout?.cancel()
    try? stream?.close()
    try? FileManager.default.removeItem(at: url)
  }
}

extension Studio {
  func resetTransfer() {
    transfer?.timeout?.cancel()
    transfer = nil
    DispatchQueue.main.async {
      self.syncID = nil
      self.syncProgress = 0
    }
  }
  private func progress(_ t: ModelTransfer) {
    t.timeout?.cancel()
    let expiry = DispatchWorkItem { [weak self, weak t] in
      guard let self, let t, self.transfer === t else { return }
      self.failedTransfer(t, "モデル同期がタイムアウトしました")
    }
    t.timeout = expiry
    work.asyncAfter(deadline: .now() + 90, execute: expiry)
    let fraction = Double(t.offset) / Double(max(1, t.total))
    let hash = t.hash
    DispatchQueue.main.async {
      self.syncID = hash
      self.syncProgress = fraction
    }
  }
  private func failedTransfer(_ t: ModelTransfer, _ reason: String, notify: Bool = true) {
    if notify { send?(Packet(kind: "modelError", id: t.id)) }
    failedModels.insert(t.hash)
    resetTransfer()
    DispatchQueue.main.async { self.issue = reason }
    syncMissing()
  }

  /// A model can be transferred when the remote lacks it, or when both sides announced attached-file
  /// manifests and they differ. Only the former happens automatically: either side may hold its own
  /// attached files, so replacing them needs an explicit request. Bundled models exist on every device and are never transferred.
  static func needsTransfer(_ f: ModelFile, remote: [String], manifests: [String: String]) -> Bool {
    guard !f.bundled else { return false }
    if !remote.contains(f.id) { return true }
    return manifests[f.id].map { $0 != f.manifest } ?? false
  }
  func pendingModel(_ requested: String? = nil) -> ModelFile? {
    guard send != nil, catalogReady, transfer == nil,
      requested != nil || UserDefaults.standard.object(forKey: "syncModels") as? Bool != false
    else { return nil }
    return files.first { f in
      Studio.needsTransfer(f, remote: remoteIDs, manifests: remoteManifests)
        && (requested.map { $0 == f.id }
          ?? (!remoteIDs.contains(f.id) && !failedModels.contains(f.id)))
    }
  }
  /// The remote copy in `Packet.replacing` terms: empty when missing, nil when it has no manifest.
  func remoteCopy(_ id: String) -> String? {
    remoteIDs.contains(id) ? remoteManifests[id] : ""
  }
  /// `confirmed` is the remote copy the user saw when confirming a manual request.
  func syncMissing(_ requested: String? = nil, confirmed: String? = nil) {
    #if os(macOS)
      if let requested, let confirmed, remoteCopy(requested) != confirmed {
        report("iPhoneのモデルが変更されました。内容を確認して、もう一度操作してください")
        return
      }
      guard let file = pendingModel(requested) else { return }
      let t = ModelTransfer(file.id)
      t.expected = file.manifest
      t.replacing = remoteCopy(file.id)
      transfer = t
      progress(t)
      DispatchQueue.global(qos: .utility).async {
        // The library can change after install; only freshly verified references are sent.
        let result = Result { () throws -> FileHandle in
          try file.archive(to: t.url)
          return try FileHandle(forReadingFrom: t.url)
        }
        work.async {
          guard self.transfer === t else { return }
          do {
            let stream = try result.get()
            t.total = try stream.seekToEnd()
            try stream.seek(toOffset: 0)
            t.stream = stream
            self.send?(
              Packet(
                kind: "modelStart", id: t.id, hash: t.hash, seq: t.total, replacing: t.replacing))
          } catch { self.failedTransfer(t, error.localizedDescription) }
        }
      }
    #endif
  }

  /// Mac: the offer still matches both catalogs. A file replaced here, or a remote catalog that
  /// changed since the offer, makes the rest of the stream meaningless.
  func offerIsCurrent(_ t: ModelTransfer) -> Bool {
    guard let file = files.first(where: { $0.id == t.hash }), file.manifest == t.expected
    else { return false }
    // The offer covers only the copy it was made against; a missing model never turns into a
    // replacement.
    guard remoteCopy(t.hash) == t.replacing else { return false }
    return Studio.needsTransfer(file, remote: remoteIDs, manifests: remoteManifests)
  }
  /// Mac: sends one chunk in sequence and re-arms the timeout.
  func sendChunk(_ p: Packet, _ t: ModelTransfer) throws {
    guard p.kind == "modelNext", p.seq == t.offset, let stream = t.stream,
      let data = try stream.read(upToCount: 65536), !data.isEmpty
    else { throw Failure("モデルの送信に失敗しました") }
    send?(Packet(kind: "modelData", id: t.id, seq: t.offset, image: data))
    t.offset += UInt64(data.count)
    progress(t)
  }
  /// Mac: the receiver confirmed the transfer. Both catalogs are compared once more, so a
  /// receiver that ended up with other attached files is reported instead of retried forever.
  func finishOffer(_ t: ModelTransfer) {
    guard remoteIDs.contains(t.hash) else {
      failedTransfer(t, "モデルの送信に失敗しました")
      return
    }
    let local = files.first(where: { $0.id == t.hash })?.manifest
    if let remote = remoteManifests[t.hash], remote != local, remote != t.expected {
      failedTransfer(t, "iPhoneのモデルが一致しませんでした")
      return
    }
    resetTransfer()
    syncMissing()
  }

  /// iOS: takes an offer for a missing model, or for one whose attached files differ from the
  /// manifest the Mac advertised. Anything else, including an offer made against another local
  /// copy, is stale and refused without touching the library.
  func acceptOffer(_ p: Packet) {
    let local = files.first(where: { $0.id == p.hash })?.manifest
    // Larger than any archive `install` accepts; refuse before filling the disk.
    guard transfer == nil, remoteIDs.contains(p.hash), p.seq > 0, p.seq <= 270_000_000,
      receives(p.hash), (p.replacing ?? "") == (local ?? "")
    else {
      announce()
      send?(Packet(kind: "modelError", id: p.id))
      return
    }
    let t = ModelTransfer(p.hash, id: p.id)
    t.expected = remoteManifests[p.hash]
    t.previous = local
    transfer = t
    t.total = p.seq
    do {
      try Data().write(to: t.url, options: .withoutOverwriting)
      t.stream = try FileHandle(forWritingTo: t.url)
      progress(t)
      send?(Packet(kind: "modelNext", id: t.id))
    } catch { failedTransfer(t, error.localizedDescription) }
  }
  func receives(_ hash: String) -> Bool {
    guard let local = files.first(where: { $0.id == hash }) else { return true }
    return !local.bundled && remoteManifests[hash].map { $0 != local.manifest } ?? false
  }
  /// iOS: appends one chunk in sequence and verifies the archive when the last one has arrived.
  func receiveChunk(_ p: Packet, _ t: ModelTransfer) throws {
    guard p.kind == "modelData", p.seq == t.offset, let stream = t.stream,
      let data = p.image, (1...65536).contains(data.count),
      UInt64(data.count) <= t.total - t.offset
    else { throw Failure("モデルの受信に失敗しました") }
    try stream.write(contentsOf: data)
    t.offset += UInt64(data.count)
    progress(t)
    if t.offset < t.total {
      send?(Packet(kind: "modelNext", id: t.id, seq: t.offset))
      return
    }
    try stream.close()
    t.stream = nil
    DispatchQueue.global(qos: .utility).async {
      let result = Result { try ModelFile.install(t.url, expected: t.hash) }
      work.async { self.completeReceipt(t, result) }
    }
  }
  /// iOS: a verified model meets the catalogs of the moment before it is adopted. A transfer
  /// that was reset, a remote that moved on, a local copy changed meanwhile or a different manifest
  /// leaves the library as it was.
  func completeReceipt(_ t: ModelTransfer, _ result: Result<ModelFile, Error>) {
    guard transfer === t else {
      if case .success(let f) = result {
        try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
      }
      return
    }
    let f: ModelFile
    do { f = try result.get() } catch {
      failedTransfer(t, error.localizedDescription)
      return
    }
    do {
      guard remoteIDs.contains(t.hash), (remoteManifests[t.hash] ?? t.expected).map({ $0 == f.manifest }) ?? true
      else { throw Failure("受信したモデルが一致しません") }
      let local = files.first(where: { $0.id == t.hash })?.manifest
      guard local == t.previous || local == f.manifest else {
        throw Failure("受信中にiPhoneのモデルが変更されたため、置き換えませんでした")
      }
      try registerModel(f)
      resetTransfer()
      publish()
      announce()
      send?(Packet(kind: "modelDone", id: t.id))
    } catch {
      try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
      failedTransfer(t, error.localizedDescription)
    }
  }

  func receiveTransfer(_ p: Packet) {
    #if os(iOS)
      if p.kind == "modelStart" {
        acceptOffer(p)
        return
      }
    #endif
    guard let t = transfer, t.id == p.id else { return }
    if p.kind == "modelError" {
      #if os(macOS)
        // The receiver announces its catalog before rejecting: an offer that became
        // redundant is finished work, not a failure.
        if let local = files.first(where: { $0.id == t.hash }),
          remoteManifests[t.hash] == local.manifest
        {
          resetTransfer()
          syncMissing()
          return
        }
      #endif
      failedTransfer(t, "相手側でモデルを同期できませんでした", notify: false)
      return
    }
    do {
      #if os(macOS)
        if p.kind == "modelDone" {
          finishOffer(t)
          return
        }
        if p.kind == "modelNext", !offerIsCurrent(t) {
          // The receiver is waiting for data; end its side too so the next offer is not refused.
          send?(Packet(kind: "modelError", id: t.id))
          resetTransfer()
          syncMissing()
          return
        }
        try sendChunk(p, t)
      #else
        try receiveChunk(p, t)
      #endif
    } catch { failedTransfer(t, error.localizedDescription) }
  }

  /// Adopts a model that `ModelFile.install` staged into the library, on `work`, for imports
  /// and completed transfers alike. A known identifier with different attached files replaces
  /// the registered copy in place; the previous copy stays whenever anything fails.
  @discardableResult
  func registerModel(_ f: ModelFile) throws -> ModelFile.Registration {
    let fm = FileManager.default
    let staged = f.meta.deletingLastPathComponent()
    guard let at = files.firstIndex(where: { $0.id == f.id }) else {
      files.append(try ModelFile.commit(f))
      failedModels.remove(f.id)
      return .added
    }
    let old = files[at]
    let place = old.meta.deletingLastPathComponent()
    guard old.manifest != f.manifest, !old.bundled, place != staged else {
      if place != staged { try? fm.removeItem(at: staged) }
      return .unchanged
    }
    let holding = try ModelFile.replaceDirectory(staged, at: place)
    do {
      let fresh = try ModelFile(old.meta)
      guard fresh.id == f.id, fresh.manifest == f.manifest else {
        throw Failure("付属ファイルを確認できません")
      }
      let engine = self.current.model == f.id ? try PoseEngine(fresh) : nil
      files[at] = fresh
      if let engine { changed?(engine) }
    } catch {
      files[at] = old
      ModelFile.restoreDirectory(holding, at: place)
      try? fm.removeItem(at: staged)
      throw Failure("モデルを更新できず、以前の版を維持しています（\(error.localizedDescription)）")
    }
    try? fm.removeItem(at: holding)
    failedModels.remove(f.id)
    return .replaced
  }
}
