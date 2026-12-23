import CryptoKit
import AppKit
import SwiftUI
import CoreVideo
import Foundation
@testable import PuriCamera
import ZIPFoundation

// Synthetic checks for Shared/Models.swift, ModelActions.swift and ModelTransfer.swift.
// Run with Scripts/check-shared Model. Fixtures copy Arch-chan's moc and texture so the Core accepts them.
var failures = 0, passes = 0
func check(_ condition: Bool, _ label: String) {
  if condition {
    passes += 1
    print("PASS \(label)")
  } else {
    failures += 1
    print("FAIL \(label)")
  }
}
func near(_ a: Float, _ b: Float, _ tolerance: Float = 0.001) -> Bool { abs(a - b) <= tolerance }
func abort(_ label: String) -> Never {
  print("FAIL (fatal) \(label)")
  exit(1)
}
let fm = FileManager.default
let run = fm.temporaryDirectory.appendingPathComponent("modelcheck-" + UUID().uuidString)
// Outside the executable's directory, which stands for the app bundle.
try fm.createDirectory(at: run, withIntermediateDirectories: true)
ModelFile.environment.library = run.appendingPathComponent("library")

func json(_ object: Any) -> String {
  String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
func legacyID(_ url: URL) throws -> String {
  // Identifier as v0.1 computed it. It must not change.
  let folder = url.deletingLastPathComponent()
  let data = try Data(contentsOf: url)
  let refs = try JSONSerialization.jsonObject(with: data) as! [String: Any]
  let fr = refs["FileReferences"] as! [String: Any]
  var d = SHA256()
  d.update(data: data)
  d.update(data: try Data(contentsOf: folder.appendingPathComponent(fr["Moc"] as! String)))
  if let p = fr["Physics"] as? String { d.update(data: try Data(contentsOf: folder.appendingPathComponent(p))) }
  for t in fr["Textures"] as! [String] { d.update(data: try Data(contentsOf: folder.appendingPathComponent(t))) }
  return Data(d.finalize()).base64EncodedString()
}
func listing(_ dir: URL) -> Set<String> {
  Set((try? fm.subpathsOfDirectory(atPath: dir.path)) ?? [])
}

let arch = ModelFile.standard.deletingLastPathComponent()
/// A model folder with Arch-chan's moc, texture, physics and display info plus custom extras.
func fixture(
  _ name: String, variant: Int = 0, display: Bool = true,
  expressions: [Any]? = nil, motions: Any? = nil, files: [String: String] = [:],
  junk: Bool = false, extraReferences: [String: Any] = [:]
) throws -> URL {
  let dir = run.appendingPathComponent("fixtures/\(name)")
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  try fm.copyItem(at: arch.appendingPathComponent("Arch Chan Model0.moc3"), to: dir.appendingPathComponent("m.moc3"))
  try fm.createDirectory(at: dir.appendingPathComponent("tex"), withIntermediateDirectories: true)
  try fm.copyItem(
    at: arch.appendingPathComponent("Arch Chan Model0.2048/texture_00.png"),
    to: dir.appendingPathComponent("tex/t.png"))
  try fm.copyItem(
    at: arch.appendingPathComponent("Arch Chan Model0.physics3.json"), to: dir.appendingPathComponent("m.physics3.json"))
  if display {
    try fm.copyItem(
      at: arch.appendingPathComponent("Arch Chan Model0.cdi3.json"), to: dir.appendingPathComponent("m.cdi3.json"))
  }
  var refs: [String: Any] = [
    "Moc": "m.moc3", "Textures": ["tex/t.png"], "Physics": "m.physics3.json", "DisplayInfo": "m.cdi3.json",
  ]
  if let expressions { refs["Expressions"] = expressions }
  if let motions { refs["Motions"] = motions }
  for (k, v) in extraReferences { refs[k] = v }
  for (path, text) in files {
    let target = dir.appendingPathComponent(path)
    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: target)
  }
  if junk {
    try Data("audio".utf8).write(to: dir.appendingPathComponent("voice.wav"))
    try Data("#!/bin/sh".utf8).write(to: dir.appendingPathComponent("run.sh"))
    try Data("{}".utf8).write(to: dir.appendingPathComponent("notes.exp3.json"))
  }
  try Data(
    json(["Version": 3, "FileReferences": refs, "PuriTest": variant]).utf8
  ).write(to: dir.appendingPathComponent("\(name).model3.json"))
  return dir
}
func motion(
  duration: Double, loop: Bool, restricted: Bool? = nil, fadeIn: Double? = nil, fadeOut: Double? = nil,
  curves: [[String: Any]]
) -> String {
  var meta: [String: Any] = ["Duration": duration, "Fps": 30.0, "Loop": loop, "CurveCount": curves.count]
  if let restricted { meta["AreBeziersRestricted"] = restricted }
  if let fadeIn { meta["FadeInTime"] = fadeIn }
  if let fadeOut { meta["FadeOutTime"] = fadeOut }
  return json(["Version": 3, "Meta": meta, "Curves": curves])
}
func curve(_ id: String, _ segments: [Double]) -> [String: Any] {
  ["Target": "Parameter", "Id": id, "Segments": segments]
}

// Rendering check: use Metal when this harness has a shader library and a device, else Core only.
var rendering = "Metal"
do {
  let bundled = try ModelFile(ModelFile.standard)
  try ModelFile.environment.verifyRendering(try PoseEngine(bundled).avatar)
} catch {
  rendering = "Core only (\(error.localizedDescription))"
  ModelFile.environment.verifyRendering = { avatar in
    _ = try Dynamics(avatar.file)
    guard !avatar.base.isEmpty else { throw Failure("モデルを描画できません") }
  }
}
print("rendering check: \(rendering)")

