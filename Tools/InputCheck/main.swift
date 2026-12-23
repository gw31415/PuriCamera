import CoreMedia
@testable import PuriCamera
import Foundation

let encoder = JSONEncoder(), decoder = JSONDecoder()
let suite = "dev.amas.PuriCamera.input-check"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }

// Migration from a profile written by v0.1.
defaults.removePersistentDomain(forName: suite)
var old = Profile()
old.model = "m"
old.v2 = nil
old.face["ParamEyeLOpen"] = Adjustment(gain: 1.3, both: true)
old.params["m"] = ["ParamHair": Adjustment(fixed: true, value: 0.4)]
let stored = try encoder.encode(old)
precondition(!String(decoding: stored, as: UTF8.self).contains("\"v2\""))
defaults.set(stored, forKey: "profile.v1")
let migrated = ProfileStore.load(defaults)
precondition(migrated.v2 == ExpressionSettings(preset: .legacy))
precondition(migrated.face == old.face && migrated.params == old.params && migrated.revision == old.revision)
precondition(defaults.data(forKey: "profile.v1") == stored)
precondition(ProfileStore.load(defaults) == migrated)
// A broken v2 falls back to the untouched v1.
defaults.set(Data("{".utf8), forKey: "profile.v2")
precondition(ProfileStore.load(defaults) == migrated)
// An unencodable profile never replaces the valid one.
var broken = migrated
broken.face["ParamEyeLOpen"]?.gain = .nan
precondition(!ProfileStore.save(broken, defaults) && ProfileStore.load(defaults) == migrated)

// Edits from a v0.1 peer keep v2, and cannot override composite rules.
var current = migrated
current.v2 = ExpressionSettings(preset: .anime)
current.v2!.rules["m"] = [ExpressionRule(input: "arkit.jawOpen", output: "ParamA")]
var edit = old
edit.face["ParamMouthOpenY"] = Adjustment(gain: 2)
precondition(ProfileStore.merge(current, legacy: edit)?.v2 == current.v2)
edit.params["m"]?["ParamA"] = Adjustment(gain: 2)
precondition(ProfileStore.merge(current, legacy: edit) == nil)

// Packets stay readable in both directions.
struct OldPacket: Codable {
  var kind: String
  var id: UUID
  var mode: Mode
  var hash: String
  var seq: UInt64
  var values: [Float]
  var heat: Int
}
let new = Packet(
  kind: "ready", capabilities: Capabilities(channels: ["b", "a"]), audioLease: Data([1]))
let read = try decoder.decode(OldPacket.self, from: encoder.encode(new))
precondition(read.kind == "ready" && read.id == new.id)
let legacy = try decoder.decode(Packet.self, from: encoder.encode(read))
precondition(legacy.capabilities == nil && legacy.input == nil && legacy.audioLease == nil)

// Negotiation.
var mine = Capabilities(channels: ["a", "b", "c"])
mine.outputs = ["mouth": 2, "events": 1]
var theirs = Capabilities(channels: ["c", "a", "z"])
theirs.outputs = ["mouth": 1]
theirs.audio = 0
let shared = mine.negotiate(theirs)!
precondition(shared.channels == ["a", "c"] && shared.audio == 0 && shared.outputs == ["mouth": 1])
precondition(theirs.negotiate(mine)!.channels == shared.channels)
precondition(mine.negotiate(nil) == nil)

// A field a peer omits is unsupported, not this build's default, and never drops the packet.
let sparse = try decoder.decode(
  Packet.self,
  from: Data(
    """
    {"kind":"ready","id":"\(UUID())","mode":{"phone":false,"usb":false},"hash":"","seq":0,\
    "values":[],"heat":0,"capabilities":{"input":2}}
    """.utf8))
precondition(
  sparse.capabilities
    == Capabilities(input: 2, rules: 0, audio: 0, extras: 0, outputs: [:], channels: []))
precondition(mine.negotiate(sparse.capabilities)?.audio == 0)
precondition(mine.negotiate(sparse.capabilities)?.supportsRules == false)
precondition(mine.negotiate(sparse.capabilities)?.supportsManifests == false)
precondition(mine.negotiate(Capabilities(rules: 1))?.supportsRules == false)
precondition(shared.supportsRules && shared.supportsManifests)
let unknown = try decoder.decode(Capabilities.self, from: Data("{}".utf8))
precondition(mine.negotiate(unknown) == nil)

