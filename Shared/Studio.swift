import CoreImage
import Foundation
import SwiftUI

struct Catalog: Codable {
  var profile: Profile
  var ids: [String]
  var manifests: [String: String]?
  var sync: LibrarySync?
}
struct Change: Codable {
  let base: UUID
  let next: Profile
  /// Model the edit was made against. v0.1 sends none.
  var model: String?
}
extension Capabilities {
  static let local = Capabilities(
    extras: 2, outputs: Inference.outputs, channels: ExpressionChannel.all.map(\.id))
}
/// Applied separately from model parameters.
struct DeviceExpressionOptions: Equatable {
  var inference = InferenceOptions()
  var enabled = false
  var strength: Float = 1
}

final class Studio: ObservableObject {
  static let shared: Studio = {
    let studio = Studio()
    studio.versions =
      UserDefaults.standard.dictionary(forKey: "library.sync.v1") as? [String: UInt64] ?? [:]
    studio.background = CameraBackground.current?.image
    return studio
  }()
  // All mutable transport state is confined to work.
  var files: [ModelFile]
  var current: Profile
  var transfer: ModelTransfer?
  var failedModels = Set<String>()
  var catalogReady = false
  #if os(macOS)
    var schedulesModels = true
  #else
    var schedulesModels = false
  #endif
  var versions = [String: UInt64]()
  var remoteCatalog: Catalog?
  var sentBackground: UInt64?
  @Published var background: CGImage?
  @Published var backgroundBusy = false

