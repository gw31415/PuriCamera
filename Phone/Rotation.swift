import Foundation
import simd

/// Positive roll puts the left edge of the phone down. Keep phase unwrapped
/// so interpolation across ±π follows the short arc.
struct RotationFilter {
  private struct Point { let t, angle, rate: Double }
  private var history: [Point] = []
  private(set) var angle = 0.0
  private(set) var gyroOnly = false
  private var needsHeading = true
  private var uprightSince: Double?
  private var returning = false
  mutating func alignIfFlat(_ pose: simd_quatf, quarterTurn: simd_quatf, time: Double) {
    guard needsHeading, gyroOnly, let roll = angle(at: time) else { return }
    let axis = simd_float3x3(pose).columns.0
    guard hypot(axis.x, axis.y) > 0.5 else { return }
    let direction = quarterTurn.imag.z * quarterTurn.real < 0 ? -1.0 : 1.0
    let delta = -Double(atan2(axis.y, axis.x)) * direction - roll
    angle += delta
    history = history.map { Point(t: $0.t, angle: $0.angle + delta, rate: $0.rate) }
    needsHeading = false
  }

  mutating func update(x: Double, y: Double, rate: Double, time: Double) {
    guard x.isFinite, y.isFinite, rate.isFinite, time.isFinite else { return }
    let strength = hypot(x, y)
    if let last = history.last, time <= last.t { return }
    // Keep integrating rotation through the flat interval. Ignore transient
    // gravity directions until the phone has been lifted for 120 ms.
    if history.isEmpty {
      gyroOnly = strength < 0.30
    } else if strength < 0.20 {
      gyroOnly = true
      uprightSince = nil
    } else if gyroOnly {
      if strength < 0.32 {
        uprightSince = nil
      } else if let start = uprightSince {
        if time - start >= 0.12 {
          gyroOnly = false
          returning = true
        }
      } else {
        uprightSince = time
      }
    }
    if !gyroOnly { needsHeading = false }
    let speed = gyroOnly && abs(rate) < 0.003 ? 0 : rate
    let gravity = atan2(-x, -y)
    if let last = history.last {
      let dt = time - last.t
      guard dt > 0 else { return }
      if dt <= 0.15 {
        angle += 0.5 * (last.rate + speed) * dt
      } else {
        history.removeAll(keepingCapacity: true)
      }
      let error = atan2(sin(gravity - angle), cos(gravity - angle))
      let weight = gyroOnly ? 0 : min(1, max(0, (strength - 0.18) / 0.32))
      // Blend back gradually after a flat placement. Gravity cannot
      // distinguish headings when the display is facing straight up.
      let gain = 1 - exp(-min(0.05, dt) * weight * weight / 0.065)
      if !gyroOnly && abs(error) < 0.035 { returning = false }
      let limit = (returning ? 1.8 : 4.0) * min(dt, 0.05)
      angle += min(limit, max(-limit, error * gain))
    } else if !gyroOnly {
      angle = gravity
    }
    history.append(Point(t: time, angle: angle, rate: speed))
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

  /// Model angles relative to `center` in degrees. Positive pitch looks up.
  /// Face and body use clockwise-positive roll, opposite to camera-space Z.
  static func angles(_ orientation: simd_quatf, center: simd_quatf) -> SIMD3<Float> {
    let m = simd_float3x3(orientation * center.inverse)
    return SIMD3<Float>(
      atan2(m.columns.2.x, m.columns.2.z), asin(max(-1, min(1, m.columns.2.y))),
      -atan2(m.columns.0.y, m.columns.1.y)) * (180 / Float.pi)
  }
}
