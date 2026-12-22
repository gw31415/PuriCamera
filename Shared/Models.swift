import CryptoKit
import Darwin
import Foundation
import ImageIO
import ZIPFoundation

struct Parameter: Identifiable {
  let id, name, group: String
  let low, base, high: Float
}

/// A parameter axis read from MOC3, in model order.
struct ModelAxis: Equatable {
  let id: String
  let low, base, high: Float
}

/// One element of a reference list in model3.json or an attached file. A malformed element
/// decodes to nil instead of failing its siblings, so one broken entry never hides the rest.
struct ModelElement<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: Decoder) { value = try? Value(from: decoder) }
}

struct ModelFile: Identifiable {
  /// Expression and motion files are optional data from untrusted models, so their count and
  /// size are bounded separately from the moc, texture and archive limits in `init` and `install`.
  static let extraLimit = 16 << 20, totalExtraLimit = 64 << 20
  static let expressionLimit = 64, motionLimit = 128

  enum Registration { case added, replaced, unchanged }

  struct Document: Decodable {
    struct References: Decodable {
      struct Expression: Decodable { let Name: String?; let File: String }
      struct Motion: Decodable { let File: String; let FadeInTime, FadeOutTime: Double? }
      let Moc: String
      let Textures: [String]
      let Physics, DisplayInfo: String?
      let Expressions: ModelElement<[ModelElement<Expression>]>?
      /// Motion group name to its list of entries.
      typealias MotionGroups = [String: ModelElement<[ModelElement<Motion>]>]
      let Motions: ModelElement<MotionGroups>?
    }
    let FileReferences: References
  }
  struct Display: Decodable {
    struct Entry: Decodable {
      let Id: String
      let Name, GroupId: String?
    }
    let Parameters, ParameterGroups: [Entry]?
  }
  /// An expression or motion file referenced by model3.json that passed path and size validation.
  struct Extra: Equatable {
    enum Kind: String { case expression, motion }
    let kind: Kind
    /// Path as written in model3.json. It is also the name used inside the library and archives.
    let name: String
    /// Expression `Name` or "group.index" for motions, made unique within the model.
    let title: String
    let group: String
    let url: URL
    let fadeIn, fadeOut: Double?
  }
  /// Test overrides. Production keeps the defaults.
  struct Environment {
    var library: URL?
    var verifyRendering: (Avatar) throws -> Void = { avatar in
      guard try Renderer(avatar).draw(avatar.base) != nil else { throw Failure("モデルを描画できません") }
    }
  }
  static var environment = Environment()

  let id, name: String
  let meta: URL
  let moc: Data
  let textures: [URL]
  let physics: URL?
  /// The display info file, only when it passed validation.
  let display: URL?
  let labels: [String: Display.Entry]
  /// Digest over the attached files that `id` does not cover: display info, expressions and
  /// motions. Equal identifiers with different manifests describe the same model with
  /// different extras. It is derived only from files that were bundled, so both devices agree.
  let manifest: String
  let axes: [ModelAxis]
  let extras: [Extra]
  let actionSet: ModelActionSet?
  var actionIDs: [String] { actionSet?.actions.map(\.id) ?? [] }
  /// Reasons in Japanese for expressions and motions that were skipped in part or whole.
  var actionIssues: [String] { actionSet?.issues ?? [] }

