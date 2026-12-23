import Foundation
import CoreMedia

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
print("Camera update checks passed")
