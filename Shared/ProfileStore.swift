import Foundation

/// Persisted settings. `profile.v1` is only ever read, so an older build keeps working.
enum ProfileStore {
  static let key = "profile.v2", previousKey = "profile.v1"

  /// A profile without expression settings behaves as v0.1 did.
  static func upgraded(_ profile: Profile) -> Profile {
    var p = profile
    if p.v2 == nil { p.v2 = ExpressionSettings(preset: .legacy) }
    return p
  }
  static func decode(_ data: Data) -> Profile? {
    (try? JSONDecoder().decode(Profile.self, from: data)).map(upgraded)
  }
  static func load(_ defaults: UserDefaults) -> Profile {
    if let p = defaults.data(forKey: key).flatMap(decode) { return p }
    if let p = defaults.data(forKey: previousKey).flatMap(decode) {
      save(p, defaults)
      return p
    }
    return Profile()
  }
  /// Switches the stored version only after the new bytes read back as the same profile.
  @discardableResult static func save(_ profile: Profile, _ defaults: UserDefaults) -> Bool {
    guard let data = try? JSONEncoder().encode(profile), decode(data) == upgraded(profile) else {
      return false
    }
    defaults.set(data, forKey: key)
    return true
  }
  /// Applies an edit from a v0.1 peer, which cannot express v2. Nil when the edit targets a
  /// parameter that composite rules drive, because applying it would not mean what it shows.
  static func merge(_ current: Profile, legacy next: Profile) -> Profile? {
    let ruled = Set((current.v2?.rules[next.model] ?? []).map(\.output))
    let old = current.params[next.model] ?? [:], new = next.params[next.model] ?? [:]
    guard !ruled.contains(where: { old[$0] != new[$0] }) else { return nil }
    var merged = next
    merged.v2 = current.v2
    return upgraded(merged)
  }
}
