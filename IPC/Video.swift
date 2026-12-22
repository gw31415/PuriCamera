import CoreMediaIO
import Foundation

let cameraID = UUID(uuidString: "4D4E3091-595D-4434-A0E2-70D5D49E127D")!
let duration = CMTime(value: 1, timescale: 30)
func hostClock() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
func sample(_ image: CVPixelBuffer, _ pts: CMTime) -> CMSampleBuffer? {
  var desc: CMVideoFormatDescription?
  var s: CMSampleBuffer?
  var timing = CMSampleTimingInfo(
    duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
  guard
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: nil, imageBuffer: image, formatDescriptionOut: &desc) == 0, let desc,
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: image, formatDescription: desc, sampleTiming: &timing,
      sampleBufferOut: &s) == 0
  else { return nil }
  return s
}
let receipt = CMIOExtensionProperty(rawValue: "4cc_l2ok_glob_0000")

let demand = CMIOExtensionProperty(rawValue: "4cc_l2dm_glob_0000")