/// Waits on the main run loop until `done` holds on `work`.
func wait(_ label: String, timeout: Double = 90, _ done: @escaping () -> Bool) -> Bool {
  let limit = Date().addingTimeInterval(timeout)
  while Date() < limit {
    if work.sync(execute: done) { return true }
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.004))
  }
  print("TIMEOUT \(label)")
  return false
}
// MODEL_CHECK_TESTS
do {
  let bundled = try ModelFile(ModelFile.standard)
  check(bundled.id == (try legacyID(ModelFile.standard)), "Arch-chan keeps its v0.1 identifier")
  check(bundled.actionIDs.count == 1 && bundled.actionIssues.isEmpty, "Arch-chan loads its expression")
  check(bundled.bundled, "Arch-chan counts as bundled")
}

let axis = "ParamAngleX", other = "ParamAngleY", third = "ParamAngleZ"
func expression(_ params: [(String, Double, String)], fade: Double = 0) -> String {
  json([
    "Type": "Live2D Expression", "FadeInTime": fade, "FadeOutTime": fade,
    "Parameters": params.map { ["Id": $0.0, "Value": $0.1, "Blend": $0.2] },
  ])
}
func model(_ dir: URL) throws -> ModelFile {
  try ModelFile(dir.appendingPathComponent("\(dir.lastPathComponent).model3.json"))
}
func values(
  _ player: ModelActionPlayer, at time: Double, _ actions: [String: Float] = [:],
  tracked: Set<String> = [], start: [String: Float] = [:]
) -> [String: Float] {
  var v = start
  player.apply(&v, at: time, tracked: tracked, actions: actions)
  return v
}

// Expression blends, motion curves and fades
do {
  let dir = try fixture(
    "play",
    expressions: [
      ["Name": "add", "File": "e/add.exp3.json"], ["Name": "mul", "File": "e/mul.exp3.json"],
      ["Name": "set", "File": "e/set.exp3.json"],
    ],
    motions: [
      "Idle": [["File": "m/idle.motion3.json", "FadeInTime": 0]],
      "Tap": [["File": "m/tap.motion3.json", "FadeInTime": 0, "FadeOutTime": 0]],
      "Fade": [["File": "m/tap.motion3.json", "FadeInTime": 1, "FadeOutTime": 0]],
    ],
    files: [
      "e/add.exp3.json": expression([(axis, 4, "Add")]),
      "e/mul.exp3.json": expression([(axis, 3, "Multiply")]),
      "e/set.exp3.json": expression([(axis, 20, "Overwrite")]),
      "m/idle.motion3.json": motion(
        duration: 2, loop: false, curves: [curve(axis, [0, 5, 0, 2, 5]), curve(other, [0, 7, 0, 2, 7])]),
      // linear 0→10, stepped, inverse stepped, bezier
      "m/tap.motion3.json": motion(
        duration: 4, loop: false, restricted: true,
        curves: [curve(third, [0, 0, 0, 1, 10, 2, 2, 4, 3, 3, 3, 1, 3.25, 3, 3.75, 7, 4, 7])]),
    ])
  let f = try model(dir)
  check(f.actionIDs == ["add", "mul", "set", "Fade.0", "Idle.0", "Tap.0"], "action identifiers \(f.actionIDs)")
  check(f.actionIssues.isEmpty, "no issues for valid files \(f.actionIssues)")
  let p = ModelActionPlayer(file: f)
  let off: [String: Float] = ["Idle.0": 0]
  func with(_ more: [String: Float]) -> [String: Float] { off.merging(more) { _, b in b } }
  let start: [String: Float] = [axis: 2]
  check(near(values(p, at: 0, with(["add": 1]), start: start)[axis]!, 6), "add blend")
  check(near(values(p, at: 0, with(["add": 0.5]), start: start)[axis]!, 4), "add blend weight")
  check(near(values(p, at: 0, with(["mul": 0.5]), start: start)[axis]!, 4), "multiply blend weight")
  check(near(values(p, at: 0, with(["set": 0.5]), start: start)[axis]!, 11), "overwrite blend weight")
  check(values(p, at: 0, off) == [:], "inactive actions change nothing")
  let idle = values(p, at: 100.5)
  check(near(idle[axis] ?? 0, 5) && near(idle[other] ?? 0, 7), "idle motion plays untriggered")
  let held = values(p, at: 100.5, tracked: [axis], start: [axis: 1])
  check(near(held[axis]!, 1) && near(held[other]!, 7), "idle leaves tracked axes alone")

  func tap(_ t: Double) -> Float { values(p, at: 10 + t, with(["Tap.0": 1]), tracked: [third])[third] ?? -99 }
  check(near(tap(0), 0), "motion starts at its first key")
  check(near(tap(0.5), 5), "linear segment, layered on a tracked axis")
  check(near(tap(1.5), 10), "stepped segment holds")
  check(near(tap(2.5), 3), "inverse stepped segment jumps")
  check(near(tap(3.5), 5), "bezier segment midpoint \(tap(3.5))")
  check(tap(4.5) == -99, "finished motion stops")
  _ = values(p, at: 20, off)
  check(near(values(p, at: 30, with(["Tap.0": 1]))[third]!, 0), "motion restarts after weight returns to 0")
  _ = values(p, at: 40, with(["Fade.0": 1]))
  check(near(values(p, at: 40.5, with(["Fade.0": 1]))[third]!, 2.5), "motion fade in")

  let bezier = ModelActionSet.Curve(
    parameter: axis,
    keys: ModelActionSet.keys([0, 0, 1, 0.1, 0, 0.2, 1, 1, 1], restricted: false)!, restricted: false)
  let s = ModelActionSet.parameter(at: 0.5, x0: 0, x1: 0.1, x2: 0.2, x3: 1)
  check(abs(ModelActionSet.cubic(s, 0, 0.1, 0.2, 1) - 0.5) < 1e-5, "unrestricted bezier solves time")
  check(bezier.value(at: 0.5) > 0.5, "unrestricted bezier value")
}

