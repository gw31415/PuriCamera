import ARKit
import AVFoundation
import simd

extension MouthCover {
  /// Project a sparse grid below the eyes in native camera coordinates. Sample
  /// metric depth directly without retaining frames or converting a full buffer.
  static func foreground(_ frame: ARFrame, anchor: ARFaceAnchor) -> Bool? {
    guard let depth = frame.capturedDepthData else { return nil }
    let map = depth.depthDataMap
    let type = CVPixelBufferGetPixelFormatType(map)
    guard type == kCVPixelFormatType_DepthFloat32 || type == kCVPixelFormatType_DepthFloat16,
      CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let bytes = CVPixelBufferGetBaseAddress(map) else { return nil }
    let stride = CVPixelBufferGetBytesPerRow(map)
    let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
    let camera = frame.camera
    let k = camera.intrinsics
    let size = camera.imageResolution
    let transform = camera.transform.inverse * anchor.transform
    let eyes = (anchor.leftEyeTransform.columns.3 + anchor.rightEyeTransform.columns.3) * 0.5
    var distances = [Float]()
    distances.reserveCapacity(15)
    for row in 0..<3 {
      for column in -2...2 {
        let offset = SIMD4<Float>(Float(column) * 0.014, -0.052 - Float(row) * 0.013, 0.016, 0)
        let point = transform * (eyes + offset)
        let z = -point.z
        guard (0.18...1.4).contains(z) else { continue }
        let u = (k[0].x * point.x / z + k[2].x) / Float(size.width)
        let v = (k[2].y - k[1].y * point.y / z) / Float(size.height)
        guard (0..<1).contains(u), (0..<1).contains(v) else { continue }
        let line = bytes.advanced(by: Int(v * Float(h)) * stride)
        let x = Int(u * Float(w))
        let measured = type == kCVPixelFormatType_DepthFloat32
          ? line.load(fromByteOffset: x * 4, as: Float.self)
          : Float(line.load(fromByteOffset: x * 2, as: Float16.self))
        if (0.08...2).contains(measured) { distances.append(z - measured) }
      }
    }
    return foreground(distances)
  }
}
