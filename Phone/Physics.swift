import Foundation
import simd

// Hiyori uses horizontal / angular inputs and angle outputs. A constrained
// particle chain follows the anchor, retaining momentum across route changes.
final class Dynamics {
  struct Ref: Decodable { let Id: String }
  struct Input: Decodable {
    let Source: Ref
    let Weight: Float
    let `Type`: String
    let Reflect: Bool
  }
  struct Output: Decodable {
    let Destination: Ref
    let VertexIndex: Int
    let Scale, Weight: Float
    let Reflect: Bool
  }
  struct Vertex: Decodable { let Mobility, Delay, Acceleration, Radius: Float }
  struct Range: Decodable { let Minimum, Maximum, Default: Float }
  struct Norm: Decodable { let Position, Angle: Range }
  struct Chain: Decodable {
    let Input: [Dynamics.Input]
    let Output: [Dynamics.Output]
    let Vertices: [Vertex]
    let Normalization: Norm
  }
  struct File: Decodable { let PhysicsSettings: [Chain] }
  typealias V = SIMD2<Float>
  let chains: [Chain]
  var positions = [[V]](), velocity = [[V]]()
  init() throws {
    guard
      let url = Bundle.main.url(
        forResource: "hiyori_pro_t11", withExtension: "physics3.json", subdirectory: "Hiyori")
    else { throw Failure("物理設定がありません") }
    chains = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).PhysicsSettings
    for c in chains {
      var y: Float = 0
      positions.append(
        c.Vertices.map { v in
          y += v.Radius
          return V(0, y)
        })
      velocity.append(Array(repeating: .zero, count: c.Vertices.count))
    }
  }
  func apply(_ values: inout [String: Float], _ avatar: Avatar) {
    for (i, c) in chains.enumerated() {
      var x: Float = 0
      var angle: Float = 0
      for m in c.Input {
        guard let j = avatar.ids[m.Source.Id] else { continue }
        let value = values[m.Source.Id] ?? avatar.base[j]
        let maxValue = csmGetParameterMaximumValues(avatar.model)[j]
        let minValue = csmGetParameterMinimumValues(avatar.model)[j]
        let mid = (maxValue + minValue) / 2
        let ratio = min(1, max(-1, (value - mid) / max(0.0001, maxValue - mid)))
        let range = m.Type == "X" ? c.Normalization.Position : c.Normalization.Angle
        let extent = ratio > 0 ? range.Maximum - range.Default : range.Default - range.Minimum
        let v = (range.Default + ratio * extent) * m.Weight * 0.01 * (m.Reflect ? 1 : -1)
        if m.Type == "X" { x += v } else { angle += v * .pi / 180 }
      }
      let gravity = V(sin(angle), cos(angle))
      positions[i][0] = V(x, 0)
      for j in 1..<c.Vertices.count {
        let v = c.Vertices[j]
        let old = positions[i][j]
        let parent = positions[i][j - 1]
        let delta = old + velocity[i][j] + gravity * (v.Acceleration * v.Delay * v.Delay) - parent
        let next =
          parent + (simd_length(delta) > 0.0001 ? simd_normalize(delta) : gravity) * v.Radius
        velocity[i][j] = (next - old) * min(0.98, v.Mobility)
        positions[i][j] = next
      }
      for out in c.Output {
        let j = out.VertexIndex
        guard j > 0, j < positions[i].count else { continue }
        let a = j == 1 ? gravity : positions[i][j - 1] - positions[i][j - 2]
        let b = positions[i][j] - positions[i][j - 1]
        let theta = atan2(a.x * b.y - a.y * b.x, simd_dot(a, b))
        let id = out.Destination.Id
        let old = values[id] ?? 0
        values[id] = old + (theta * out.Scale * (out.Reflect ? -1 : 1) - old) * out.Weight * 0.01
      }
    }
  }
}
