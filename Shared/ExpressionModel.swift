import Foundation

/// One model's view of the common channels: its parameters, the user's rules and the
/// v0.1 per-parameter adjustments. Tests can build it from plain ranges instead of a MOC3.
struct ExpressionModel {
  struct Mapped {
    var values = [String: Float]()
    var tracked = Set<String>()
  }
  var axes: [String: ExpressionAxis]
  var rules: [ExpressionRule]
  var adjustments: [String: Adjustment]

  init(_ avatar: Avatar, _ profile: Profile) {
    let axes: [String: ExpressionAxis] = avatar.ids.reduce(into: [:]) { out, pair in
      let j = pair.value
      out[pair.key] = ExpressionAxis(
        low: csmGetParameterMinimumValues(avatar.model)[j], base: avatar.base[j],
        high: csmGetParameterMaximumValues(avatar.model)[j])
    }
    self.init(axes: axes, rules: profile.v2?.rules[profile.model] ?? [], adjustments: profile.params[profile.model] ?? [:])
  }

  init(axes: [String: ExpressionAxis], rules: [ExpressionRule] = [], adjustments: [String: Adjustment] = [:]) {
    self.axes = axes
    self.adjustments = adjustments.filter { axes[$0.key] != nil }
    // A rule that cannot run must not displace a direct path or an adjustment.
    let usable = rules.filter { $0.issue(axes: axes) == nil }
    self.rules = Self.direct(axes, rules: usable, adjustments: self.adjustments) + usable
  }

  /// ARKit-compatible parameters take the matching coefficient as is (§4). A parameter
  /// whose motion a standard parameter of the same model already carries is left to the
  /// synthesized path, so the same movement is never added twice.
  static func direct(_ axes: [String: ExpressionAxis], rules: [ExpressionRule],
                     adjustments: [String: Adjustment]) -> [ExpressionRule] {
    let taken = Set(rules.map(\.output))
    return axes.keys.sorted().compactMap { id in
      guard adjustments[id] == nil, !taken.contains(id), let name = ExpressionChannel.arkitAlias(id),
        !(ExpressionChannel.counterparts[name] ?? []).contains(where: { axes[$0] != nil }) else { return nil }
      var rule = ExpressionRule(input: "arkit." + name, output: id)
      rule.id = "arkit." + id
      rule.priority = -1000
      return rule
    }
  }

  var fixedValues: [String: Float] {
    adjustments.reduce(into: [:]) { if $1.value.fixed { $0[$1.key] = $1.value.value } }
  }

  /// 7. Maps the snapshot onto the model's parameters. Lower layers come first and are
  /// overridden by later ones; manual fixed values always win. `wasFixed` is the set of
  /// fixed parameters in the previous frame, so a released one glides back to its rule.
  func map(_ out: ExpressionEngine.Output, at t: Int64, glide: inout [String: (from: Float, at: Int64)],
           wasFixed: Set<String>, previous: [String: Float]) -> Mapped {
    let snapshot = out.values
    let ruled = Set(rules.map(\.output))
    var result = Mapped()
    // A standard parameter receives the channel of the same name.
    for (id, axis) in axes where snapshot[id] != nil && !ruled.contains(id) && adjustments[id] == nil {
      result.values[id] = axis.clamp(snapshot[id]!)
      if out.tracked.contains(id) { result.tracked.insert(id) }
    }
    // A v0.1 adjustment keeps its meaning where no rule covers the parameter. The common
    // channel is already smoothed, so no second smoothing follows it.
    for (id, a) in adjustments where !ruled.contains(id) {
      guard let axis = axes[id] else { continue }
      let source = a.source.isEmpty ? (result.values[id] ?? snapshot[id] ?? axis.base) : (snapshot[a.source] ?? axis.base)
      let x = axis.base + (source - axis.base) * a.gain * (a.invert ? -1 : 1) + a.offset
      result.values[id] = a.fixed ? a.value : min(a.hi, max(a.lo, x))
      if !a.fixed, out.tracked.contains(a.source.isEmpty ? id : a.source) { result.tracked.insert(id) }
    }
    // Rules read the snapshot only, so no output can feed back into an input.
    ExpressionRule.apply(rules, inputs: snapshot, axes: axes, values: &result.values)
    for r in rules where out.tracked.contains(r.input) { result.tracked.insert(r.output) }
    let fixed = fixedValues
    for id in wasFixed.subtracting(fixed.keys) where previous[id] != nil { glide[id] = (previous[id]!, t) }
    for (id, g) in glide {
      let u = Float(Double(t - g.at) / 1e6 / ExpressionEngine.Timing.recover)
      guard u < 1, let target = result.values[id] else { glide[id] = nil; continue }
      result.values[id] = g.from + (target - g.from) * ExpressionEngine.Timing.smooth(u)
    }
    for (id, v) in fixed {
      result.values[id] = axes[id]?.clamp(v) ?? v
      result.tracked.insert(id)
    }
    return result
  }
}
