import AppKit
import CoreImage
import CoreVideo
import Foundation

@testable import PuriCamera

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let file = try ModelFile(root)
let sets = try JSONDecoder().decode(
  [[Float]].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
for preview in [false, true] {
  let r = try Renderer(Avatar(file), preview: preview)
  let ctx = CIContext()
  var ms = [Double]()
  var gpu = [Double]()
  var frames = [Data]()
  for i in 0..<sets.count {
    try autoreleasepool {
      let start = DispatchTime.now().uptimeNanoseconds
      guard let b = r.draw(sets[i]) else { throw Failure("draw failed") }
      precondition(
        CVPixelBufferGetWidth(b) == (preview ? 640 : 1280)
          && CVPixelBufferGetHeight(b) == (preview ? 360 : 720))
      ms.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
      gpu.append(r.gpuTime)
      if [0, 100, 189, 227].contains(i) {
        let ci = CIImage(cvPixelBuffer: b)
        let data = ctx.pngRepresentation(
          of: ci, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())!
        frames.append(data)
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[3] + "-\(preview)-\(i).png"))
      }
    }
  }
  ms.sort()
  gpu.sort()
  precondition(Set(frames).count > 2)
  print(
    preview ? "640x360" : "1280x720", ms.count, "frames, render p50/p95 ms", ms[ms.count / 2],
    ms[ms.count * 95 / 100], "GPU p95 ms", gpu[gpu.count * 95 / 100])
}
