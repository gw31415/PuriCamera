import CoreImage
import Foundation
import SwiftUI

struct Catalog: Codable {
  var profile: Profile
  var ids: [String]
  var manifests: [String: String]?
}
struct Change: Codable {
  let base: UUID
  let next: Profile
  /// Model the edit was made against. v0.1 sends none.
  var model: String?
}
extension Capabilities {
  static let local = Capabilities(outputs: Inference.outputs, channels: ExpressionChannel.all.map(\.id))
}
/// iPhone-only settings. Never included in a Profile or transport packet.
struct DeviceExpressionOptions: Equatable {
  var inference = InferenceOptions()
  var enabled = false
  var strength: Float = 1
}

final class Studio: ObservableObject {
  static let shared = Studio()
  // All mutable transport state is confined to work.
  var files: [ModelFile]
  var current: Profile
  var transfer: ModelTransfer?
  var failedModels = Set<String>()
  var catalogReady = false
  @Published var syncID: String?
  @Published var syncProgress = 0.0
  var remoteIDs = [String]()
  var remoteManifests = [String: String]()
  @Published var peerManifests = [String: String]()
  @Published var compatibility: String = ""
  private(set) var negotiated: Capabilities?
  func negotiate(_ peer: Capabilities?) {
    negotiated = Capabilities.local.negotiate(peer)
  }
  private var legacyRules: Bool { send != nil && negotiated?.supportsRules != true }
  /// Project for this connection only. Keep the full profile in storage and open drafts.
  func projected(_ profile: Profile) -> Profile {
    guard legacyRules else { return profile }
    var result = profile
    result.v2 = nil
    return result
  }
  private var session: UUID?
  private var order = InputOrder()
  private let legacySource = UUID()
  private var legacySequence: UInt64 = 0
  var allowsAudio: Bool { send == nil || (negotiated?.audio ?? 0) > 0 }
  private var peerAudio: Bool { send != nil && (negotiated?.audio ?? 0) > 0 }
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
  init(files: [ModelFile] = ModelFile.scan(), current: Profile = ProfileStore.load(.standard)) {
    self.files = files
    self.current = current
    if !files.contains(where: { $0.id == current.model && (try? PoseEngine($0)) != nil }) {
      self.current.model = files.first?.id ?? ""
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
    let manifests = remoteManifests
    let note =
      !linked
      ? ""
      : legacyRules
        ? "旧バージョンと接続中です。追加の表情設定は保持されます。"
        : negotiated?.audio == 0 ? "互換モードでは顔の動きだけを使います。" : ""
    preview.refresh(collection)
    DispatchQueue.main.async {
      self.peerManifests = manifests
      self.compatibility = note
      self.models = collection
      if let file = collection.first(where: { $0.id == snapshot.model }) {
        RigRecord.confirm(snapshot, file: file)
      }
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
  func attach(
    _ output: ((Packet) -> Void)?, session: UUID? = nil, peer: Capabilities? = nil
  ) {
    DispatchQueue.main.async { self.centerStatus(0) }
    resetTransfer()
    failedModels.removeAll()
    catalogReady = false
    send = output
    self.session = output == nil ? nil : session
    negotiate(output == nil ? nil : peer)
    if localWatching {
      watchID = UUID()
      order = InputOrder()
      preview.request = watchID
    }
    // A missing peer means standalone. A connected legacy peer supports no estimates.
    #if os(iOS)
      draftInference.reset()
      draftInference.configure(negotiated: output == nil ? nil : (negotiated?.outputs ?? [:]))
    #endif
    Inference.shared.reset()
    Inference.shared.configure(negotiated: output == nil ? nil : (negotiated?.outputs ?? [:]))
    remoteWatching = false
    remoteIDs = []
    remoteManifests = [:]
    if peerAudio, let session {
      Microphone.shared.attach(session: session, send: output)
    } else {
      Microphone.shared.attach(session: nil, send: nil)
    }
    if output != nil { announce() }
    #if os(macOS)
      if localWatching { send?(Packet(kind: "watch", id: watchID, seq: watchMode)) }
    #endif
    publish()
  }
  func announce() {
    let manifests = Dictionary(
      files.map { ($0.id, $0.manifest) }, uniquingKeysWith: { a, _ in a })
    let catalog = Catalog(
      profile: projected(current), ids: files.map(\.id),
      manifests: negotiated?.supportsManifests == true ? manifests : nil)
    if let bytes = try? JSONEncoder().encode(catalog) {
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
      remoteManifests = negotiated?.supportsManifests == true ? (other.manifests ?? [:]) : [:]
      catalogReady = true
      syncMissing()
      #if os(macOS)
        if files.contains(where: { $0.id == other.profile.model }) {
          var incoming = other.profile
          // An older iPhone cannot describe v2. Keep what this Mac already stored.
          if legacyRules || incoming.v2 == nil { incoming.v2 = current.v2 }
          adopt(incoming)
        } else {
          report("iPhoneと同じモデルを登録してください")
        }
      #endif
      publish()
    case "modify":
      #if os(iOS)
        guard let bytes = p.image, let change = try? JSONDecoder().decode(Change.self, from: bytes),
          change.base == current.revision, files.contains(where: { $0.id == change.next.model }),
          remoteIDs.contains(change.next.model),
          negotiated == nil || change.model == current.model,
          let next = legacyRules || change.next.v2 == nil
            ? ProfileStore.merge(current, legacy: change.next) : change.next
        else {
          send?(Packet(kind: "rejected"))
          announce()
          return
        }
        if !adopt(next) { send?(Packet(kind: "rejected")) }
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
        if let input = input(from: p) { preview.draw(input, projected(preview.profile)) }
      #endif
    default: break
    }
  }
  /// A preview sample as common input, or nil when it is stale or malformed.
  private func input(from p: Packet) -> InputFrame? {
    if let negotiated {
      guard let wire = p.input, wire.session == session, wire.model == current.model,
        wire.revision == current.revision,
        let frame = wire.frame(
          table: negotiated.channels,
          validate: { id, v in
            // Pitch is in Hz, unlike the normalized channels of the catalog.
            id == "audio.pitch"
              ? ((0...2000).contains(v) ? v : nil) : ExpressionChannel.validate(id, v)
          }),
        order.accept(wire)
      else { return nil }
      return frame
    }
    guard p.values.isEmpty || p.values.count == Channel.all.count else { return nil }
    let values = Dictionary(uniqueKeysWithValues: zip(Channel.all.map(\.id), p.values))
    legacySequence += 1
    let time = microseconds(now())
    return InputFrame(
      sessionID: legacySource, epoch: 0, sequence: legacySequence, captureTime: time,
      duration: 33_333, faceTime: values.isEmpty ? nil : time, values: values,
      confidence: values.mapValues { _ in 1 })
  }
  /// Audio state rides on active traffic only when the peer negotiated audio.
  func piggyback(_ packet: inout Packet) {
    if peerAudio { Microphone.shared.piggyback(&packet) }
  }
  func observe(_ packet: Packet) {
    if peerAudio { Microphone.shared.observe(packet) }
  }
  @discardableResult func adopt(_ profile: Profile, device: DeviceExpressionOptions? = nil) -> Bool {
    let p = ProfileStore.upgraded(profile)
    guard let f = files.first(where: { $0.id == p.model }) else { return false }
    var replacement: PoseEngine?
    if current.model != p.model {
      do {
        replacement = try PoseEngine(f)
      } catch {
        report(error.localizedDescription)
        return false
      }
    }
    #if os(iOS)
      if let device {
        guard Adaptation.shared.applyOptions(enabled: device.enabled, strength: device.strength)
        else { return false }
        Inference.shared.options = device.inference
        devicePreview = nil
        draftInference.reset()
        draftInference.options = InferenceOptions()
        DispatchQueue.main.async { ExpressionDraft.shared.confirm(device) }
      }
    #endif
    if let replacement { changed?(replacement) }
    current = p
    ProfileStore.save(p, .standard)
    return true
  }
  func apply(_ p: Profile, device: DeviceExpressionOptions? = nil) {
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
        if self.legacyRules && next.v2 != self.current.v2 {
          self.report("この設定は接続中のiPhoneでは使えません。iPhoneを更新してください")
          return
        }
        guard let send = self.send,
          let bytes = try? JSONEncoder().encode(
            Change(base: p.revision, next: self.projected(next), model: self.current.model))
        else {
          self.report("iPhoneに接続してから適用してください")
          return
        }
        send(Packet(kind: "modify", image: bytes))
      #else
        guard self.adopt(next, device: device) else {
          self.report("設定を適用できませんでした")
          return
        }
        self.publish()
        self.announce()
      #endif
    }
  }
  /// `manifest` is the copy the user saw when confirming.
  func deleteModel(_ id: String, manifest: String) {
    guard !pending else { return }
    pending = true
    work.async {
      do { try self.removeModel(id, manifest: manifest) } catch {
        self.report(error.localizedDescription)
      }
      self.publish()
      self.announce()
    }
  }
  /// Removes an imported model, on `work`. A selected model first gives way to the bundled one.
  /// Model sync is left as it is, so a Mac that syncs automatically may send the model again.
  func removeModel(_ id: String, manifest: String) throws {
    guard transfer == nil else { throw Failure("モデルの転送中は削除できません") }
    guard let file = files.first(where: { $0.id == id }), file.manifest == manifest else {
      throw Failure("モデルが変更されました。内容を確認して、もう一度操作してください")
    }
    guard !file.bundled else { throw Failure("内蔵モデルは削除できません") }
    let moved = try ModelFile.stageRemoval(of: file)
    if current.model == id {
      var next = current
      next.revision = UUID()
      next.model = files.first(where: \.bundled)?.id ?? ""
      guard adopt(next) else {
        for item in moved { try? FileManager.default.moveItem(at: item.holding, to: item.place) }
        throw Failure("内蔵モデルに切り替えられないため、削除しませんでした")
      }
    }
    files.removeAll { $0.id == id }
    for item in moved { try? FileManager.default.removeItem(at: item.holding) }
  }
  func install(_ url: URL) {
    importing = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let f = try ModelFile.install(url)
        work.async {
          do {
            if try self.registerModel(f) == .unchanged { self.report("このモデルは登録済みです") }
          } catch {
            try? FileManager.default.removeItem(at: f.meta.deletingLastPathComponent())
            self.report(error.localizedDescription)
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
  #if os(iOS)
    private var devicePreview: DeviceExpressionOptions?
    private let draftInference = Inference(defaults: nil)

    func resetCameraInference() {
      Inference.shared.reset()
      draftInference.reset()
    }

    var previewWantsVoiceShape: Bool {
      localWatching && devicePreview != nil && draftInference.wantsVoiceShape
    }

    /// Reuse the live microphone enrichment without changing microphone demand.
    func localInput(_ enriched: InputFrame, face: [String: Float]) -> InputFrame? {
      guard localWatching, let devicePreview else { return nil }
      var local = enriched
      local.values.merge(face) { _, raw in raw }
      Adaptation.shared.correct(
        &local, enabled: devicePreview.enabled, strength: devicePreview.strength)
      draftInference.process(&local)
      return local
    }
  #endif
  func sample(_ input: InputFrame, localOverride: InputFrame? = nil) {
    guard localWatching || remoteWatching else { return }

    if localWatching { preview.draw(localOverride ?? input, projected(preview.profile)) }
    guard remoteWatching, let send else { return }
    var packet = Packet(kind: "sample", id: remoteWatchID)
    if let negotiated, let session {
      packet.input = WireInput(
        input, session: session, model: current.model, revision: current.revision,
        table: negotiated.channels)
      piggyback(&packet)
    } else if Channel.all.contains(where: { input.values[$0.id] != nil }) {
      packet.values = Channel.all.map { input.values[$0.id] ?? ($0.eye ? 1 : 0) }
    }
    send(packet)
  }
  func watch(_ owner: UUID, _ draft: Profile?, device: DeviceExpressionOptions? = nil) {
    work.async {
      let previous = self.localWatching
      if let draft, let file = self.files.first(where: { $0.id == draft.model }) {
        if !previous {
          self.watchID = UUID()
          self.order = InputOrder()
        }
        self.preview.configure(owner, file, draft, request: self.watchID)
        self.localWatching = true
      } else {
        guard self.preview.owner == owner else { return }
        self.localWatching = false
        self.preview.close()
      }
      #if os(iOS)
        let options = self.localWatching ? device : nil
        if self.devicePreview != options {
          self.devicePreview = options
          self.draftInference.reset()
          self.draftInference.options = options?.inference ?? InferenceOptions()
        }
      #endif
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
  /// Changes whenever the drawn model does, so a GPU draw still in flight is dropped.
  private var generation = UUID()
  func refresh(_ files: [ModelFile]) {
    guard let owner, let file else { return }
    var draft = profile
    let next: ModelFile
    if let same = files.first(where: { $0.id == file.id }) {
      guard same.manifest != file.manifest else { return }
      next = same
    } else {
      // The previewed model was deleted.
      guard let fallback = files.first(where: \.bundled) else { return }
      next = fallback
      draft.model = fallback.id
    }
    configure(owner, next, draft, request: request)
  }
  func configure(_ id: UUID, _ f: ModelFile, _ draft: Profile, request: UUID) {
    if owner != id || profile.model != draft.model || file?.manifest != f.manifest {
      previewPose = try? PoseEngine(f)
      generation = UUID()
      gpu.async { self.renderer = nil }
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
    generation = UUID()
    DispatchQueue.main.async {
      self.image = nil
      self.value = [:]
    }
    gpu.async { self.renderer = nil }
  }
  func draw(_ input: InputFrame, _ profile: Profile) {
    guard let owner, let file, let engine = previewPose else { return }
    let values = engine.values(input, profile)
    guard !busy else { return }
    busy = true
    let ticket = request, drawn = generation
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
        guard self.owner == owner, self.request == ticket, self.generation == drawn else { return }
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