// Settings drafts: independent edits next to each other merge, the same value conflicts.
var base = migrated
base.v2 = ExpressionSettings()
let first = ExpressionRule(input: "arkit.jawOpen", output: "ParamA")
base.v2!.rules["m"] = [first]
var draft = base, latest = base
draft.v2!.rules["m"]![0].weight = 0.3
draft.params["m"]?["ParamHair"]?.value = 0.1
latest.v2!.rules["m"]![0].curve = 2
latest.v2!.rules["m"]!.append(ExpressionRule(input: "arkit.cheekPuff", output: "ParamB"))
latest.params["other"] = ["ParamC": Adjustment(gain: 0.7)]
latest.revision = UUID()
let merged = ProfileMerge(base: base, draft: draft, latest: latest)!
var expected = latest
expected.v2!.rules["m"]![0].weight = 0.3
expected.params["m"]?["ParamHair"]?.value = 0.1
precondition(merged.profile == expected && merged.conflicts.isEmpty)
latest.v2!.rules["m"]![0].weight = 0.9
let clash = ProfileMerge(base: base, draft: draft, latest: latest)!
precondition(clash.conflicts == ["v2/rules/m/\(first.id)/weight"])
precondition(clash.profile.v2!.rules["m"]![0].weight == 0.3)
let ruleLabel = ProfileMerge.label(clash.conflicts[0], profiles: [draft])
precondition(ruleLabel.contains("ParamA") && ruleLabel.hasSuffix(" › 重み"))
precondition(!ruleLabel.contains(first.id))
precondition(ProfileMerge.label("v2/actions/manual.always") == "表情 › 手動で表示")
precondition(ProfileMerge.label("face/ParamEyeLOpen/gain").hasSuffix(" › 開きの感度"))
precondition(ProfileMerge.label("params/m/ParamHair/response") == "Live2Dパラメータ › ParamHair › 滑らかさ")

// Compact input.
let table = (0..<10).map { "c\($0)" }
let source = UUID(), session = UUID()
let input = InputFrame(
  sessionID: source, epoch: 2, sequence: 7, captureTime: 100, duration: 33_333, faceTime: nil,
  values: ["c0": 0, "c9": 0.5, "unknown": 1], confidence: ["c9": 0.25])
let wire = WireInput(input, session: session, model: "m", revision: UUID(), table: table)
let sent = try decoder.decode(WireInput.self, from: encoder.encode(wire))
let accept: (String, Float) -> Float? = { _, v in v }
let back = sent.frame(table: table, validate: accept)!
precondition(back.sessionID == source && back.faceTime == nil)
precondition(back.values == ["c0": 0, "c9": 0.5] && back.confidence == ["c0": 1, "c9": 0.25])
// One invalid channel does not take the others with it.
let partial = sent.frame(table: table, validate: { id, v in id == "c0" ? nil : v })!
precondition(partial.values == ["c9": 0.5])
var bad = sent
bad.values.removeLast()
precondition(bad.frame(table: table, validate: accept) == nil)
bad = sent
bad.valid = Data([1])
precondition(bad.frame(table: table, validate: accept) == nil)
bad = sent
bad.valid = Data([1, 0x80])
precondition(bad.frame(table: table, validate: accept) == nil)
precondition(sent.frame(table: ["c0"], validate: accept) == nil)
// Times outside any uptime are rejected before arithmetic on them can overflow.
for edit: (inout WireInput) -> Void in [
  { $0.capture = -1 }, { $0.capture = .max }, { $0.duration = .max }, { $0.face = .max },
] {
  bad = sent
  edit(&bad)
  precondition(bad.frame(table: table, validate: accept) == nil)
}

var order = InputOrder()
precondition(order.accept(sent) && !order.accept(sent))
var next = sent
next.session = UUID()  // A route change keeps the history.
next.sequence = 6
precondition(!order.accept(next))
next.sequence = 8
precondition(order.accept(next))
next.epoch = 1
next.sequence = 9
precondition(!order.accept(next))
next.source = UUID()
precondition(order.accept(next))
// A route change or USB arrival must let a pending commit resolve, even without a camera wait.
do {
  let idle = Path(Mode())
  idle.idleStart = true
  precondition(idle.canDiscardCandidate)
  idle.commitSent = true
  precondition(!idle.canDiscardCandidate)

  let streaming = Path(Mode())
  precondition(streaming.canDiscardCandidate)
  streaming.waiting = 1_000_000
  let early = CMTime(value: 1299, timescale: 1000)
  let retry = CMTime(value: 1300, timescale: 1000)
  precondition(!streaming.allowsFrame(from: streaming, at: early))
  precondition(!streaming.allowsFrame(from: idle, at: retry))
  precondition(streaming.allowsFrame(from: streaming, at: retry))
  precondition(!streaming.canDiscardCandidate)
  streaming.commitSent = true
  precondition(!streaming.allowsFrame(from: streaming, at: retry))
  precondition(!streaming.canDiscardCandidate)
  streaming.waiting = nil
  precondition(!streaming.canDiscardCandidate)
}
print("PASS: profile migration, legacy edits, packet compatibility, negotiation, input rejection, route cancellation")
