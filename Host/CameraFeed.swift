import AVFoundation
import SwiftUI

/// Only hold the latest buffer, even if the main queue is blocked. This is a
/// tap on successful sink enqueues, not another CMIO viewer (which would keep
/// the iPhone streaming after a call ends).
final class CameraFeed {
  static let shared = CameraFeed()
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var observing = false
  private var pending = false

  func publish(_ image: CVPixelBuffer?) {
    lock.lock()
    latest = image
    let schedule = observing && !pending
    if schedule { pending = true }
    lock.unlock()
    if schedule {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.lock.lock()
        self.pending = false
        let visible = self.observing
        let image = self.latest
        self.lock.unlock()
        if visible { FloatingPreview.shared.receive(image) }
      }
    }
  }

  func observe(_ enabled: Bool) -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    observing = enabled
    return enabled ? latest : nil
  }
}

struct CameraFeedView: NSViewRepresentable {
  let video: AVSampleBufferDisplayLayer

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    view.layer = video
    view.wantsLayer = true
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {
    if view.layer !== video { view.layer = video }
  }
}