// Validation: each broken entry is skipped with a reason, the rest still loads
do {
  let dir = try fixture(
    "broken",
    expressions: [
      ["Name": "good", "File": "good.exp3.json"], ["Name": "bad", "File": "bad.exp3.json"],
      ["Name": "escape", "File": "../x.exp3.json"], ["Name": "absolute", "File": "/etc/hosts"],
      ["Name": "gone", "File": "gone.exp3.json"], ["Name": "big", "File": "big.exp3.json"], 5,
    ],
    motions: ["Tap": [["File": "cut.motion3.json"], ["File": "part.motion3.json"]]],
    files: [
      "good.exp3.json": expression([(axis, 1, "Add")]), "bad.exp3.json": "{",
      "big.exp3.json": String(repeating: " ", count: ModelFile.extraLimit + 1),
      "cut.motion3.json": motion(duration: 1, loop: false, curves: [curve(axis, [0, 0, 1, 1])]),
      "part.motion3.json": motion(
        duration: 1, loop: false,
        curves: [["Target": "PartOpacity", "Id": "a", "Segments": [0.0, 1.0]]]),
    ])
  let f = try model(dir)
  check(f.actionIDs == ["good"], "only the valid action loads \(f.actionIDs)")
  for name in ["bad.exp3", "../x", "/etc/hosts", "gone", "big", "Expressions[6]", "cut", "PartOpacity"] {
    check(f.actionIssues.contains { $0.contains(name) }, "reason reported for \(name)")
  }
  let many = try fixture(
    "many", expressions: (0..<70).map { ["Name": "e\($0)", "File": "e.exp3.json"] },
    files: ["e.exp3.json": expression([(axis, 1, "Add")])])
  check(try model(many).actionIDs.count == ModelFile.expressionLimit, "expression count limit")
}

// Only declared formats are attached, even when another file is referenced.
do {
  let dir = try fixture(
    "smuggle", expressions: [["Name": "w", "File": "voice.wav"], ["Name": "j", "File": "secret.json"]],
    motions: ["Tap": [["File": "run.sh"]]], files: ["secret.json": "{}"], junk: true,
    extraReferences: ["DisplayInfo": "secret.json"])
  let f = try ModelFile.install(dir)
  let stored = listing(f.meta.deletingLastPathComponent())
  check(
    f.extras.isEmpty && f.display == nil && stored.isDisjoint(with: ["voice.wav", "run.sh", "secret.json"]),
    "unrelated referenced files are not stored \(stored)")
  try fm.removeItem(at: f.meta.deletingLastPathComponent())
}

// Attached files must have the shape of their format.
do {
  let dir = try fixture(
    "shape", expressions: [["Name": "e", "File": "e.exp3.json"]],
    motions: ["Tap": [["File": "m.motion3.json"]]],
    files: ["e.exp3.json": "{}", "m.motion3.json": json(["private": 1]), "bad.cdi3.json": "not json"],
    extraReferences: ["DisplayInfo": "bad.cdi3.json"])
  let f = try model(dir)
  check(f.extras.isEmpty && f.display == nil, "misshapen attachments are excluded")
}

/// Install and adopt, leaving a committed library entry.
func adopted(_ source: URL) throws -> ModelFile {
  let studio = Studio(files: [], current: Profile())
  try studio.registerModel(try ModelFile.install(source))
  return studio.files[0]
}

// Install, replacement and rollback
let good = expression([(axis, 1, "Add")]), changed = expression([(axis, 2, "Add")])
func variant(_ folder: String, _ text: String) throws -> URL {
  // Same model3.json, moc and textures; only the attached expression differs.
  let dir = try fixture(
    "same-\(folder)", expressions: [["Name": "x", "File": "x.exp3.json"]],
    files: ["x.exp3.json": text], junk: true)
  try fm.moveItem(
    at: dir.appendingPathComponent("same-\(folder).model3.json"),
    to: dir.appendingPathComponent("same.model3.json"))
  return dir
}
let first = try variant("a", good), second = try variant("b", changed)
let library = ModelFile.environment.library!
func entries(_ dir: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
do {
  let studio = Studio(files: [], current: Profile())
  let a = try ModelFile.install(first)
  check(a.id == (try legacyID(first.appendingPathComponent("same.model3.json"))), "install keeps v0.1 identifier")
  check(!a.bundled, "installed model is not bundled")
  check(
    listing(a.meta.deletingLastPathComponent()) == [
      ".title", "model.model3.json", "m.moc3", "m.physics3.json", "m.cdi3.json", "tex", "tex/t.png",
      "x.exp3.json",
    ], "only referenced files are stored \(listing(a.meta.deletingLastPathComponent()))")
  check(!ModelFile.scan().contains { $0.id == a.id }, "unconfirmed candidate is not listed")
  check(try studio.registerModel(a) == .added, "register adds")
  let kept = studio.files[0].meta
  check(ModelFile.scan().contains { $0.id == a.id }, "confirmed model is listed")
  check(try studio.registerModel(try ModelFile.install(first)) == .unchanged, "same content is unchanged")
  check(entries(library).count == 1, "duplicate stage is removed")

  studio.current.model = a.id
  var engines = 0
  studio.changed = { _ in engines += 1 }
  let b = try ModelFile.install(second)
  check(b.id == a.id && b.manifest != a.manifest, "extras change the manifest only")
  check(try studio.registerModel(b) == .replaced, "changed extras replace")
  check(studio.files.count == 1 && studio.files[0].manifest == b.manifest, "catalog holds the new copy")
  check(studio.files[0].meta == kept && engines == 1, "replaced in place and engine refreshed")
  check(entries(library).count == 1, "no leftovers after replacement")

  let c = try ModelFile.install(first)
  try Data("broken".utf8).write(to: c.meta.deletingLastPathComponent().appendingPathComponent("m.moc3"))
  do {
    try studio.registerModel(c)
    check(false, "broken replacement throws")
  } catch { check(true, "broken replacement throws") }
  check(studio.files[0].manifest == b.manifest, "catalog keeps the previous copy")
  check((try? ModelFile(kept))?.manifest == b.manifest, "library keeps the previous copy")
  check(entries(library).count == 1 && engines == 1, "no leftovers after rollback")

  do {
    _ = try ModelFile.install(first, expected: "other")
    check(false, "wrong identifier is refused")
  } catch { check(entries(library).count == 1, "wrong identifier is refused without leftovers") }
}

// Two copies left by an interrupted replacement: the later import wins.
do {
  let previous = ModelFile.environment.library
  ModelFile.environment.library = run.appendingPathComponent("duplicates")
  defer { ModelFile.environment.library = previous }
  let older = try adopted(first), newer = try adopted(second)
  for (file, age) in [(older, 100.0), (newer, 10.0)] {
    try fm.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-age)],
      ofItemAtPath: file.meta.deletingLastPathComponent().path)
  }
  check(ModelFile.scan().first { $0.id == newer.id }?.manifest == newer.manifest, "newest duplicate wins")

  // A candidate left by an earlier process is discarded; another hidden directory is not.
  let lib = ModelFile.environment.library!
  let leftover = lib.appendingPathComponent(".\(UUID().uuidString)_\(UUID().uuidString).candidate")
  try fm.copyItem(at: older.meta.deletingLastPathComponent(), to: leftover)
  let unrelated = lib.appendingPathComponent(".notes.candidate")
  try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
  check(ModelFile.scan().first { $0.id == newer.id }?.manifest == newer.manifest, "interrupted copy never wins")
  check(
    !fm.fileExists(atPath: leftover.path) && fm.fileExists(atPath: unrelated.path),
    "only the interrupted candidate is removed")
}

