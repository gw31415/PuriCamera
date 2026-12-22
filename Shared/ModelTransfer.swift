import Foundation
import ZIPFoundation

final class ModelTransfer {
  let id: UUID
  let hash: String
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
  func syncMissing(_ requested: String? = nil) {
    #if os(macOS)
      guard send != nil, catalogReady, transfer == nil,
        requested != nil || UserDefaults.standard.object(forKey: "syncModels") as? Bool != false,
        let file = files.first(where: { f in
          !f.bundled && !remoteIDs.contains(f.id)
            && (requested.map { $0 == f.id } ?? !failedModels.contains(f.id))
        })
      else { return }
      let t = ModelTransfer(file.id)
      transfer = t
      progress(t)
      DispatchQueue.global(qos: .utility).async {
        let result = Result { () throws -> FileHandle in
          try FileManager.default.zipItem(
            at: file.meta.deletingLastPathComponent(), to: t.url, shouldKeepParent: false)
          return try FileHandle(forReadingFrom: t.url)
        }
        work.async {
          guard self.transfer === t else { return }
          do {
            let stream = try result.get()
            t.total = try stream.seekToEnd()
            try stream.seek(toOffset: 0)
            t.stream = stream
            self.send?(Packet(kind: "modelStart", id: t.id, hash: t.hash, seq: t.total))
          } catch { self.failedTransfer(t, error.localizedDescription) }
        }
      }
    #endif
  }
  func receiveTransfer(_ p: Packet) {
    #if os(iOS)
      if p.kind == "modelStart" {
        guard transfer == nil, remoteIDs.contains(p.hash), p.seq > 0,
          !files.contains(where: { $0.id == p.hash })
        else {
          announce()
          send?(Packet(kind: "modelError", id: p.id))
          return
        }
        let t = ModelTransfer(p.hash, id: p.id)
        transfer = t
        t.total = p.seq
        do {
          try Data().write(to: t.url, options: .withoutOverwriting)
          t.stream = try FileHandle(forWritingTo: t.url)
          progress(t)
          send?(Packet(kind: "modelNext", id: t.id))
        } catch { failedTransfer(t, error.localizedDescription) }
        return
      }
    #endif
    guard let t = transfer, t.id == p.id else { return }
    if p.kind == "modelError" {
      failedTransfer(t, "相手側でモデルを同期できませんでした", notify: false)
      return
    }
    do {
      #if os(macOS)
        if p.kind == "modelDone", remoteIDs.contains(t.hash) {
          resetTransfer()
          syncMissing()
          return
        }
        guard p.kind == "modelNext", p.seq == t.offset, let stream = t.stream,
          let data = try stream.read(upToCount: 65536), !data.isEmpty
        else { throw Failure("モデルの送信に失敗しました") }
        send?(Packet(kind: "modelData", id: t.id, seq: t.offset, image: data))
        t.offset += UInt64(data.count)
        progress(t)
      #else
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
          work.async {
            guard self.transfer === t else {
              if case .success(let f) = result {
                try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
              }
              return
            }
            do {
              let f = try result.get()
              if self.files.contains(where: { $0.id == f.id }) {
                try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
              } else {
                self.files.append(f)
              }
              self.resetTransfer()
              self.publish()
              self.announce()
              self.send?(Packet(kind: "modelDone", id: t.id))
            } catch { self.failedTransfer(t, error.localizedDescription) }
          }
        }
      #endif
    } catch { failedTransfer(t, error.localizedDescription) }
  }
}
