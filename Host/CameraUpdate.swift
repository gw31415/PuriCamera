// A normal launch or first-time activation must never approve a replacement.
enum CameraUpdate {
  static func permitsReplacement(
    requested: Bool, installed: String, bundled: String, viewers: Int?
  ) -> Bool {
    guard requested, viewers == 0, let old = Int(installed), let new = Int(bundled)
    else { return false }
    return new > old
  }
}