// Transfer: route packets between two isolated studios
do {
  let macLibrary = run.appendingPathComponent("mac"), phoneLibrary = run.appendingPathComponent("phone")
  ModelFile.environment.library = phoneLibrary
  let phone = Studio(files: [], current: Profile())
  let old = try ModelFile.install(first)
  ModelFile.environment.library = macLibrary
  let mac = Studio(files: [], current: Profile())
  let new = try ModelFile.install(second)
  ModelFile.environment.library = phoneLibrary
  mac.files = [new]

  /// Returns after the offer settles. `interrupt` runs on `work` before the first chunk.
  func transfer(
    phoneFiles: [ModelFile], manual: Bool = false, interrupt: (() -> Void)? = nil
  ) -> Bool {
    var interrupt = interrupt
    work.sync {
      for peer in [mac, phone] {
        peer.resetTransfer()
        peer.catalogReady = false
        peer.failedModels.removeAll()
        peer.remoteIDs = []
        peer.remoteManifests = [:]
      }
      phone.files = phoneFiles
      phone.remoteIDs = mac.files.map(\.id)
      phone.remoteManifests = [new.id: new.manifest]
      mac.send = { p in
        work.async {
          if p.kind == "modelStart" { phone.acceptOffer(p) }
          if p.kind == "modelData" {
            if let hook = interrupt {
              interrupt = nil
              hook()
              return
            }
            if let t = phone.transfer { try? phone.receiveChunk(p, t) }
          }
        }
      }
      phone.send = { p in work.async { mac.receive(p) } }
      phone.announce()
      // Queued behind the announcement, as a confirmation in the Mac's model list would be.
      if manual { work.async { mac.syncMissing(new.id) } }
    }
    Thread.sleep(forTimeInterval: 0.05)
    return wait("transfer") { mac.transfer == nil && (phone.transfer == nil || interrupt == nil) }
  }

  check(transfer(phoneFiles: []), "new model offer completes without negotiated extras")
  check(work.sync { phone.files.first?.manifest == new.manifest }, "phone receives a missing model")
  work.sync {
    let sparse = Capabilities(rules: 0, audio: 0, extras: 0)
    let probe = Studio(files: [], current: Profile())
    probe.negotiate(sparse)
    var catalog: Catalog?
    probe.send = { packet in
      if let bytes = packet.image { catalog = try? JSONDecoder().decode(Catalog.self, from: bytes) }
    }
    probe.announce()
    check(catalog != nil && catalog?.profile.v2 == nil && catalog?.manifests == nil,
      "unsupported settings and manifests stay local")
    check(probe.projected(probe.current).v2 == nil && probe.current.v2 != nil,
      "legacy rendering preserves the draft")
    let incoming = Catalog(profile: Profile(), ids: [new.id], manifests: [new.id: old.manifest])
    probe.receive(Packet(kind: "studio", image: try! JSONEncoder().encode(incoming)))
    check(probe.remoteManifests.isEmpty, "ignore unnegotiated manifests")
    probe.send = nil
    check(probe.projected(probe.current).v2 != nil, "standalone restores expression settings")
    // The following manual-replacement fixtures exercise the extras v1 protocol.
    mac.negotiate(Capabilities(extras: 1))
    phone.negotiate(Capabilities(extras: 1))
  }
  try fm.removeItem(at: phoneLibrary)
  ModelFile.environment.library = phoneLibrary
  let fresh = try adopted(first)

  check(!Studio.needsTransfer(new, remote: [new.id], manifests: [:]), "legacy peer is not re-sent")
  check(Studio.needsTransfer(new, remote: [new.id], manifests: [new.id: fresh.manifest]), "differing manifest is sent")
  check(!Studio.needsTransfer(new, remote: [new.id], manifests: [new.id: new.manifest]), "equal manifest is not sent")

  check(transfer(phoneFiles: [fresh]), "differing manifest is announced")
  check(
    work.sync { phone.files.map(\.manifest) == [old.manifest] }
      && (try? ModelFile(fresh.meta))?.manifest == old.manifest,
    "differing extras are not replaced automatically")

  check(transfer(phoneFiles: [fresh], manual: true, interrupt: { phone.resetTransfer(); mac.resetTransfer() }), "interrupted offer ends")
  check((try? ModelFile(fresh.meta))?.manifest == old.manifest, "interruption keeps the existing model")

  check(transfer(phoneFiles: [fresh], manual: true), "update offer completes")
  check(work.sync { phone.files.map(\.manifest) == [new.manifest] }, "phone adopts changed extras")
  check((try? ModelFile(fresh.meta))?.manifest == new.manifest, "library holds changed extras")
  check(entries(phoneLibrary).count == 1, "no leftovers after transfer")

  // A peer without manifests, as v0.1, keeps its copy even on request.
  work.sync {
    mac.resetTransfer()
    mac.send = { _ in }
    mac.remoteIDs = [new.id]
    mac.remoteManifests = [:]
    mac.syncMissing(new.id)
  }
  check(work.sync { mac.transfer == nil }, "legacy peer is not offered a replacement")

  // The iPhone gains its own copy while a missing model is on the way.
  check(
    work.sync {
      mac.remoteIDs = []
      let t = ModelTransfer(new.id)
      t.expected = new.manifest
      t.replacing = ""
      let before = mac.offerIsCurrent(t)
      mac.remoteIDs = [new.id]
      mac.remoteManifests = [new.id: old.manifest]
      return before && !mac.offerIsCurrent(t)
    }, "offer for a missing model stops when the phone gains its own copy")
  let late = try ModelFile.install(first)
  work.sync {
    phone.resetTransfer()
    phone.send = { _ in }
    let t = ModelTransfer(late.id)
    t.expected = late.manifest
    phone.files = [try! ModelFile(fresh.meta)]
    phone.transfer = t
    phone.remoteIDs = [late.id]
    phone.remoteManifests = [late.id: late.manifest]
    phone.completeReceipt(t, .success(late))
  }
  check(work.sync { phone.files.map(\.manifest) == [new.manifest] }, "local copy made meanwhile is kept")
  check(entries(phoneLibrary).count == 1, "refused receipt is deleted")

  work.sync {
    phone.resetTransfer()
    phone.remoteIDs = [new.id]
    phone.files = []
    phone.send = { _ in }
    phone.acceptOffer(Packet(kind: "modelStart", id: UUID(), hash: new.id, seq: 1 << 40))
  }
  check(work.sync { phone.transfer == nil }, "oversized offer is refused")
  work.sync { phone.files = [try! ModelFile(fresh.meta)] }

  // An offer that became obsolete mid-stream ends on both sides at once.
  work.sync {
    for peer in [mac, phone] {
      peer.resetTransfer()
      peer.failedModels.removeAll()
    }
    phone.files = []
    phone.remoteIDs = [new.id]
    phone.remoteManifests = [new.id: new.manifest]
    mac.remoteIDs = []
    mac.remoteManifests = [:]
    mac.catalogReady = true
    mac.send = { p in
      work.async {
        if p.kind == "modelStart" {
          // The iPhone's copy appears after it accepted, before the Mac reads the first request.
          phone.acceptOffer(p)
          mac.remoteIDs = [new.id]
          mac.remoteManifests = [new.id: old.manifest]
        }
        if p.kind == "modelError" { phone.receiveTransfer(p) }
      }
    }
    phone.send = { p in work.async { mac.receive(p) } }
    mac.syncMissing()
  }
  check(
    wait("cancel") { mac.transfer == nil && phone.transfer == nil },
    "obsolete offer is cancelled remotely")

  // A replacement is bound to the copy it was made against.
  ModelFile.environment.library = run.appendingPathComponent("other")
  let other = try adopted(first)
  ModelFile.environment.library = phoneLibrary
  func offer(replacing: String?, local: [ModelFile]) -> Bool {
    work.sync {
      phone.resetTransfer()
      phone.send = { _ in }
      phone.files = local
      phone.remoteIDs = [new.id]
      phone.remoteManifests = [new.id: new.manifest]
      phone.acceptOffer(
        Packet(kind: "modelStart", id: UUID(), hash: new.id, seq: 1, replacing: replacing))
      let accepted = phone.transfer != nil
      phone.resetTransfer()
      return accepted
    }
  }
  check(offer(replacing: other.manifest, local: [other]), "offer against the current copy is accepted")
  check(!offer(replacing: "", local: [other]), "offer for a missing model keeps a new local copy")
  check(!offer(replacing: "stale", local: [other]), "offer against another copy is refused")
  check(offer(replacing: "", local: []), "offer for a missing model is accepted")
  check(offer(replacing: nil, local: []), "legacy offer is accepted")
  check(!offer(replacing: nil, local: [other]), "unconfirmed offer keeps local extras")
  let legacy = try JSONDecoder().decode(
    Packet.self, from: JSONEncoder().encode(Packet(kind: "modelStart")))
  check(legacy.replacing == nil, "absent field stays absent")

  // A confirmation made against a copy that has since changed sends nothing.
  work.sync {
    mac.resetTransfer()
    mac.failedModels.removeAll()
    mac.send = { _ in }
    mac.catalogReady = true
    mac.remoteIDs = [new.id]
    mac.remoteManifests = [new.id: old.manifest]
    mac.syncMissing(new.id, confirmed: "seen")
  }
  check(work.sync { mac.transfer == nil }, "outdated confirmation is not sent")
  check(
    work.sync {
      mac.syncMissing(new.id, confirmed: old.manifest)
      let bound = mac.transfer?.replacing == old.manifest
      mac.resetTransfer()
      return bound
    }, "current confirmation is bound to the seen copy")
  work.sync { phone.files = [try! ModelFile(fresh.meta)] }

  // Files added to the library after install never reach the wire.
  let sourceDir = new.meta.deletingLastPathComponent()
  try fm.createDirectory(at: sourceDir.appendingPathComponent("logs"), withIntermediateDirectories: true)
  for name in ["voice.wav", ".diagnostic", "private.json", "tex/extra.png", "logs/a.log"] {
    try Data("private".utf8).write(to: sourceDir.appendingPathComponent(name))
  }
  try fm.createSymbolicLink(at: sourceDir.appendingPathComponent("link"), withDestinationURL: run)
  var wire = Data()
  ModelFile.environment.library = run.appendingPathComponent("wire-phone")
  work.sync {
    for peer in [mac, phone] {
      peer.resetTransfer()
      peer.failedModels.removeAll()
    }
    phone.files = []
    phone.remoteIDs = [new.id]
    phone.remoteManifests = [new.id: new.manifest]
    mac.send = { p in
      work.async {
        if p.kind == "modelStart" { phone.acceptOffer(p) }
        if p.kind == "modelData", let t = phone.transfer {
          wire.append(p.image!)
          try? phone.receiveChunk(p, t)
        }
      }
    }
    phone.send = { p in work.async { mac.receive(p) } }
    phone.announce()
  }
  Thread.sleep(forTimeInterval: 0.05)
  check(wait("wire") { mac.transfer == nil && phone.transfer == nil }, "modified library transfers")
  ModelFile.environment.library = phoneLibrary
  let sent = run.appendingPathComponent("wire.zip")
  try work.sync { wire }.write(to: sent)
  let paths = Set(
    try Archive(url: sent, accessMode: .read).filter { $0.type != .directory }.map(\.path))
  check(
    paths == [
      ".title", "model.model3.json", "m.moc3", "m.physics3.json", "m.cdi3.json", "tex/t.png",
      "x.exp3.json",
    ], "wire holds only verified references \(paths)")

  // Stale or unreadable references fail the export and leave the library as it is.
  let extra = sourceDir.appendingPathComponent("x.exp3.json")
  let out = run.appendingPathComponent("out.zip")
  let original = try Data(contentsOf: extra)
  func refused(_ label: String) {
    let before = listing(sourceDir)
    do {
      try new.archive(to: out)
      check(false, label)
    } catch { check(!fm.fileExists(atPath: out.path) && listing(sourceDir) == before, label) }
  }
  try Data(good.utf8).write(to: extra)
  refused("stale extra is not sent")
  try Data("{}".utf8).write(to: extra)
  refused("invalid extra is not sent")
  try fm.removeItem(at: extra)
  refused("missing extra is not sent")
  try original.write(to: extra)
  try Data("/Users/someone/private".utf8).write(to: sourceDir.appendingPathComponent(".title"))
  check(try ModelFile(new.meta).name == "model", "path-like title is ignored")

  // A verified receipt that the Mac no longer advertises is discarded.
  let stale = try ModelFile.install(first)
  work.sync {
    phone.send = { _ in }
    let t = ModelTransfer(stale.id)
    t.expected = new.manifest
    t.previous = new.manifest
    phone.transfer = t
    phone.remoteIDs = [stale.id]
    phone.remoteManifests = [stale.id: new.manifest]
    phone.completeReceipt(t, .success(stale))
  }
  check(work.sync { phone.files.map(\.manifest) == [new.manifest] }, "stale receipt keeps the model")
  check(entries(phoneLibrary).count == 1, "stale receipt is deleted")
}
// Deleting imported models
do {
  ModelFile.environment.library = run.appendingPathComponent("delete")
  let library = ModelFile.library
  let source = try fixture("removable", variant: 7)
  let imported = try ModelFile.commit(ModelFile.install(source))
  let bundled = try ModelFile(ModelFile.standard)
  let place = imported.meta.deletingLastPathComponent()
  // An older duplicate of the same model, and a folder the app did not create.
  let duplicate = library.appendingPathComponent(UUID().uuidString)
  try fm.copyItem(at: place, to: duplicate)
  let unrelated = library.appendingPathComponent("notes")
  try fm.copyItem(at: place, to: unrelated)
  var profile = Profile()
  profile.model = imported.id
  let studio = work.sync { Studio(files: [bundled, imported], current: profile) }
  func refused(_ label: String, _ id: String, _ manifest: String) {
    let before = listing(library)
    do {
      try work.sync { try studio.removeModel(id, manifest: manifest) }
      check(false, label)
    } catch {
      check(listing(library) == before && work.sync { studio.files.count == 2 }, label)
    }
  }
  refused("bundled model is not deleted", bundled.id, bundled.manifest)
  refused("outdated confirmation deletes nothing", imported.id, "seen")
  work.sync { studio.transfer = ModelTransfer(imported.id) }
  refused("nothing is deleted during a transfer", imported.id, imported.manifest)
  work.sync { studio.transfer = nil }
  let mocFile = place.appendingPathComponent("m.moc3")
  let moc = try Data(contentsOf: mocFile)
  try Data("changed".utf8).write(to: mocFile)
  refused("changed files are not deleted", imported.id, imported.manifest)
  try moc.write(to: mocFile)

  let revision = work.sync { () -> UUID in
    studio.preview.configure(UUID(), imported, studio.current, request: UUID())
    let original = studio.preview.previewPose
    studio.preview.configure(UUID(), imported, studio.current, request: UUID())
    check(original != nil && studio.preview.previewPose === original, "settings handoff keeps expression filters")
    studio.preview.close()
    studio.preview.configure(UUID(), imported, studio.current, request: UUID())
    check(studio.preview.previewPose === original, "short preview gap keeps expression filters")
    return studio.current.revision
  }
  try work.sync {
    try studio.removeModel(imported.id, manifest: imported.manifest)
    studio.publish()
  }
  check(
    !fm.fileExists(atPath: place.path) && !fm.fileExists(atPath: duplicate.path),
    "every library copy is deleted")
  check(fm.fileExists(atPath: unrelated.path), "unrelated folder is kept")
  check(
    work.sync {
      studio.files.map(\.id) == [bundled.id] && studio.current.model == bundled.id
        && studio.current.revision != revision
    }, "selected model gives way to the bundled one")
  check(ProfileStore.load(.standard).model == bundled.id, "fallback selection is persisted")
  check(
    work.sync {
      studio.preview.file?.id == bundled.id && studio.preview.profile.model == bundled.id
    }, "preview moves to the bundled model")
}
// Reverse transfer and explicit deletion. Source and destination use distinct libraries.
do {
  ModelFile.environment.library = run.appendingPathComponent("reverse-source")
  let source = try adopted(first)
  ModelFile.environment.library = run.appendingPathComponent("reverse-destination")
  let phone = Studio(files: [source]), mac = Studio(files: [])
  phone.schedulesModels = false
  work.sync {
    for peer in [phone, mac] {
      peer.negotiate(.local)
      peer.versions = ["personal": 3, "profile": 3]
    }
    phone.versions[source.id] = 42
    phone.send = { packet in work.async { mac.receive(packet) } }
    mac.send = { packet in work.async { phone.receive(packet) } }
    mac.announce()
    phone.announce()
  }
  check(
    wait("reverse transfer", timeout: 20) {
      mac.files.first?.manifest == source.manifest && mac.transfer == nil && phone.transfer == nil
    }, "Mac pulls an iPhone-only model")
  // A newer Mac attachment replaces the phone copy without changing the model ID.
  let updated = try adopted(second)
  ModelFile.environment.library = run.appendingPathComponent("reverse-source")
  work.sync {
    mac.files = [updated]
    mac.mark(updated.id)
    mac.announce()
    mac.syncMissing()
  }
  check(
    wait("forward replacement", timeout: 20) {
      phone.files.first?.manifest == updated.manifest && mac.transfer == nil
        && phone.transfer == nil
    }, "Mac changes replace the iPhone attachments")
  ModelFile.environment.library = run.appendingPathComponent("reverse-destination")
  let stale = work.sync { mac.remoteCatalog! }
  work.sync {
    phone.files = []
    phone.mark(source.id, deleted: true)
    phone.announce()
  }
  check(
    wait("remote removal", timeout: 5) {
      mac.files.isEmpty && mac.versions[source.id] == phone.versions[source.id]
    }, "remote removal deletes the registered copy")
  work.sync {
    mac.receive(Packet(kind: "studio", image: try! JSONEncoder().encode(stale)))
    check(mac.transfer == nil, "old announcements cannot restore a removed model")
    for peer in [mac, phone] {
      peer.remoteCatalog = nil
      peer.remoteIDs = []
      peer.remoteManifests = [:]
      peer.catalogReady = false
      peer.announce()
    }
  }
  work.sync {
    check(
      mac.catalogReady && phone.catalogReady && mac.transfer == nil && phone.transfer == nil,
      "deletion survives reconnection")
    mac.send = nil
    phone.send = nil
  }
}

