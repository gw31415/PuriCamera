import CryptoKit
import Foundation
@testable import PuriCamera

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
  check(try studio.registerModel(a) == .added, "register adds")
  check(try studio.registerModel(try ModelFile.install(first)) == .unchanged, "same content is unchanged")
  check(entries(library).count == 1, "duplicate stage is removed")

  studio.current.model = a.id
  var engines = 0
  studio.changed = { _ in engines += 1 }
  let b = try ModelFile.install(second)
  check(b.id == a.id && b.manifest != a.manifest, "extras change the manifest only")
  check(try studio.registerModel(b) == .replaced, "changed extras replace")
  check(studio.files.count == 1 && studio.files[0].manifest == b.manifest, "catalog holds the new copy")
  check(studio.files[0].meta == a.meta && engines == 1, "replaced in place and engine refreshed")
  check(entries(library).count == 1, "no leftovers after replacement")

  let c = try ModelFile.install(first)
  try Data("broken".utf8).write(to: c.meta.deletingLastPathComponent().appendingPathComponent("m.moc3"))
  do {
    try studio.registerModel(c)
    check(false, "broken replacement throws")
  } catch { check(true, "broken replacement throws") }
  check(studio.files[0].manifest == b.manifest, "catalog keeps the previous copy")
  check((try? ModelFile(a.meta))?.manifest == b.manifest, "library keeps the previous copy")
  check(entries(library).count == 1 && engines == 1, "no leftovers after rollback")

  do {
    _ = try ModelFile.install(first, expected: "other")
    check(false, "wrong identifier is refused")
  } catch { check(entries(library).count == 1, "wrong identifier is refused without leftovers") }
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
    phoneFiles: [ModelFile], interrupt: (() -> Void)? = nil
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
    }
    Thread.sleep(forTimeInterval: 0.05)
    return wait("transfer") { mac.transfer == nil && (phone.transfer == nil || interrupt == nil) }
  }

  check(transfer(phoneFiles: []), "new model offer completes")
  check(work.sync { phone.files.first?.manifest == new.manifest }, "phone receives a missing model")
  try fm.removeItem(at: phoneLibrary)
  ModelFile.environment.library = phoneLibrary
  let fresh = try ModelFile.install(first)

  check(!Studio.needsTransfer(new, remote: [new.id], manifests: [:]), "legacy peer is not re-sent")
  check(Studio.needsTransfer(new, remote: [new.id], manifests: [new.id: fresh.manifest]), "differing manifest is sent")
  check(!Studio.needsTransfer(new, remote: [new.id], manifests: [new.id: new.manifest]), "equal manifest is not sent")

  check(transfer(phoneFiles: [fresh], interrupt: { phone.resetTransfer(); mac.resetTransfer() }), "interrupted offer ends")
  check((try? ModelFile(fresh.meta))?.manifest == old.manifest, "interruption keeps the existing model")

  check(transfer(phoneFiles: [fresh]), "update offer completes")
  check(work.sync { phone.files.map(\.manifest) == [new.manifest] }, "phone adopts changed extras")
  check((try? ModelFile(fresh.meta))?.manifest == new.manifest, "library holds changed extras")
  check(entries(phoneLibrary).count == 1, "no leftovers after transfer")

  // A verified receipt that the Mac no longer advertises is discarded.
  let stale = try ModelFile.install(first)
  work.sync {
    phone.send = { _ in }
    let t = ModelTransfer(stale.id)
    t.expected = new.manifest
    phone.transfer = t
    phone.remoteIDs = [stale.id]
    phone.remoteManifests = [stale.id: new.manifest]
    phone.completeReceipt(t, .success(stale))
  }
  check(work.sync { phone.files.map(\.manifest) == [new.manifest] }, "stale receipt keeps the model")
  check(entries(phoneLibrary).count == 1, "stale receipt is deleted")
}
print("\(passes) passed, \(failures) failed")
try? fm.removeItem(at: run)
exit(failures == 0 ? 0 : 1)
