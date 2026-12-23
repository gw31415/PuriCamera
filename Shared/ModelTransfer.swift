import Foundation
import ZIPFoundation

final class ModelTransfer {
  let id: UUID
  let hash: String
  /// Attached-file manifest advertised by the sender.
  var expected: String?
  var receiving = false
  var revision: UInt64?
  /// The remote copy this offer was made against, as sent in `Packet.replacing`.
  var replacing: String?
  /// Receiver: manifest of the local copy when the offer was accepted. Nil when the model was missing.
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

  /// Bundled models exist on every device and are never transferred.
  static func needsTransfer(_ f: ModelFile, remote: [String], manifests: [String: String]) -> Bool {
    guard !f.bundled else { return false }
    if !remote.contains(f.id) { return true }
    return manifests[f.id].map { $0 != f.manifest } ?? false
  }
  func pendingModel(_ requested: String? = nil) -> ModelFile? {
    guard send != nil, catalogReady, transfer == nil else { return nil }
    return files.first { file in
      guard Studio.needsTransfer(file, remote: remoteIDs, manifests: remoteManifests) else {
        return false
      }
      if let requested { return file.id == requested }
      guard !failedModels.contains(file.id) else { return false }
      guard let sync = remoteCatalog?.sync else { return !remoteIDs.contains(file.id) }
      return (versions[file.id] ?? 0) > (sync.versions[file.id] ?? 0)
        || (!remoteIDs.contains(file.id) && !sync.deleted.contains(file.id))
    }
  }
  /// The remote copy in `Packet.replacing` terms: empty when missing, nil when it has no manifest.
  func remoteCopy(_ id: String) -> String? {
    remoteIDs.contains(id) ? remoteManifests[id] : ""
  }
  /// `confirmed` is the remote copy the user saw when confirming a manual request.
  func syncMissing(_ requested: String? = nil, confirmed: String? = nil, requestID: UUID? = nil) {
    // The Mac schedules both directions, keeping one archive in flight at a time.
    guard schedulesModels || (requestID != nil && remoteCatalog?.sync != nil) else { return }
    if let requested, let confirmed, remoteCopy(requested) != confirmed {
      report("相手側のモデルが変更されました。内容を確認して、もう一度操作してください")
      return
    }
    guard let file = pendingModel(requested) else {
      if schedulesModels, transfer == nil, requested == nil, let sync = remoteCatalog?.sync,
        let id = remoteIDs.first(where: {
          !failedModels.contains($0) && receives($0)
            && (sync.versions[$0] ?? 0) > (versions[$0] ?? 0)
        })
      {
        let t = ModelTransfer(id)
        t.receiving = true
        transfer = t
        progress(t)
        send?(Packet(kind: "modelPull", id: t.id, hash: id))
      }
      return
    }
    let t = ModelTransfer(file.id, id: requestID ?? UUID())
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
  }

  /// The offer still matches both catalogs. A file replaced here, or a remote catalog that
  /// changed since the offer, makes the rest of the stream meaningless.
  func offerIsCurrent(_ t: ModelTransfer) -> Bool {
    guard let file = files.first(where: { $0.id == t.hash }), file.manifest == t.expected
    else { return false }
    // The offer covers only the copy it was made against; a missing model never turns into a
    // replacement.
    guard remoteCopy(t.hash) == t.replacing else { return false }
    return Studio.needsTransfer(file, remote: remoteIDs, manifests: remoteManifests)
  }
  /// Sender: sends one chunk in sequence and re-arms the timeout.
  func sendChunk(_ p: Packet, _ t: ModelTransfer) throws {
    guard p.kind == "modelNext", p.seq == t.offset, let stream = t.stream,
      let data = try stream.read(upToCount: 65536), !data.isEmpty
    else { throw Failure("モデルの送信に失敗しました") }
    send?(Packet(kind: "modelData", id: t.id, seq: t.offset, image: data))
    t.offset += UInt64(data.count)
    progress(t)
  }
  /// Sender: the receiver confirmed the transfer. Both catalogs are compared once more, so a
  /// receiver that ended up with other attached files is reported instead of retried forever.
  func finishOffer(_ t: ModelTransfer) {
    guard remoteIDs.contains(t.hash) else {
      failedTransfer(t, "モデルの送信に失敗しました")
      return
    }
    let local = files.first(where: { $0.id == t.hash })?.manifest
    if let remote = remoteManifests[t.hash], remote != local, remote != t.expected {
      failedTransfer(t, "相手側のモデルが一致しませんでした")
      return
    }
    resetTransfer()
    if let sync = remoteCatalog?.sync { reconcileLibrary(sync) }
    syncMissing()
  }

  /// Receiver: takes an offer for a missing model, or for one whose attached files differ from the
  /// manifest the sender advertised. Anything else, including an offer made against another local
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
    t.receiving = true
    t.revision = remoteCatalog?.sync?.versions[p.hash]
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
  /// Receiver: appends one chunk in sequence and verifies the archive when the last one has arrived.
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
  /// Receiver: a verified model meets the catalogs of the moment before it is adopted. A transfer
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
      guard remoteIDs.contains(t.hash),
        (remoteManifests[t.hash] ?? t.expected).map({ $0 == f.manifest }) ?? true
      else { throw Failure("受信したモデルが一致しません") }
      let local = files.first(where: { $0.id == t.hash })?.manifest
      guard local == t.previous || local == f.manifest else {
        throw Failure("受信中にこの端末のモデルが変更されたため、置き換えませんでした")
      }
      guard remoteCatalog?.sync?.versions[t.hash] == t.revision,
        t.revision.map({ $0 > (versions[t.hash] ?? 0) }) ?? true
      else { throw Failure("同期中にモデルが変更されました") }
      try registerModel(f)
      if let revision = t.revision {
        versions[t.hash] = revision
        versions["removed." + t.hash] = nil
        persistVersions()
      }
      resetTransfer()
      if let sync = remoteCatalog?.sync { reconcileLibrary(sync) }
      publish()
      announce()
      send?(Packet(kind: "modelDone", id: t.id))
      syncMissing()
    } catch {
      try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
      failedTransfer(t, error.localizedDescription)
    }
  }

  func receiveTransfer(_ p: Packet) {
    if p.kind == "modelPull", !schedulesModels, let sync = remoteCatalog?.sync {
      guard pendingModel(p.hash) != nil,
        (versions[p.hash] ?? 0) > (sync.versions[p.hash] ?? 0)
      else {
        send?(Packet(kind: "modelError", id: p.id))
        return
      }
      syncMissing(p.hash, requestID: p.id)
      return
    }
    if p.kind == "modelStart" {
      if schedulesModels {
        guard let t = transfer, t.receiving, t.id == p.id, t.hash == p.hash else { return }
        resetTransfer()
      }
      acceptOffer(p)
      return
    }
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
      if t.receiving {
        try receiveChunk(p, t)
        return
      }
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
