// Run with Scripts/check-shared Preview. No CMIO viewer or iPhone required.
import AppKit
import AVFoundation
@testable import PuriCamera

MainActor.assumeIsolated {
  _ = NSApplication.shared
  let feed = CameraFeed.shared
  let window = FloatingPreview.shared
  let first = CameraStandby.background(nil)!
  let next = CameraStandby.background(nil)!
  feed.publish(first)
  feed.publish(next)
  precondition(feed.observe(false) == nil)
  precondition(feed.observe(true) === next)
  _ = feed.observe(false)
  window.show()
  precondition(window.cameraLayer != nil, "an already active camera appears on the opening turn")
  RunLoop.current.run(until: Date().addingTimeInterval(0.3))
  let layer = window.cameraLayer!
  precondition(layer.isReadyForDisplay, "camera layer must receive the existing buffer")
  feed.publish(first)
  RunLoop.current.run(until: Date().addingTimeInterval(0.1))
  precondition(window.cameraLayer === layer, "new frames reuse the current layer")
  window.toggle()
  precondition(window.cameraLayer == nil)
  window.show()
  precondition(window.cameraLayer != nil, "reopening uses the current camera buffer")
  let editor = UUID()
  window.edit(editor, nil, key: "ParamAngleX", reveal: false)
  precondition(window.cameraLayer == nil, "edits keep a separate preview")
  window.finish(editor)
  precondition(window.cameraLayer != nil, "leaving the editor restores the feed immediately")
  feed.publish(nil)
  RunLoop.current.run(until: Date().addingTimeInterval(0.1))
  precondition(window.cameraLayer == nil && feed.observe(true) == nil, "idle camera clears stale pixels")
  window.toggle()
  print("Preview open, live output, reopen, draft and idle checks passed")
}
