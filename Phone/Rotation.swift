import Foundation
import simd

/// Positive roll puts the left edge of the phone down. Keep phase unwrapped
/// so interpolation across ±π follows the short arc.
struct RotationFilter {
  private struct Point { let t, angle, rate: Double }
  private var history: [Point] = []
  private(set) var angle = 0.0
  private(set) var gyroOnly = false

  mutating func update(x: Double, y: Double, rate: Double, time: Double) {
    guard x.isFinite, y.isFinite, rate.isFinite, time.isFinite else { return }
    let strength = hypot(x, y)
    let gravity = atan2(-x, -y)
    if let last = history.last {
      let dt = time - last.t
      guard dt > 0 else { return }
      if dt <= 0.15 {
        angle += 0.5 * (last.rate + rate) * dt
      } else {
        history.removeAll(keepingCapacity: true)
      }
      let error = atan2(sin(gravity - angle), cos(gravity - angle))
      let weight = min(1, max(0, (strength - 0.12) / 0.38))
      // Blend back gradually after a flat placement. Gravity cannot
      // distinguish headings when the display is facing straight up.
      let gain = 1 - exp(-min(0.05, dt) * weight * weight / 0.065)
      let limit = 4.0 * min(dt, 0.05)
      angle += min(limit, max(-limit, error * gain))
    } else if strength > 0.12 {
      angle = gravity
    }
    gyroOnly = strength <= 0.12
    history.append(Point(t: time, angle: angle, rate: rate))
    if history.count > 64 { history.removeFirst(history.count - 64) }
  }

  func angle(at time: Double) -> Double? {
    guard let last = history.last else { return nil }
    if time >= last.t { return last.angle + last.rate * min(0.02, time - last.t) }
    guard let i = history.lastIndex(where: { $0.t <= time }) else { return history.first?.angle }
    let a = history[i]
    let b = history[i + 1]
    return a.angle + (b.angle - a.angle) * (time - a.t) / (b.t - a.t)
  }

  // Use ARKit's own portrait-to-landscape transform to select the
  // sign of the optical axis, including the front camera convention.
  static func corrected(_ pose: simd_quatf, quarterTurn: simd_quatf, roll: Double) -> simd_quatf {
    let direction: Float = quarterTurn.imag.z * quarterTurn.real < 0 ? -1 : 1
    let z = Float(roll.remainder(dividingBy: 2 * .pi)) * direction
    return simd_normalize(simd_quatf(angle: z, axis: SIMD3<Float>(0, 0, 1)) * pose)
  }
}
