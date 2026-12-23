import CryptoKit
import Foundation
import ImageIO

struct BackdropSet: Codable, Equatable {
  var images: [String] = []
  var selected: String?
  var revision: UInt64 = 0

  var valid: Bool {
    Set(images).count == images.count && images.allSatisfy(BackdropStore.validID)
      && (selected.map(images.contains) ?? true)
  }

  mutating func select(_ id: String?, replacing old: String? = nil) {
    if let id {
      let index = old.flatMap { images.firstIndex(of: $0) }
      if let old { images.removeAll { $0 == old } }
      if !images.contains(id) { images.insert(id, at: index ?? images.count) }
    }
    selected = id
  }

  mutating func remove(_ id: String) {
    images.removeAll { $0 == id }
    if selected == id { selected = nil }
  }
}

// Only cropped, metadata-free camera images are shared. Each model owns its own
// ordering and selection. Equal JPEGs share storage until the last reference goes away.
struct BackdropStore {
  static let directory = URL.applicationSupportDirectory.appending(path: "PuriCamera/Backgrounds")
  let root: URL
  private(set) var sets: [String: BackdropSet] = [:]
  private var index: URL { root.appending(path: "sets.json") }

  init(root: URL) throws {
    self.root = root
    if FileManager.default.fileExists(atPath: index.path) {
      sets = try JSONDecoder().decode([String: BackdropSet].self, from: Data(contentsOf: index))
      guard sets.values.allSatisfy(\.valid) else { throw Failure("背景一覧を読み込めませんでした") }
    }
  }

  static func validID(_ id: String) -> Bool {
    id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  static func key(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  func url(_ id: String) -> URL { root.appending(path: id + ".jpg") }
  func load(_ id: String) -> CameraBackground? {
    guard Self.validID(id), let data = try? Data(contentsOf: url(id)), Self.key(data) == id else { return nil }
    return CameraBackground(data)
  }
  @discardableResult func save(_ image: CameraBackground) throws -> String {
    let id = Self.key(image.data)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try image.data.write(to: url(id), options: .atomic)
    return id
  }
  mutating func commit(_ next: [String: BackdropSet]) throws {
    guard next.values.allSatisfy(\.valid) else { throw Failure("背景の選択を確認してください") }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try JSONEncoder().encode(next).write(to: index, options: .atomic)
    let obsolete = Set(sets.values.flatMap(\.images)).subtracting(next.values.flatMap(\.images))
    sets = next
    for id in obsolete { try? FileManager.default.removeItem(at: url(id)) }
  }
}

extension Studio {
  func openBackdrops() {
    do {
      var store = try BackdropStore(root: BackdropStore.directory)
      if store.sets.isEmpty, let image = CameraBackground.current, !current.model.isEmpty {
        let id = try store.save(image)
        let set = BackdropSet(images: [id], selected: id, revision: versions["background"] ?? 1)
        try store.commit(Dictionary(uniqueKeysWithValues: files.map { ($0.id, set) }))
        try CameraBackground.save(nil)
      }
      backdrops = store
      refreshBackdrops()
    } catch { report(error.localizedDescription) }
  }

  func refreshBackdrops() {
    guard let store = backdrops else { return }
    let id = store.sets[current.model]?.selected
    if id != renderedBackdrop || (id != nil && CameraBackground.current == nil) {
      CameraBackground.current = id.flatMap(store.load)
    } else if id == nil { CameraBackground.current = nil }
    renderedBackdrop = id
    cameraBackdropChanged?()
    let image = CameraBackground.current?.image
    DispatchQueue.main.async {
      self.background = image
      self.galleries = store.sets
      self.galleryUpdate &+= 1
    }
  }

  func editBackdrops(_ model: String, _ change: @escaping (inout BackdropSet, BackdropStore) throws -> Void) {
    work.async {
      do {
        guard var store = self.backdrops, self.files.contains(where: { $0.id == model })
        else { throw Failure("モデルと背景一覧を確認してください") }
        var sets = store.sets
        var set = sets[model] ?? BackdropSet()
        try change(&set, store)
        set.revision = max(UInt64(Date().timeIntervalSince1970 * 1_000_000) * 2,
                           (set.revision &+ 2) & ~1) | (self.schedulesModels ? 1 : 0)
        sets[model] = set
        try store.commit(sets)
        self.backdrops = store
        self.refreshBackdrops()
        self.announce()
      } catch { self.report(error.localizedDescription) }
    }
  }

  func mergeBackdrops(_ remote: [String: BackdropSet]) {
    guard var store = backdrops else { return }
    var sets = store.sets
    for (model, set) in remote where set.valid && set.revision > (sets[model]?.revision ?? 0)
      && (remoteIDs.contains(model) || set.images.isEmpty) {
      sets[model] = set
    }
    if sets != store.sets {
      do {
        try store.commit(sets)
        backdrops = store
        refreshBackdrops()
      } catch { report(error.localizedDescription); return }
    }
    let available = Set(remote.values.flatMap(\.images))
    let order = [sets[current.model]?.selected].compactMap { $0 } + sets.values.flatMap(\.images)
    var seen = Set<String>()
    missingBackdrops = order.filter {
      available.contains($0) && seen.insert($0).inserted && !FileManager.default.fileExists(atPath: store.url($0).path)
    }
    requestBackdrop()
  }

  private func requestBackdrop() {
    guard fetchingBackdrop == nil, !missingBackdrops.isEmpty else { return }
    let id = missingBackdrops.removeFirst()
    fetchingBackdrop = id
    send?(Packet(kind: "backgroundGet", hash: id))
  }

  func receiveBackdrop(_ packet: Packet) {
    guard let store = backdrops else { return }
    let id = packet.hash
    let known = store.sets.values.contains { $0.images.contains(id) }
    if packet.kind == "backgroundGet" {
      send?(Packet(kind: "backgroundData", hash: id, image: known ? store.load(id)?.data : nil))
    } else if fetchingBackdrop == id {
      fetchingBackdrop = nil
      missingBackdrops.removeAll { $0 == id }
      if known, let data = packet.image, BackdropStore.key(data) == id, let image = CameraBackground(data) {
        do {
          try store.save(image)
          refreshBackdrops()
        } catch { report(error.localizedDescription) }
      }
      requestBackdrop()
    }
  }
}
