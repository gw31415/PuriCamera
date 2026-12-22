import CryptoKit
import Foundation
import ImageIO
import ZIPFoundation

struct Parameter: Identifiable {
  let id, name, group: String
  let low, base, high: Float
}
struct ModelFile: Identifiable {
  struct Document: Decodable {
    struct References: Decodable {
      let Moc: String
      let Textures: [String]
      let Physics, DisplayInfo: String?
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
  let id, name: String
  let meta: URL
  let moc: Data
  let textures: [URL]
  let physics: URL?
  let labels: [String: Display.Entry]
  static var standard: URL {
    Bundle.main.resourceURL!.appendingPathComponent("Hiyori/hiyori_pro_t11.model3.json")
  }
  var bundled: Bool { meta.path.hasPrefix(Bundle.main.bundleURL.path + "/") }
  static var library: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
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
    id = Data(digest.finalize()).base64EncodedString()
    let title = url.lastPathComponent.replacingOccurrences(of: ".model3.json", with: "")
    name =
      title == "hiyori_pro_t11"
      ? "桃瀬ひより Pro"
      : title == "hiyori_free_t08"
        ? "桃瀬ひより Free"
        : ((try? String(contentsOf: folder.appendingPathComponent(".title"), encoding: .utf8))
          ?? title)
    var map = [String: Display.Entry]()
    if let f = refs.DisplayInfo, let u = try? file(f),
      let d = try? JSONDecoder().decode(Display.self, from: Data(contentsOf: u))
    {
      for e in (d.Parameters ?? []) + (d.ParameterGroups ?? []) { map[e.Id] = e }
    }
    labels = map
  }
  static func scan() -> [ModelFile] {
    let fm = FileManager.default
    var list = [
      standard,
      standard.deletingLastPathComponent().appendingPathComponent(
        "Free/hiyori_free_t08.model3.json"),
    ]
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
  static func install(_ source: URL, expected: String? = nil) throws -> ModelFile {
    let access = source.startAccessingSecurityScopedResource()
    defer { if access { source.stopAccessingSecurityScopedResource() } }
    let fm = FileManager.default
    try fm.createDirectory(at: library, withIntermediateDirectories: true)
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
    for name in Set(
      [refs.Moc] + refs.Textures + [refs.Physics, refs.DisplayInfo].compactMap { $0 })
    {
      let src = url.deletingLastPathComponent().appendingPathComponent(name)
      guard !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else {
        throw Failure("ファイルの参照先が不正です")
      }
      if name == refs.DisplayInfo && !fm.fileExists(atPath: src.path) { continue }
      let target = dest.appendingPathComponent(name)
      try fm.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.copyItem(at: src, to: target)
    }
    try fm.copyItem(at: url, to: dest.appendingPathComponent("model.model3.json"))
    try Data(f.name.utf8).write(to: dest.appendingPathComponent(".title"))
    let check = try ModelFile(dest.appendingPathComponent("model.model3.json"))
    if let expected, check.id != expected { throw Failure("受信モデルが一致しません") }
    let avatar = try PoseEngine(check).avatar
    guard try Renderer(avatar).draw(avatar.base) != nil else { throw Failure("モデルを描画できません") }
    let final = library.appendingPathComponent(UUID().uuidString)
    try fm.moveItem(at: dest, to: final)
    return try ModelFile(final.appendingPathComponent("model.model3.json"))
  }
}
