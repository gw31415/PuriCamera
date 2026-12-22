import CoreImage
import Foundation
import SwiftUI

struct Catalog: Codable {
  var profile: Profile
  var ids: [String]
}
struct Change: Codable {
  let base: UUID
  let next: Profile
}
final class Studio: ObservableObject {
  static let shared = Studio()
  // All mutable transport state is confined to work.
  var files = ModelFile.scan()
  var current: Profile
  var transfer: ModelTransfer?
  var failedModels = Set<String>()
  var catalogReady = false
  @Published var syncID: String?
  @Published var syncProgress = 0.0
  var remoteIDs = [String]()
  var send: ((Packet) -> Void)?
  var demand: ((Bool) -> Void)?
  var changed: ((PoseEngine) -> Void)?
  var remoteWatching = false
  var localWatching = false
  var watchID = UUID(), remoteWatchID = UUID()
  @Published var centerLabel = "正面を再設定"
  @Published var centerBusy = false
  private var centerToken = UUID()
  func recenter() {
    guard connected, !centerBusy else { return }
    centerStatus(1)
    work.async { self.send?(Packet(kind: "recenter")) }
  }
  private func centerStatus(_ status: UInt64) {
    let token = UUID()
    centerToken = token
    centerBusy = status == 1
    centerLabel = centerBusy ? "正面を確認中" : status == 2 ? "顔を検出できません・再試行" : "正面を再設定"
    if centerBusy {
      DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
        if self.centerToken == token { self.centerStatus(2) }
      }
    }
  }
  @Published var editorOwner: UUID?

  @Published var models = [ModelFile]()
  @Published var selection = Profile()
  @Published var parameters = [Parameter]()
  @Published var peer = [String]()
  @Published var connected = false
  @Published var issue = ""
  @Published var importing = false
  @Published var pending = false
  private init() {
    current =
      UserDefaults.standard.data(forKey: "profile.v1").flatMap {
        try? JSONDecoder().decode(Profile.self, from: $0)
      } ?? Profile()
    if !files.contains(where: { $0.id == current.model && (try? PoseEngine($0)) != nil }) {
      current.model = files.first?.id ?? ""
    }
    publish()
  }
  var file: ModelFile? { files.first { $0.id == current.model } }
  var previewAvailable: Bool {
    #if os(iOS)
      return selected != nil
    #else
      return connected
    #endif
  }
  func canPreviewModel(_ id: String) -> Bool {
    #if os(iOS)
      if !connected { return true }
    #endif
    return peer.contains(id)
  }
  var selected: ModelFile? { models.first { $0.id == selection.model } }
  func report(_ s: String) {
    DispatchQueue.main.async {
      self.pending = false
      self.issue = s
    }
  }
  func publish() {
    let snapshot = current
    let collection = files
    let ids = remoteIDs
    let linked = send != nil
    let rows = file.flatMap { try? Avatar($0).parameters } ?? []
    DispatchQueue.main.async {
      self.models = collection
      self.selection = snapshot
      self.peer = ids
      self.connected = linked
      self.parameters = rows
      #if os(macOS)
        FloatingPreview.shared.sync()
      #endif
      self.pending = false
    }
  }
  private var watchMode: UInt64 { localWatching ? 1 : 0 }
  func attach(_ output: ((Packet) -> Void)?) {
    DispatchQueue.main.async { self.centerStatus(0) }
    resetTransfer()
    failedModels.removeAll()
    catalogReady = false
    send = output
    remoteWatching = false
    remoteIDs = []
    if output != nil { announce() }
    #if os(macOS)
      if localWatching { send?(Packet(kind: "watch", id: watchID, seq: watchMode)) }
    #endif
    publish()
  }
  func announce() {
    if let bytes = try? JSONEncoder().encode(Catalog(profile: current, ids: files.map(\.id))) {
      send?(Packet(kind: "studio", image: bytes))
    }
  }
  func receive(_ p: Packet) {
    if p.kind.hasPrefix("model") {
      receiveTransfer(p)
      return
    }
    switch p.kind {
    case "centerStatus": DispatchQueue.main.async { self.centerStatus(p.seq) }
    case "studio":
      guard let bytes = p.image, let other = try? JSONDecoder().decode(Catalog.self, from: bytes)
      else { return }
      remoteIDs = other.ids
      catalogReady = true
      syncMissing()
      #if os(macOS)
        if files.contains(where: { $0.id == other.profile.model }) {
          adopt(other.profile)
        } else {
          report("iPhoneと同じモデルを登録してください")
        }
      #endif
      publish()
    case "modify":
      #if os(iOS)
        guard let bytes = p.image, let change = try? JSONDecoder().decode(Change.self, from: bytes),
          change.base == current.revision, files.contains(where: { $0.id == change.next.model }),
          remoteIDs.contains(change.next.model)
        else {
          send?(Packet(kind: "rejected"))
          announce()
          return
        }
        if !adopt(change.next) { send?(Packet(kind: "rejected")) }
        publish()
        announce()
      #endif
    case "rejected": report("設定が更新されました。もう一度お試しください")
    case "watch":
      #if os(iOS)
        remoteWatchID = p.id
        remoteWatching = p.seq != 0
        demand?(localWatching || remoteWatching)
      #endif
    case "sample":
      #if os(macOS)
        guard p.id == watchID, localWatching else { return }
        if p.values.isEmpty {
          preview.draw([:])
          return
        }
        guard p.values.count == Channel.all.count else { return }
        let latest = Dictionary(uniqueKeysWithValues: zip(Channel.all.map(\.id), p.values))
        preview.draw(latest)
      #endif
    default: break
    }
  }
  @discardableResult func adopt(_ p: Profile) -> Bool {
    guard let f = files.first(where: { $0.id == p.model }) else { return false }
    if current.model != p.model {
      do {
        let engine = try PoseEngine(f)
        changed?(engine)
      } catch {
        report(error.localizedDescription)
        return false
      }
    }
    current = p
    if let bytes = try? JSONEncoder().encode(p) {
      UserDefaults.standard.set(bytes, forKey: "profile.v1")
    }
    return true
  }
  func apply(_ p: Profile) {
    guard !pending else { return }
    pending = true
    work.async {
      guard self.current.revision == p.revision else {
        self.report("設定が変更されています。開き直してください")
        return
      }
      var next = p
      next.revision = UUID()
      let recovery = self.send == nil && self.files.contains { $0.id == next.model }
      if next.model != self.current.model && !recovery && !self.remoteIDs.contains(next.model) {
        self.report("両端末で同じモデルを登録してから切り替えてください")
        return
      }
      #if os(macOS)
        guard let send = self.send,
          let bytes = try? JSONEncoder().encode(Change(base: p.revision, next: next))
        else {
          self.report("iPhoneに接続してから適用してください")
          return
        }
        send(Packet(kind: "modify", image: bytes))
      #else
        self.adopt(next)
        self.publish()
        self.announce()
      #endif
    }
  }
  func install(_ url: URL) {
    importing = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let f = try ModelFile.install(url)
        work.async {
          if !self.files.contains(where: { $0.id == f.id }) {
            self.files.append(f)
          } else {
            self.report("このモデルは登録済みです")
            try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
          }
          self.publish()
          self.announce()
          self.syncMissing()
        }
      } catch { self.report(error.localizedDescription) }
      DispatchQueue.main.async { self.importing = false }
    }
  }
  let preview = PreviewEngine()
  func sample(_ raw: [String: Float]) {
    guard localWatching || remoteWatching else { return }

    if localWatching { preview.draw(raw) }
    if remoteWatching {
      send?(
        Packet(
          kind: "sample", id: remoteWatchID,
          values: raw.isEmpty ? [] : Channel.all.map { raw[$0.id] ?? ($0.eye ? 1 : 0) }))
    }
  }
  func watch(_ owner: UUID, _ draft: Profile?) {
    work.async {
      let previous = self.localWatching
      if let draft, let file = self.files.first(where: { $0.id == draft.model }) {
        if !previous { self.watchID = UUID() }
        self.preview.configure(owner, file, draft, request: self.watchID)
        self.localWatching = true
      } else {
        guard self.preview.owner == owner else { return }
        self.localWatching = false
        self.preview.close()
      }
      #if os(macOS)
        if previous != self.localWatching {
          self.send?(Packet(kind: "watch", id: self.watchID, seq: self.watchMode))
        }
      #else
        self.demand?(self.localWatching || self.remoteWatching)
      #endif
    }
  }
}
final class PreviewEngine: ObservableObject {
  @Published var image: CGImage?
  @Published var value = [String: Float]()
  let gpu = DispatchQueue(label: "puri.preview", qos: .userInitiated)
  let context = CIContext()
  var owner: UUID?, file: ModelFile?, profile = Profile(), busy = false
  var request = UUID()
  var previewPose: PoseEngine?
  var renderer: Renderer?
  func configure(_ id: UUID, _ f: ModelFile, _ draft: Profile, request: UUID) {
    if owner != id || profile.model != draft.model {
      previewPose = try? PoseEngine(f)
      DispatchQueue.main.async {
        self.image = nil
        self.value = [:]
      }
    }
    owner = id
    file = f
    profile = draft
    self.request = request
  }
  func close() {
    owner = nil
    file = nil
    previewPose = nil
    DispatchQueue.main.async {
      self.image = nil
      self.value = [:]
    }
    gpu.async { self.renderer = nil }
  }
  func draw(_ raw: [String: Float]) {
    guard let owner, let file, let engine = previewPose else { return }
    let values = engine.values(raw, profile)
    guard !busy else { return }
    busy = true
    let ticket = request
    gpu.async {
      let result: (CGImage, [String: Float])? = autoreleasepool {
        if self.renderer?.avatar.fingerprint != file.id {
          self.renderer = try? Renderer(Avatar(file), preview: true)
        }
        guard let buffer = self.renderer?.draw(values) else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let cg = self.context.createCGImage(ci, from: ci.extent) else { return nil }
        return (cg, engine.avatar.ids.mapValues { values[$0] })
      }
      work.async {
        self.busy = false
        guard self.owner == owner, self.request == ticket else { return }
        if let result {
          DispatchQueue.main.async {
            self.image = result.0
            self.value = result.1
          }
        } else {
          Studio.shared.report("プレビューを生成できません")
          Studio.shared.watch(owner, nil)
          return
        }
      }
    }
  }
}
