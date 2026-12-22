import Foundation

enum Mount: String {
  case portrait = "縦"
  case leftEdgeDown = "横・左辺が下"
  case rightEdgeDown = "横・右辺が下"
  case upsideDown = "逆さ"

  static func detect(x: Double, y: Double) -> Mount? {
    // Ignore near-flat placement and diagonals between stable orientations.
    guard max(abs(x), abs(y)) > 0.48, abs(abs(x) - abs(y)) > 0.14 else { return nil }
    if abs(x) > abs(y) { return x < 0 ? .leftEdgeDown : .rightEdgeDown }
    return y < 0 ? .portrait : .upsideDown
  }
}

struct RotationFilter {
  private(set) var mount = Mount.portrait
  private var pending: Mount?
  private var since = 0.0

  mutating func update(x: Double, y: Double, time: Double) -> Bool {
    guard let next = Mount.detect(x: x, y: y), next != mount else {
      pending = nil
      return false
    }
    if pending != next {
      pending = next
      since = time
      return false
    }
    guard time - since >= 0.18 else { return false }
    mount = next
    pending = nil
    return true
  }
}
