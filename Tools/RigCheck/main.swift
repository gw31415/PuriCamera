import Foundation
@testable import PuriCamera

var failures = 0
func check(_ ok: Bool, _ text: String) {
  if !ok {
    failures += 1
    print("FAIL: \(text)")
  }
}

let file = try ModelFile(URL(fileURLWithPath: "ArchChan/arch chan model0.model3.json"))
var profile = Profile()
profile.model = file.id

// The legacy channels are already mapped. The smile axes have distinct synthesized
// inputs but no default assignment, so they must remain proposals until confirmed.
let real = try RigAnalyzer.analyze(file, profile: profile)
let suggestions = Dictionary(uniqueKeysWithValues: real.map { ($0.output, $0) })
check(Set(suggestions.keys) == ["ParamCheek", "ParamEyeLSmile", "ParamEyeRSmile"], "ArchChan unassigned axes")
check(suggestions["ParamEyeLSmile"]?.input == "face.eyeLSmile"
  && suggestions["ParamEyeRSmile"]?.input == "face.eyeRSmile", "smile proposals respect both sides")
check(real.allSatisfy { $0.decision == .pending }, "no suggestions are applied automatically")
check(suggestions["ParamCheek"].map { $0.confidence < 0.6 } == true, "cheek stays tentative")
check(real.first?.lowChanges != nil, "probe ran")
let effects = try RigAnalyzer.measure(file, only: ["ParamAngleX"])
check(effects["ParamAngleX"].map { $0.low || $0.high } == true, "probe sees a head turn")

// Synthetic IDs and effects.
let ids = ["MyMouthPucker", "TongueP", "P1", "EyeOpen", "CustomX", "MouseX", "Fixed_MouthX", "ParamEyeLSmile2"]
let axes = ids.map { ModelAxis(id: $0, low: -1, base: 0, high: 1) }
let labels = ["CustomX": "右目の笑い", "P1": "謎"]
profile.params[file.id] = ["Fixed_MouthX": Adjustment(fixed: true)]
let effect = ["MyMouthPucker": RigEffect(low: false, high: true), "TongueP": RigEffect(low: false, high: false)]
let found = RigAnalyzer.suggest(axes, labels: labels, effects: effect, profile: profile, model: file.id)
let byID = Dictionary(uniqueKeysWithValues: found.map { ($0.output, $0) })
check(Set(byID.keys) == ["MyMouthPucker", "TongueP", "CustomX", "ParamEyeLSmile2"], "unknown and protected: \(byID.keys)")
check(byID["MyMouthPucker"]?.input == "face.lipRound", "pucker")
check(byID["CustomX"]?.input == "face.eyeRSmile", "Japanese label")
check(byID["MyMouthPucker"]?.rule?.minimum == 0, "unchanged side stays at default")
check(byID["TongueP"].map { $0.confidence < 0.6 } == true, "no visible change lowers confidence")
var tuned = byID["CustomX"]!
tuned.gain = 9
tuned.strength = 0.5
check(tuned.rule.map { $0.high == 0.5 && $0.minimum == -0.5 && $0.maximum == 0.5 } == true, "bounded gain and range")

// Review, apply and staleness.
var manual = ExpressionRule(input: "face.smile", output: "P1")
manual.weight = 0
profile.expression.rules[file.id] = [manual]
let original = profile
var record = RigRecord()
record.disabled = ["TongueP"]
record.replace(found, profile: profile, model: file.id)
check(record.candidates.first { $0.id == "TongueP" }?.decision == .disabled, "disabled is remembered")
check(!record.apply(to: &profile, model: file.id) && profile == original, "nothing confirmed, nothing written")
record.decide("MyMouthPucker", .confirmed)
record.decide("CustomX", .confirmed)
record.decide("ParamEyeLSmile2", .rejected)

var other = profile
other.model = "another"
var copy = record
check(!copy.apply(to: &other, model: file.id), "other model rejected")
var changed = profile
changed.params[file.id]?["Fixed_MouthX"]?.value = 0.3
check(!copy.apply(to: &changed, model: file.id), "changed draft rejected")

check(record.apply(to: &profile, model: file.id), "apply")
let rules = profile.expression.rules[file.id] ?? []
check(rules.first == manual && Set(rules.map(\.output)) == ["P1", "MyMouthPucker", "CustomX"], "only confirmed")

// Persistence is separate from the profile and keyed by model.
let suite = "PuriCamera.RigCheck.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
record.save(file, defaults)
check(RigRecord.load(file, defaults) == record, "round trip")
check(RigRecord.key(file).contains(file.manifest) && RigRecord.key(file).contains(file.id), "key")
// Leaving a draft and discarding it must retain both candidates and their decisions.
let reopened = RigRecord.load(file, defaults)
check(reopened.added.isEmpty && reopened.candidates == copy.candidates, "draft is not applied")
check(reopened.projected(profile, model: file.id).added.count == 2, "pending additions survive page close")
RigRecord.confirm(original, file: file, defaults: defaults)
check(RigRecord.load(file, defaults) == reopened, "discard addition")
RigRecord.confirm(other, file: file, defaults: defaults)
check(RigRecord.load(file, defaults) == reopened, "other model cannot confirm")
RigRecord.confirm(profile, file: file, defaults: defaults)
let committed = RigRecord.load(file, defaults)
check(committed.added.count == 2 && !committed.stale(profile, model: file.id), "confirmed rules")
check(committed.candidates.contains { $0.decision == .rejected }, "independent decision retained")
var undone = profile
committed.undo(in: &undone, model: file.id)
check(undone == original && committed.projected(undone, model: file.id).added.isEmpty, "draft undo")
RigRecord.confirm(profile, file: file, defaults: defaults)
check(RigRecord.load(file, defaults) == committed, "discard undo")
RigRecord.confirm(undone, file: file, defaults: defaults)
check(RigRecord.load(file, defaults).added.isEmpty, "applied undo")
RigRecord.delete(file, defaults)
RigRecord.confirm(profile, file: file, defaults: defaults)
check(RigRecord.load(file, defaults) == RigRecord(), "delete")

// Undo keeps a rule the user edited after it was added.
var edited = profile
edited.expression.rules[file.id]![1].weight = 0.5
let kept = edited.expression.rules[file.id]![1]
record.undo(in: &edited, model: file.id)
check(edited.expression.rules[file.id] == [manual, kept], "undo does not clobber")
record.undo(in: &profile, model: file.id)
check(profile.expression == original.expression, "rollback")

defaults.removePersistentDomain(forName: suite)
print(failures == 0 ? "Rig checks passed" : "\(failures) rig checks failed")
exit(failures == 0 ? 0 : 1)
