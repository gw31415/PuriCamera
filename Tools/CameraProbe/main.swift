import CoreImage
import CoreMediaIO
import Foundation

final class CameraOut {
  var device: UInt32 = 0, stream: UInt32 = 0
  var queue: CMSimpleQueue?
  func address(_ key: UInt32) -> CMIOObjectPropertyAddress {
    .init(mSelector: key, mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
  }
  func ids(_ id: UInt32, _ key: UInt32) -> [UInt32] {
    var a = address(key)
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(id, &a, 0, nil, &size) == 0, size > 0 else { return [] }
    var v = [UInt32](repeating: 0, count: Int(size) / 4)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &a, 0, nil, size, &used, &v) == 0 else { return [] }
    return v
  }
  func text(_ id: UInt32, _ key: UInt32) -> String? {
    var a = address(key)
    var s: Unmanaged<CFString>?
    var used: UInt32 = 0
    guard
      CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout.size(ofValue: s)), &used, &s)
        == 0
    else { return nil }
    return s?.takeRetainedValue() as String?
  }
}
let io = CameraOut()
for d in io.ids(UInt32(kCMIOObjectSystemObject), UInt32(kCMIOHardwarePropertyDevices)) {
  guard
    io.text(d, UInt32(kCMIODevicePropertyDeviceUID))?.lowercased()
      == cameraID.uuidString.lowercased()
  else { continue }
  let streams = io.ids(d, UInt32(kCMIODevicePropertyStreams))
  print("PuriCamera", d, streams)
  for s in streams where io.ids(s, UInt32(kCMIOStreamPropertyDirection)).first == 1 {
    var ref: Unmanaged<CMSimpleQueue>?
    let status = CMIOStreamCopyBufferQueue(s, { _, _, _ in }, nil, &ref)
    guard status == 0, let q = ref?.takeRetainedValue() else {
      print("queue", status)
      exit(2)
    }
    let rc = CMIODeviceStartStream(d, s)
    print("start", rc)
    guard rc == 0 else { exit(3) }
    var prev: UInt64 = 0
    var repeatRun = 0
    var longest = 0
    var blank = 0
    var events = 0
    var count = 0
    var real = 0
    var hashes = Set<UInt64>()
    let until = Date().addingTimeInterval(Double(CommandLine.arguments.last!) ?? 6)
    while Date() < until {
      RunLoop.current.run(until: Date().addingTimeInterval(0.015))
      while let ptr = CMSimpleQueueDequeue(q) {
        let sample = Unmanaged<CMSampleBuffer>.fromOpaque(ptr).takeRetainedValue()
        guard let im = sample.imageBuffer else { continue }
        count += 1
        CVPixelBufferLockBaseAddress(im, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(im, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(im)!
        var h: UInt64 = 0
        var colors = Set<UInt32>()
        for y in stride(from: 0, to: CVPixelBufferGetHeight(im), by: 16) {
          let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(im)).assumingMemoryBound(
            to: UInt32.self)
          for x in stride(from: 0, to: CVPixelBufferGetWidth(im), by: 16) {
            colors.insert(row[x])
            h = h &* 31 &+ UInt64(row[x])
          }
        }
        if h == prev {
          repeatRun += 1
          longest = max(longest, repeatRun)
        } else {
          repeatRun = 0
        }
        prev = h
        if colors.count <= 20 {
          if blank == 0 {
            events += 1
            print("blank", count, colors)
          }
          blank += 1
        } else {
          blank = 0
        }
        if colors.count > 20 {
          real += 1
          hashes.insert(h)
        }
        if count == 1 { print(CVPixelBufferGetWidth(im), CVPixelBufferGetHeight(im), colors.count) }
      }
    }
    CMIODeviceStopStream(d, s)
    print("max duplicate", longest, "blank starts", events)
    print("frames", count, "avatar", real, "different", hashes.count)
    exit(0)
  }
}
print("camera unavailable")
