import Foundation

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
print("Camera update checks passed")