do {
  let ctx = CGContext(
    data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
  ctx.fill(CGRect(x: 0, y: 40, width: 80, height: 40))
  let data = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(
    using: .png, properties: [:])!
  let source = try CameraBackground.source(data)
  let top = BackgroundCrop(zoom: 2, x: 0.5, y: 0)
  let bottom = top.moved(CGSize(width: 5000, height: -5000), image: source, width: 320)
  check(bottom.x == 0 && bottom.y == 1, "crop cannot drag past image edges")
  let upper = try CameraBackground.prepare(source, crop: top)
  let lower = try CameraBackground.prepare(source, crop: bottom)
  func red(_ value: CameraBackground) -> CGFloat {
    NSBitmapImageRep(cgImage: value.image).colorAt(x: 640, y: 360)!.usingColorSpace(.deviceRGB)!.redComponent
  }
  check(red(upper) > 0.9 && red(lower) < 0.1, "drag direction matches exported crop")
  MainActor.assumeIsolated {
    let old = PreviewEngine.Frame(image: lower.image, ids: [:], values: [])
    @MainActor func sample(_ connected: Bool, _ enabled: Bool, _ photo: CGImage?, _ frame: PreviewEngine.Frame?) -> CGFloat {
      let picture = MacPreviewPicture(connected: connected, fadeExit: enabled, background: photo,
        frame: frame, key: nil).frame(width: 320, height: 180)
      guard let image = ImageRenderer(content: picture).cgImage else { return -1 }
      return NSBitmapImageRep(cgImage: image).colorAt(x: 32, y: 32)?.usingColorSpace(.deviceRGB)?.redComponent ?? -1
    }
    check(sample(false, true, upper.image, old) > 0.9, "offline preview ignores the last avatar")
    check(sample(true, true, upper.image, nil) > 0.9, "reconnection waits on the background")
    check((0...0.08).contains(sample(true, true, upper.image, old)), "first frame replaces the background")
    check((0.06...0.20).contains(sample(false, true, nil, old)), "no image uses the camera clear color")
    check((0...0.08).contains(sample(false, false, upper.image, old)), "disabled option keeps the waiting view")
  }
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  var store = try BackdropStore(root: folder)
  let first = try store.save(upper), second = try store.save(lower)
  var a = BackdropSet(), b = BackdropSet()
  a.select(first)
  b.select(first)
  try store.commit(["a": a, "b": b])
  b.select(second, replacing: first)
  try store.commit(["a": a, "b": b])
  store = try BackdropStore(root: folder)
  check(store.sets["a"]?.selected == first && store.sets["b"]?.selected == second,
    "model selection and independent crops survive reload")
  b.select(first)
  b.select(nil)
  check(b.images == [second, first] && b.selected == nil, "background off preserves gallery")
  b.remove(first)
  try store.commit(["a": a, "b": b])
  check(store.load(first) != nil, "removal keeps another model's copy")
  a.remove(first)
  try store.commit(["a": a, "b": b])
  check(store.load(first) == nil && store.load(second) != nil, "unreferenced image removed")
  check(!BackdropSet(images: ["../x"]).valid && !BackdropSet(images: [first], selected: second).valid,
    "invalid gallery cannot be imported")
  let peerFolder = folder.appending(path: "peer")
  let origin = Studio(files: []), peer = Studio(files: [])
  work.sync {
    origin.backdrops = store
    peer.backdrops = try? BackdropStore(root: peerFolder)
    peer.remoteIDs = ["b"]
    var outbound = 0
    origin.send = { packet in outbound += 1; peer.receive(packet) }
    peer.send = { origin.receive($0) }
    var sync = b
    sync.revision = 10
    peer.mergeBackdrops(["b": sync])
    peer.mergeBackdrops(["b": sync])
    check(outbound == 1 && peer.backdrops?.load(second) != nil, "fetch missing image only once")
    peer.mergeBackdrops(["b": BackdropSet(revision: 11)])
    peer.mergeBackdrops(["b": sync])
    check(peer.backdrops?.load(second) == nil && peer.backdrops?.sets["b"]?.images == [],
      "newer removal survives stale gallery")
    origin.send = nil
    peer.send = nil
  }
  let background = try CameraBackground.prepare(data)
  check(
    background.image.width == 1280 && background.image.height == 720,
    "background fits camera resolution")
  func cameraPixel(_ frame: CVPixelBuffer?, y: Int = 40) -> UInt32 {
    guard let frame else { return 0 }
    CVPixelBufferLockBaseAddress(frame, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
    return CVPixelBufferGetBaseAddress(frame)!.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(frame) + 160,
      as: UInt32.self)
  }
  let offline = CameraStandby.background(background)
  check(cameraPixel(offline) & 0x00ff0000 > 0x00ef0000 && cameraPixel(offline, y: 690) & 0x00ff0000 < 0x00100000,
    "virtual camera standby is upright")
  let clear = CameraStandby.background(nil)
  let blue = cameraPixel(clear)
  check((28...34).contains((blue >> 16) & 255) && (62...70).contains(blue & 255),
    "standby without photo uses the renderer clear color")
  if let offline, let clear {
    let standby = CameraStandby()
    let halfway = standby.blend(offline, over: clear, amount: 0.5)
    check((130...155).contains((cameraPixel(halfway) >> 16) & 255), "standby fade composites both frames")
    check(standby.blend(offline, over: clear, amount: 0) === clear &&
      standby.blend(offline, over: clear, amount: 1) === offline, "static endpoints reuse camera pixels")
  }
  var order = DrawableOrder()
  var keys: [Int32] = [2, 0, 0]
  keys.withUnsafeMutableBufferPointer { values in
    order.update(UnsafeBufferPointer(values))
    check(order.indices == [1, 2, 0], "stable order for ties")
    values[0] = -1
    order.update(UnsafeBufferPointer(values))
    check(order.indices == [0, 1, 2], "in-place order change")
    values[0] = 2
    order.update(UnsafeBufferPointer(values))
    check(order.indices == [1, 2, 0], "restore original order")
  }
  var pressure = RenderResolution()
  for _ in 0..<59 { pressure.observe(gpuMS: 25, hot: false, quality: 0) }
  check(!pressure.reduced, "preserve native detail during short spikes")
  pressure.observe(gpuMS: 25, hot: false, quality: 0)
  check(pressure.reduced, "sustained GPU overload")
  var recovering = pressure
  for _ in 0..<149 { recovering.observe(gpuMS: 4, hot: false, quality: 0) }
  check(recovering.reduced, "delay recovery")
  recovering.observe(gpuMS: 4, hot: false, quality: 0)
  check(!recovering.reduced, "restore native detail")
  for _ in 0..<60 { recovering.observe(gpuMS: 4, hot: true, quality: 0) }
  check(recovering.reduced, "thermal pressure")
  recovering.observe(gpuMS: 25, hot: true, quality: 2)
  check(!recovering.reduced, "quality priority always native")
  let avatar = try Avatar(ModelFile(ModelFile.standard))
  for preview in [true, false] {
    let renderer = try Renderer(avatar, preview: preview)
    func corner(_ frame: CVPixelBuffer?) -> UInt8 {
      guard let frame else { return 0 }
      CVPixelBufferLockBaseAddress(frame, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
      return CVPixelBufferGetBaseAddress(frame)!.load(fromByteOffset: 2, as: UInt8.self)
    }
    let first = renderer.draw(avatar.base, background: background)
    let second = renderer.draw(avatar.base)
    func pixels(_ buffer: CVPixelBuffer?) -> [UInt8] {
      guard let buffer else { return [] }
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
      let stride = CVPixelBufferGetBytesPerRow(buffer)
      var samples = [UInt8]()
      for y in Swift.stride(from: 0, to: CVPixelBufferGetHeight(buffer), by: 13) {
        for x in Swift.stride(from: 0, to: CVPixelBufferGetWidth(buffer), by: 13) {
          samples.append(bytes[y * stride + 4 * x + 2])
        }
      }
      return samples
    }
    if !preview {
      let adaptive = try Renderer(avatar, resolution: pressure)
      for visibility: Float in [1, 0.5, 0, 1] {
        let image = adaptive.draw(avatar.base, background: background, visibility: visibility, quality: 0)
        check(image.map { CVPixelBufferGetWidth($0) == 1280 && CVPixelBufferGetHeight($0) == 720 } == true
          && corner(image) > 240 && adaptive.resolution.reduced, "adaptive camera format and orientation")
      }
      let restored = pixels(adaptive.draw(avatar.base, quality: 2))
      check(!adaptive.resolution.reduced && !restored.isEmpty && restored == pixels(second), "quality restores native pixels")
    }
    func allPixels(_ buffer: CVPixelBuffer?) -> Data {
      guard let buffer, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return Data() }
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
      let stride = CVPixelBufferGetBytesPerRow(buffer)
      var bytes = Data()
      for row in 0..<CVPixelBufferGetHeight(buffer) {
        bytes.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self),
          count: CVPixelBufferGetWidth(buffer) * 4)
      }
      return bytes
    }
    for angle: Float in [-25, 25, 0, -25] {
      let pose = avatar.pose(["ParamAngleX": angle, "ParamEyeLOpen": angle < 0 ? 0 : 1])
      let cached = allPixels(renderer.draw(pose))
      let fresh = try Renderer(Avatar(ModelFile(ModelFile.standard)), preview: preview, batchMasks: false)
      check(!cached.isEmpty && cached == allPixels(fresh.draw(pose)),
        "batched masks and cached order match single-mask renderer at angle \(angle), preview=\(preview)")
    }
    for bg in [background, nil] {
      let shown = pixels(renderer.draw(avatar.base, background: bg))
      let partial = pixels(renderer.draw(avatar.base, background: bg, visibility: 0.5))
      let hidden = pixels(renderer.draw(avatar.base, background: bg, visibility: 0))
      check(!shown.isEmpty && shown != hidden && shown.count == partial.count && shown.count == hidden.count &&
        shown.indices.allSatisfy { abs(Int(shown[$0]) + Int(hidden[$0]) - 2 * Int(partial[$0])) <= 4 },
        "whole model fades evenly, preview=\(preview), photo=\(bg != nil)")
    }
    check(
      corner(first) > 240 && (28...34).contains(corner(second)),
      "background upright and removable, preview=\(preview)")
  }
}
print("\(passes) passed, \(failures) failed")
try? fm.removeItem(at: run)
exit(failures == 0 ? 0 : 1)
