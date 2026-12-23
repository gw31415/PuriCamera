import Foundation
import simd

let axis = SIMD3<Float>(0, 0, 1)
let head =
  simd_quatf(angle: 0.37, axis: axis) * simd_quatf(angle: 0.25, axis: SIMD3<Float>(0, 1, 0))
for sign: Float in [1, -1] {
  let quarter = simd_quatf(angle: sign * .pi / 2, axis: axis)
  var filter = RotationFilter()
  for i in 0...1200 {
    let t = Double(i) * 0.01
    let theta = t * .pi / 2
    filter.update(x: -sin(theta), y: -cos(theta), rate: .pi / 2, time: t)
    precondition(abs(filter.angle - theta) < 0.0001)
    if i > 0 {
      precondition(abs(filter.angle(at: t - 0.005)! - (theta - 0.005 * .pi / 2)) < 0.0001)
    }
    let raw = simd_quatf(angle: -sign * Float(theta), axis: axis) * head
    let fixed = RotationFilter.corrected(raw, quarterTurn: quarter, roll: filter.angle)
    precondition(abs(simd_dot(fixed.vector, head.vector)) > 0.99999)
  }
}
var f = RotationFilter()
f.update(x: 0, y: -1, rate: 0, time: 0)
for i in 1...100 {
  f.update(x: 0.01, y: 0.02, rate: -1, time: Double(i) / 100)
}
precondition(f.gyroOnly && abs(f.angle + 0.995) < 0.00001)
let start = f.angle
f.update(x: 0, y: 0, rate: 100, time: 0.99)
f.update(x: .nan, y: 0, rate: 0, time: 2)
precondition(f.angle == start)
for i in 101...300 {
  let old = f.angle
  f.update(x: -1, y: 0, rate: 0, time: Double(i) / 100)
  precondition(abs(f.angle - old) < 0.046)
}
precondition(abs(f.angle - .pi / 2) < 0.0001)
let old = f.angle
f.update(x: 0, y: 0, rate: 4, time: 10)
precondition(f.angle == old)
// Head angles: positive x turns toward +x, positive y looks up, positive z rolls clockwise.
let neutral = simd_quatf(angle: 0, axis: axis)
func expect(_ pose: simd_quatf, center: simd_quatf, _ degrees: SIMD3<Float>) {
  let v = RotationFilter.angles(pose, center: center)
  precondition(simd_length(v - degrees) < 0.001, "angles \(v), expected \(degrees)")
}
let turn = Float.pi / 9
let right = SIMD3<Float>(1, 0, 0)
let up = SIMD3<Float>(0, 1, 0)
for center in [neutral, head] {
  expect(center, center: center, [0, 0, 0])
  expect(simd_quatf(angle: turn, axis: up) * center, center: center, [20, 0, 0])
  expect(simd_quatf(angle: -turn, axis: right) * center, center: center, [0, 20, 0])
  expect(simd_quatf(angle: turn, axis: right) * center, center: center, [0, -20, 0])
  expect(simd_quatf(angle: turn, axis: axis) * center, center: center, [0, 0, -20])
  expect(simd_quatf(angle: -turn, axis: axis) * center, center: center, [0, 0, 20])
}
print(
  "PASS: head angle signs, 3 revolutions, both camera signs, head pose, interpolation, flat gyro, invalid samples, recovery, gap"
)