  static var standard: URL {
    Bundle.main.resourceURL!.appendingPathComponent("ArchChan/arch chan model0.model3.json")
  }
  var bundled: Bool { meta.path.hasPrefix(Bundle.main.bundleURL.path + "/") }
  static var library: URL {
    environment.library
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PuriCamera/Models", isDirectory: true)
  }
  init(_ url: URL) throws {
    let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
    func file(_ name: String) throws -> URL {
      guard !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else {
        throw Failure("モデルの相対パスが不正です")
      }
      let f = folder.appendingPathComponent(name).standardizedFileURL.resolvingSymlinksInPath()
      let r = try f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard f.path.hasPrefix(folder.path + "/"), r.isRegularFile == true,
        (r.fileSize ?? 0) < 100_000_000
      else { throw Failure("参照ファイルを確認してください") }
      return f
    }
    enum Problem: Error { case path, missing, size }
    func attached(_ name: String) -> Result<(URL, Int), Problem> {
      guard !name.isEmpty, !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else {
        return .failure(.path)
      }
      let f = folder.appendingPathComponent(name).standardizedFileURL.resolvingSymlinksInPath()
      guard f.path.hasPrefix(folder.path + "/"),
        let r = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        r.isRegularFile == true, let size = r.fileSize
      else { return .failure(.missing) }
      guard size <= Self.extraLimit else { return .failure(.size) }
      return .success((f, size))
    }
    meta = url
    let data = try Data(contentsOf: file(url.lastPathComponent))
    let refs = try JSONDecoder().decode(Document.self, from: data).FileReferences
    guard (1...16).contains(refs.Textures.count) else { throw Failure("テクスチャの枚数に対応していません") }
    moc = try Data(contentsOf: file(refs.Moc))
    guard moc.count > 64, moc.starts(with: Data("MOC3".utf8)) else { throw Failure("moc3 が不正です") }
    textures = try refs.Textures.map(file)
    physics = try refs.Physics.map(file)
    var digest = SHA256()
    digest.update(data: data)
    digest.update(data: moc)
    if let physics { digest.update(data: try Data(contentsOf: physics)) }
    var pixels = 0
    for f in textures {
      guard let source = CGImageSourceCreateWithURL(f as CFURL, nil),
        let attrs = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let w = attrs[kCGImagePropertyPixelWidth] as? Int,
        let h = attrs[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(w),
        (1...8192).contains(h)
      else { throw Failure("テクスチャを読み込めません") }
      pixels += w * h
      guard pixels <= 67_108_864 else { throw Failure("テクスチャの合計サイズが大きすぎます") }
      digest.update(data: try Data(contentsOf: f))
    }
    // The identifier stays exactly as in v0.1: extras are tracked by the separate manifest.
    id = Data(digest.finalize()).base64EncodedString()
    let title = url.lastPathComponent.replacingOccurrences(of: ".model3.json", with: "")
    name =
      url == Self.standard
      ? "Arch-chan"
      : ((try? String(contentsOf: folder.appendingPathComponent(".title"), encoding: .utf8))
        ?? title)

    // Attached files. A file that fails validation is skipped and reported; the model still loads.
    var parts = [(String, Data)]()
    var issues = [String]()
    var display: URL?
    if let name = refs.DisplayInfo, case .success(let found) = attached(name),
      let bytes = try? Data(contentsOf: found.0)
    {
      display = found.0
      parts.append(("display/\(name)", bytes))
    }
    self.display = display
    var extras = [Extra]()
    var sources = [(extra: Extra, data: Data)]()
    var total = 0, used = Set<String>()
    func attach(
      _ kind: Extra.Kind, _ name: String, title: String, group: String = "",
      fadeIn: Double? = nil, fadeOut: Double? = nil
    ) {
      switch attached(name) {
      case .failure(.path): issues.append("\(name): 参照先が不正です")
      case .failure(.missing): issues.append("\(name): ファイルを確認できません")
      case .failure(.size): issues.append("\(name): サイズが上限を超えています")
      case .success(let found):
        guard total + found.1 <= Self.totalExtraLimit else {
          issues.append("\(name): 付属ファイルの合計サイズが上限を超えています")
          return
        }
        guard let bytes = try? Data(contentsOf: found.0) else {
          issues.append("\(name): ファイルを確認できません")
          return
        }
        total += bytes.count
        var unique = title, n = 2
        while used.contains(unique) {
          unique = "\(title) (\(n))"
          n += 1
        }
        used.insert(unique)
        let extra = Extra(
          kind: kind, name: name, title: unique, group: group, url: found.0, fadeIn: fadeIn,
          fadeOut: fadeOut)
        extras.append(extra)
        sources.append((extra, bytes))
        parts.append(("\(kind.rawValue)/\(group)/\(extras.count)/\(name)", bytes))
      }
    }
    for (i, entry) in (refs.Expressions?.value ?? []).enumerated() {
      guard i < Self.expressionLimit else {
        issues.append("表情の数が上限（\(Self.expressionLimit)）を超えたため、残りは読み込みません")
        break
      }
      guard let e = entry.value else {
        issues.append("Expressions[\(i)]: 参照内容が不正です")
        continue
      }
      let stem = (e.File.split(separator: "/").last.map(String.init) ?? e.File)
        .replacingOccurrences(of: ".exp3.json", with: "")
      attach(.expression, e.File, title: e.Name.flatMap { $0.isEmpty ? nil : $0 } ?? stem)
    }
    var count = 0, full = false
    for (group, list) in (refs.Motions?.value ?? [:]).sorted(by: { $0.key < $1.key }) {
      if full { break }
      for (i, entry) in (list.value ?? []).enumerated() {
        guard count < Self.motionLimit else {
          issues.append("モーションの数が上限（\(Self.motionLimit)）を超えたため、残りは読み込みません")
          full = true
          break
        }
        guard let m = entry.value else {
          issues.append("Motions/\(group)[\(i)]: 参照内容が不正です")
          continue
        }
        attach(
          .motion, m.File, title: "\(group).\(i)", group: group, fadeIn: m.FadeInTime,
          fadeOut: m.FadeOutTime)
        count += 1
      }
    }
    axes = Self.readAxes(moc)
    if sources.isEmpty {
      actionSet = nil
    } else {
      let known = Set(axes.map(\.id))
      actionSet = ModelActionSet(sources, known: known, issues: &issues)
    }
    self.extras = extras
    manifest = Self.manifest(parts)

    var map = [String: Display.Entry]()
    if let display,
      let d = try? JSONDecoder().decode(Display.self, from: Data(contentsOf: display))
    {
      for e in (d.Parameters ?? []) + (d.ParameterGroups ?? []) { map[e.Id] = e }
    }
    labels = map
  }

  /// Stable digest over the attached files that are actually bundled with a model.
  static func manifest(_ parts: [(String, Data)]) -> String {
    var digest = SHA256()
    digest.update(data: Data("PuriCamera/attached/v1".utf8))
    for (key, bytes) in parts.sorted(by: { $0.0 < $1.0 }) {
      var n = UInt32(key.utf8.count).bigEndian, m = UInt64(bytes.count).bigEndian
      withUnsafeBytes(of: &n) { digest.update(data: Data($0)) }
      digest.update(data: Data(key.utf8))
      withUnsafeBytes(of: &m) { digest.update(data: Data($0)) }
      digest.update(data: bytes)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Parameter identifiers with their ranges, read once from the moc without keeping a model alive.
  static func readAxes(_ moc: Data) -> [ModelAxis] {
    guard moc.count > 0 else { return [] }
    let buffer = Arena(moc.count)
    moc.copyBytes(to: buffer.bytes.assumingMemoryBound(to: UInt8.self), count: moc.count)
    guard csmHasMocConsistency(buffer.bytes, UInt32(moc.count)) != 0,
      let m = csmReviveMocInPlace(buffer.bytes, UInt32(moc.count))
    else { return [] }
    let size = csmGetSizeofModel(m)
    guard size > 0 else { return [] }
    let memory = Arena(Int(size))
    guard let model = csmInitializeModelInPlace(m, memory.bytes, size) else { return [] }
    let count = Int(csmGetParameterCount(model))
    guard count > 0, count <= 4096 else { return [] }
    let ids = csmGetParameterIds(model)!, lows = csmGetParameterMinimumValues(model)!
    let highs = csmGetParameterMaximumValues(model)!, defaults = csmGetParameterDefaultValues(model)!
    return (0..<count).map { i in
      ModelAxis(id: String(cString: ids[i]!), low: lows[i], base: defaults[i], high: highs[i])
    }
  }

  static func scan() -> [ModelFile] {
    let fm = FileManager.default
    var list = [standard]
    for dir
      in (try? fm.contentsOfDirectory(
        at: library, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    { list.append(dir.appendingPathComponent("model.model3.json")) }
    var result = [ModelFile]()
    for url in list {
      if let f = try? ModelFile(url), !result.contains(where: { $0.id == f.id }) {
        result.append(f)
      }
    }
    return result
  }
  /// Removes stage and rollback directories that an interrupted process left behind for over a day.
  /// Younger ones may belong to an import that is still running.
  static func removeAbandoned() {
    for dir
      in (try? FileManager.default.contentsOfDirectory(
        at: library, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
        options: [])) ?? []
    {
      guard dir.lastPathComponent.hasPrefix("."),
        let r = try? dir.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
        r.isDirectory == true, let date = r.contentModificationDate,
        Date().timeIntervalSince(date) > 86_400
      else { continue }
      try? FileManager.default.removeItem(at: dir)
    }
  }
  static func install(_ source: URL, expected: String? = nil) throws -> ModelFile {
    let access = source.startAccessingSecurityScopedResource()
    defer { if access { source.stopAccessingSecurityScopedResource() } }
    let fm = FileManager.default
    try fm.createDirectory(at: library, withIntermediateDirectories: true)
    removeAbandoned()
    let stage = library.appendingPathComponent("." + UUID().uuidString)
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stage) }
    var dir = source
    if source.pathExtension.lowercased() == "zip" {
      let zip = try Archive(url: source, accessMode: .read)
      var total: UInt64 = 0
      for (i, e) in zip.enumerated() {
        guard i < 2048, e.type != .symlink, !e.path.hasPrefix("/"),
          !e.path.split(separator: "/").contains(".."), e.uncompressedSize <= 256_000_000 - total
        else { throw Failure("ZIP の内容またはサイズが非対応です") }
        total += e.uncompressedSize
      }
      dir = stage.appendingPathComponent("unpacked")
      try fm.unzipItem(at: source, to: dir)
    }
    guard
      let en = fm.enumerator(
        at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles)
    else { throw Failure("フォルダを開けません") }
    var files = [URL]()
    for case let u as URL in en {
      if try u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
        throw Failure("リンクを含むフォルダは登録できません")
      }
      if u.lastPathComponent.hasSuffix(".model3.json") { files.append(u) }
    }
    guard files.count == 1, let url = files.first else {
      throw Failure("model3.json が1つ入ったフォルダを選択してください")
    }
    let f = try ModelFile(url)
    let refs = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url)).FileReferences
    let dest = stage.appendingPathComponent("validated")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    // Only files the model references are copied, from their validated locations. Audio, scripts
    // or other unreferenced content in the source never reaches the library or a transfer.
    var resolved = Dictionary(f.extras.map { ($0.name, $0.url) }, uniquingKeysWith: { a, _ in a })
    var names = [refs.Moc] + refs.Textures + [refs.Physics].compactMap { $0 } + f.extras.map(\.name)
    if let name = refs.DisplayInfo, let display = f.display {
      resolved[name] = display
      names.append(name)
    }
    for name in Set(names) {
      guard !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else {
        throw Failure("ファイルの参照先が不正です")
      }
      // `init` validated the resolved location; copying it never carries a link along.
      let src =
        resolved[name]
        ?? url.deletingLastPathComponent().appendingPathComponent(name).resolvingSymlinksInPath()
      let target = dest.appendingPathComponent(name)
      guard !fm.fileExists(atPath: target.path) else { continue }
      try fm.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.copyItem(at: src, to: target)
    }
    try fm.copyItem(at: url, to: dest.appendingPathComponent("model.model3.json"))
    try Data(f.name.utf8).write(to: dest.appendingPathComponent(".title"))
    let check = try ModelFile(dest.appendingPathComponent("model.model3.json"))
    if let expected, check.id != expected { throw Failure("受信モデルが一致しません") }
    guard check.manifest == f.manifest else { throw Failure("付属ファイルを確認できません") }
    try Self.environment.verifyRendering(try PoseEngine(check).avatar)
    let final = library.appendingPathComponent(UUID().uuidString)
    try fm.moveItem(at: dest, to: final)
    return try ModelFile(final.appendingPathComponent("model.model3.json"))
  }

  /// Moves the staged directory into the place of `target` in one step where the volume allows
  /// it, and returns where the previous content is held. When this throws, nothing has changed.
  static func replaceDirectory(_ staged: URL, at target: URL) throws -> URL {
    let fm = FileManager.default
    let holding =
      target.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".previous")
    // The previous copy may be old; a fresh date keeps `removeAbandoned` away from the rollback.
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
    if renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 {
      do { try fm.moveItem(at: staged, to: holding) } catch {
        _ = renamex_np(staged.path, target.path, UInt32(RENAME_SWAP))
        throw error
      }
    } else {
      try fm.moveItem(at: target, to: holding)
      do { try fm.moveItem(at: staged, to: target) } catch {
        try? fm.moveItem(at: holding, to: target)
        throw error
      }
    }
    return holding
  }
  /// Puts content held by `replaceDirectory` back and discards what had replaced it.
  static func restoreDirectory(_ holding: URL, at target: URL) {
    let fm = FileManager.default
    let aside = target.deletingLastPathComponent().appendingPathComponent(
      "." + UUID().uuidString + ".failed")
    try? fm.moveItem(at: target, to: aside)
    try? fm.moveItem(at: holding, to: target)
    try? fm.removeItem(at: aside)
  }
}