  func setBackground(url: URL? = nil, data: Data? = nil) {
    guard !backgroundBusy else { return }
    backgroundBusy = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let access = url?.startAccessingSecurityScopedResource() == true
        defer { if access { url?.stopAccessingSecurityScopedResource() } }
        let bytes = try url.map { try Data(contentsOf: $0, options: .mappedIfSafe) } ?? data
        let image = try bytes.map(CameraBackground.prepare)
        work.async {
          do {
            try self.storeBackground(image)
            self.mark("background", deleted: image == nil)
            self.announce()
          } catch { self.report(error.localizedDescription) }
          DispatchQueue.main.async { self.backgroundBusy = false }
        }
      } catch {
        self.report(error.localizedDescription)
        DispatchQueue.main.async { self.backgroundBusy = false }
      }
    }
  }
  func storeBackground(_ image: CameraBackground?) throws {
    try CameraBackground.save(image)
    CameraBackground.current = image
    DispatchQueue.main.async { self.background = image?.image }
  }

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
    if !connected { return true }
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
    remoteCatalog = nil
    sentBackground = nil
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
    var catalog = Catalog(
      profile: projected(current), ids: files.map(\.id),
      manifests: negotiated?.supportsManifests == true ? manifests : nil)
    if (negotiated?.extras ?? 0) >= 2 {
      catalog.sync = syncSnapshot()
    }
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
      if let sync = other.sync, (negotiated?.extras ?? 0) >= 2 {
        remoteCatalog = other
        reconcileLibrary(sync)
        syncMissing()
        publish()
        return
      }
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
  @discardableResult func adopt(_ profile: Profile, device: DeviceExpressionOptions? = nil) -> Bool
  {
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
    if let device {
      guard Adaptation.shared.applyOptions(enabled: device.enabled, strength: device.strength)
      else { return false }
      Inference.shared.options = device.inference
      #if os(iOS)
        devicePreview = nil
        draftInference.reset()
        draftInference.options = InferenceOptions()
      #endif
      DispatchQueue.main.async { ExpressionDraft.shared.confirm(device) }
    }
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
      if self.send == nil || (self.negotiated?.extras ?? 0) >= 2 {
        guard self.adopt(next, device: device) else {
          self.report("設定を適用できませんでした")
          return
        }
        self.mark("profile")
        if device != nil { self.mark("personal") }
        self.publish()
        self.announce()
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
      do {
        let selected = self.current.model == id
        try self.removeModel(id, manifest: manifest)
        self.mark(id, deleted: true)
        if selected { self.mark("profile") }
      } catch {
        self.report(error.localizedDescription)
      }
      self.publish()
      self.announce()
    }
  }
  /// Removes an imported model, on `work`. A selected model first gives way to the bundled one.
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
            if try self.registerModel(f) == .unchanged {
              self.report("このモデルは登録済みです")
            } else {
              self.mark(f.id)
            }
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
    let ticket = request
    let drawn = generation
    let background = CameraBackground.current
    gpu.async {
      let result: (CGImage, [String: Float])? = autoreleasepool {
        if self.renderer?.avatar.fingerprint != file.id {
          self.renderer = try? Renderer(Avatar(file), preview: true)
        }
        guard let buffer = self.renderer?.draw(values, background: background) else { return nil }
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

// Each asset has its own revision. Only an explicit removal creates a tombstone.
// Unversioned installations seed both catalogs before the first reconciliation.
struct LibrarySync: Codable {
  var versions: [String: UInt64]
  var deleted: Set<String>
  var background: Data?
  var calibration: Data?
  var inference: InferenceOptions
  var voices: [String: Data]
}

extension Studio {
  func persistVersions() {
    if self === Studio.shared {
      UserDefaults.standard.set(versions, forKey: "library.sync.v1")
    }
  }

  func mark(_ key: String, deleted: Bool = false) {
    // Reserve the low bit for the author to break ties between simultaneous edits.
    let time = UInt64(Date().timeIntervalSince1970 * 1_000_000) * 2
    versions[key] = max(time, ((versions[key] ?? 0) &+ 2) & ~1) | (schedulesModels ? 1 : 0)
    versions["removed." + key] = deleted ? 1 : nil
    persistVersions()
  }

  func syncSnapshot() -> LibrarySync {
    let voices = AudioCapture.shared.store.snapshot()
    for id in voices.keys where versions["mic." + id] == nil { versions["mic." + id] = 1 }
    #if os(iOS)
      let initialProfile: UInt64 = 2
      let initialModel: UInt64 = 1
    #else
      let initialProfile: UInt64 = 1
      let initialModel: UInt64 = 2
    #endif
    for key in ["profile", "personal"] where versions[key] == nil { versions[key] = initialProfile }
    for file in files where !file.bundled && versions[file.id] == nil {
      versions[file.id] = initialModel
    }
    let revision = versions["background"] ?? 0
    let data = revision == sentBackground ? nil : CameraBackground.current?.data
    sentBackground = revision
    let removed = Set(
      versions.keys.filter { $0.hasPrefix("removed.") }.map { String($0.dropFirst(8)) })
    return LibrarySync(
      versions: versions, deleted: removed, background: data,
      calibration: Adaptation.shared.snapshot, inference: Inference.shared.options, voices: voices)
  }

  func reconcileLibrary(_ sync: LibrarySync) {
    guard let remoteCatalog else { return }
    func newer(_ key: String) -> Bool { (sync.versions[key] ?? 0) > (versions[key] ?? 0) }
    func accept(_ key: String) {
      versions[key] = sync.versions[key]
      versions["removed." + key] = sync.deleted.contains(key) ? 1 : nil
    }
    var changed = false
    if transfer == nil {
      for id in sync.deleted
      where newer(id) && !remoteIDs.contains(id)
        && !id.hasPrefix("mic.") && id != "background" && id != "personal" && id != "profile"
      {
        do {
          if let file = files.first(where: { $0.id == id }) {
            try removeModel(id, manifest: file.manifest)
            changed = true
          }
          accept(id)
        } catch { report(error.localizedDescription) }
      }
    }
    for file in files
    where !file.bundled && newer(file.id)
      && remoteManifests[file.id] == file.manifest
    { accept(file.id) }
    if newer("profile"), files.contains(where: { $0.id == remoteCatalog.profile.model }),
      adopt(remoteCatalog.profile)
    {
      accept("profile")
    }
    if newer("background") {
      do {
        if sync.deleted.contains("background") {
          try storeBackground(nil)
          accept("background")
        } else if let bytes = sync.background, let image = CameraBackground(bytes) {
          try storeBackground(image)
          accept("background")
        }
        sentBackground = versions["background"]
      } catch { report(error.localizedDescription) }
    }
    if newer("personal"), let calibration = sync.calibration {
      guard Adaptation.shared.receive(calibration) else {
        report("個人校正を保存できませんでした")
        persistVersions()
        if changed { announce() }
        return
      }
      Inference.shared.options = sync.inference
      let state = Adaptation.shared.state
      let options = DeviceExpressionOptions(
        inference: sync.inference,
        enabled: state.enabled, strength: state.strength)
      DispatchQueue.main.async { ExpressionDraft.shared.receive(options) }
      accept("personal")
    }
    let updates = sync.voices.filter { newer("mic." + $0.key) }
    let removals = Set(
      sync.deleted.filter { $0.hasPrefix("mic.") && newer($0) }.map { String($0.dropFirst(4)) })
    if !updates.isEmpty || !removals.isEmpty {
      if AudioCapture.shared.store.merge(updates, removing: removals) {
        for id in Set(updates.keys).union(removals) { accept("mic." + id) }
        AudioCapture.shared.reloadLearning()
      } else {
        report("マイクの学習結果を同期できませんでした")
      }
    }
    persistVersions()
    if changed { announce() }
  }
}
