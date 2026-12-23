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

// A viewer can open before the host even launches. The slate is a privacy
// fallback after interruption, never the first frame of a capture session.
func cameraImage(latest: CVPixelBuffer?, slate: CVPixelBuffer?, started: Bool) -> CVPixelBuffer? {
  latest ?? (started ? slate : nil)
}

// Keep a 30 Hz media clock through minor wake-up jitter. Never accumulate
// timer lateness, overlap adjacent samples, or catch up a long stall in bursts.
func cameraPTS(after last: CMTime, now: CMTime, reanchor: Bool = false) -> CMTime {
  guard last.isNumeric else { return now }
  let next = last + duration
  // A deliberate phase correction must not be undone by the jitter filter.
  if reanchor && now >= next { return now }
  return (now - next).seconds > 0.009 ? now : next
}

// Two free-running 30 Hz clocks can lock a full frame apart. On a sustained
// backlog, allow one coalescing interval so the next arrival sets the phase.
// Never hold an isolated late frame or a recovery frame after a pause.
struct CameraPhase {
  private var consecutive = 0
  private var lastAdjustment = -Double.infinity

  mutating func grace(age: Double, interval: Double, now: Double) -> Double {
    guard (0.016...0.038).contains(age), (0.020...0.046).contains(interval),
      now - lastAdjustment > 1 else {
      consecutive = 0
      return 0
    }
    consecutive += 1
    guard consecutive >= 3 else { return 0 }
    consecutive = 0
    lastAdjustment = now
    return max(0, 0.040 - age)
  }
}
