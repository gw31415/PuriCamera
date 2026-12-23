import Foundation
import CoreMedia
import CoreVideo

precondition(cameraID.uuidString == "6D7CB7EA-6247-4FBD-977D-6DA1A2DA9687")
for requested in [false, true] {
  for viewers: Int? in [nil, -1, 0, 1, 2] {
    for version in ["36", "37", "38", "?"] {
      let allowed = CameraUpdate.permitsReplacement(
        requested: requested, installed: "37", bundled: version, viewers: viewers)
      precondition(allowed == (requested && viewers == 0 && version == "38"))
    }
  }
}
func ms(_ t: Int64) -> CMTime { CMTime(value: t, timescale: 1000) }
precondition(acceptsFrame(ms(101), since: ms(100), after: .invalid, now: ms(102)))
precondition(!acceptsFrame(ms(99), since: ms(100), after: .invalid, now: ms(102)))
precondition(!acceptsFrame(ms(101), since: .invalid, after: .invalid, now: ms(102)))
precondition(!acceptsFrame(ms(101), since: ms(100), after: ms(101), now: ms(102)))
precondition(!acceptsFrame(ms(103), since: ms(100), after: .invalid, now: ms(102)))
precondition(!acceptsFrame(ms(100), since: ms(100), after: .invalid, now: ms(350)))
func pixel() -> CVPixelBuffer {
  var buffer: CVPixelBuffer?
  precondition(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer) == 0)
  return buffer!
}
let slate = pixel(), background = pixel()
precondition(cameraImage(latest: nil, slate: slate, started: false) == nil)
precondition(cameraImage(latest: background, slate: slate, started: false) === background)
precondition(cameraImage(latest: nil, slate: slate, started: true) === slate)
precondition(cameraImage(latest: background, slate: slate, started: true) === background)



precondition(cameraPTS(after: .invalid, now: ms(100)) == ms(100))
precondition(cameraPTS(after: ms(100), now: ms(130)) == ms(100) + duration)
precondition(cameraPTS(after: ms(100), now: ms(138)) == ms(100) + duration)
precondition(cameraPTS(after: ms(100), now: ms(160)) == ms(160))

precondition(cameraPTS(after: ms(100), now: ms(138), reanchor: true) == ms(138))
precondition(cameraPTS(after: ms(100), now: ms(130), reanchor: true) == ms(100) + duration)

var phase = CameraPhase()
for i in 0...1 {
  precondition(phase.grace(age: 0.029, interval: 0.033, now: Double(i)*0.033) == 0)
}
precondition(phase.grace(age: 0.029, interval: 0.033, now: 0.066) > 0)
for i in 3...30 {
  precondition(phase.grace(age: 0.029, interval: 0.033, now: Double(i)*0.033) == 0)
}
for i in 1...6 {
  precondition(phase.grace(age: 0.025, interval: 1, now: Double(i)+1) == 0)
}
print("Camera update checks passed")
