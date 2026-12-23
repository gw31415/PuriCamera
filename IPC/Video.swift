import CoreMediaIO
import Foundation

let cameraID = UUID(uuidString: "6D7CB7EA-6247-4FBD-977D-6DA1A2DA9687")!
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

// A consume request can span a viewer restart. Judge the frame, not the request.
func acceptsFrame(_ pts: CMTime, since start: CMTime, after last: CMTime, now: CMTime) -> Bool {
  start.isNumeric && pts.isNumeric && pts >= start && pts <= now
    && (now - pts).seconds < 0.25 && (!last.isValid || pts > last)
}
