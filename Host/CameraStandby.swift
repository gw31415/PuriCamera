import CoreImage
import CoreVideo
import Foundation

/// The extension repeats its last accepted frame for three seconds. Feed it
/// an immutable background once per second, only while a viewer is present.
final class CameraStandby {
  private let gpu = DispatchQueue(label: "puri.camera.background", qos: .userInitiated)
  private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
  private var lastLive: CVPixelBuffer?
  private var still: CVPixelBuffer?
  private var source: CameraBackground?
  private var timer: DispatchWorkItem?
  private var generation: UInt64 = 0
  private var leaving: Double?
  private var returning: Double?
  private(set) var onScreen = false

  static func buffer() -> CVPixelBuffer? {
    var output: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
      kCVPixelBufferMetalCompatibilityKey: true
    ] as CFDictionary, &output)
    return output
  }

  static func background(_ source: CameraBackground?) -> CVPixelBuffer? {
    guard let output = buffer(), CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(output, []) }
    guard let bytes = CVPixelBufferGetBaseAddress(output),
      let context = CGContext(data: bytes, width: 1280, height: 720, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(output), space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { return nil }
    let rect = CGRect(x: 0, y: 0, width: 1280, height: 720)
    context.setFillColor(red: 0.12, green: 0.18, blue: 0.26, alpha: 1)
    context.fill(rect)
    if let source { context.draw(source.image, in: rect) }
    return output
  }

  func blend(_ image: CVPixelBuffer, over bg: CVPixelBuffer, amount: Double) -> CVPixelBuffer {
    guard amount < 1 else { return image }
    guard amount > 0, let out = Self.buffer() else { return bg }
    let result = CIImage(cvPixelBuffer: bg).applyingFilter("CIDissolveTransition", parameters: [
      kCIInputTargetImageKey: CIImage(cvPixelBuffer: image),
      kCIInputTimeKey: amount * amount * (3 - 2 * amount)
    ])
    Self.context.render(result, to: out)
    return out
  }

  // Capture only the pixels and a timestamp for the path's GPU queue.
  func entrance() -> ((CVPixelBuffer) -> CVPixelBuffer)? {
    guard let still, onScreen || returning != nil else { return nil }
    let amount = returning.map { (now() - $0) / 0.35 } ?? 0.04
    if amount >= 1 {
      returning = nil
      self.still = nil
      source = nil
      return nil
    }
    return { [self] image in blend(image, over: still, amount: amount) }
  }

  // Prime a resumed live session before requesting new iPhone frames. Never
  // insert a background into an ongoing call when a second viewer joins.
  func prime(_ background: CameraBackground?, camera: CameraOut) {
    guard lastLive == nil, !onScreen, let bg = Self.background(background),
      camera.send(bg) != nil else { return }
    source = background
    still = bg
    onScreen = true
  }

  func delivered(_ frame: CVPixelBuffer) {
    if onScreen { returning = now() }
    onScreen = false
    cancel()
    lastLive = frame
  }

  private func cancel() {
    if timer != nil || leaving != nil { generation &+= 1 }
    timer?.cancel()
    timer = nil
    leaving = nil
  }

  func reset() {
    cancel()
    generation &+= 1
    returning = nil
    lastLive = nil
    still = nil
    source = nil
    onScreen = false
  }

  func show(_ background: CameraBackground?, session: Session) {
    cancel()
    generation &+= 1
    returning = nil
    if source !== background { still = nil; source = background }
    leaving = lastLive == nil ? nil : now()
    tick(session)
  }

  private func tick(_ session: Session) {
    guard session.needsBackground else { return }
    let token = generation
    let current = still, backdrop = source, prior = lastLive
    let amount = leaving.map { max(0, 1 - (now() - $0) / 0.45) } ?? 0
    gpu.async { [weak self, weak session] in
      guard let self, let bg = current ?? Self.background(backdrop) else { return }
      let image = prior.map { self.blend($0, over: bg, amount: amount) } ?? bg
      work.async { [weak self, weak session] in
        guard let self, let session, self.generation == token, session.needsBackground else { return }
        self.still = bg
        let sent = session.camera.send(image) != nil
        if sent { self.onScreen = true }
        if amount == 0 { self.lastLive = nil }
        let next = DispatchWorkItem { [weak self, weak session] in
          guard let self, let session, self.generation == token else { return }
          self.tick(session)
        }
        self.timer = next
        work.asyncAfter(deadline: .now() + (sent && amount == 0 ? 1.0 : 1.0 / 30), execute: next)
      }
    }
  }
}

extension Session {
  var needsBackground: Bool {
    active == nil && candidate?.waiting == nil && Studio.shared.current.tracking?.fadeExit != false
      && camera.queue != nil && !camera.idle
  }

  func setupCamera() {
    camera.demandChanged = { [weak self] in
      guard let self else { return }
      if self.camera.idle { CameraFeed.shared.publish(nil) }
      if self.active != nil, self.paused, self.candidate?.waiting == nil, !self.camera.idle,
        Studio.shared.current.tracking?.fadeExit != false {
        self.standby.prime(CameraBackground.current, camera: self.camera)
      }
      if let active = self.active { self.offer(active) }
      if let candidate = self.candidate, candidate.selected { self.offer(candidate) }
      self.syncDemand()
      self.refreshCamera()
    }
    camera.received = { [weak self] in self?.received() }
    Studio.shared.cameraBackdropChanged = { [weak self] in self?.refreshCamera() }
    refreshCamera()
  }

  func refreshCamera() {
    guard Studio.shared.current.tracking?.fadeExit != false else {
      let clearStandby = standby.onScreen && candidate?.waiting == nil
      standby.reset()
      if active == nil && (candidate == nil || clearStandby) {
        camera.stop()
        if candidate != nil { try? camera.start() }
      }
      return
    }
    if camera.queue == nil { try? camera.start() }
    if camera.queue == nil || camera.idle { standby.reset(); return }
    if needsBackground { standby.show(CameraBackground.current, session: self) }
  }
}
