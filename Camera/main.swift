import CoreMediaIO
import Foundation
import Security
import os

let serial = DispatchQueue(label: "dev.amas.camera.output", qos: .userInteractive)
final class Provider: NSObject, CMIOExtensionProviderSource, CMIOExtensionDeviceSource {
  lazy var provider = CMIOExtensionProvider(source: self, clientQueue: serial)
  lazy var device = CMIOExtensionDevice(
    localizedName: "PuriCamera", deviceID: cameraID, legacyDeviceID: nil, source: self)
  let input = Stream(true), output = Stream(false)
  var latest: CVPixelBuffer?
  var stamp = CMTime.invalid
  var pending = false
  var outputStart = CMTime.invalid
  var started = false
  var lastOutput = CMTime.invalid
  var presented = CMTime.invalid
  var phase = CameraPhase()
  var reanchor = false
  #if DEBUG
  private let timing = Logger(subsystem:"dev.amas.PuriCamera.macOS.Camera", category:"timing")
  #endif
  var timer: DispatchSourceTimer?
  var slate: CVPixelBuffer?
  func setup() throws {
    input.owner = self
    output.owner = self
    try device.addStream(output.stream)
    try device.addStream(input.stream)
    try provider.addDevice(device)
    CVPixelBufferCreate(
      nil, 1280, 720, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary, &slate)
    if let slate {
      CVPixelBufferLockBaseAddress(slate, [])
      CVPixelBufferGetBaseAddress(slate)?.assumingMemoryBound(to: UInt32.self).initialize(
        repeating: 0xff17_2435, count: CVPixelBufferGetBytesPerRow(slate) * 720 / 4)
      CVPixelBufferUnlockBaseAddress(slate, [])
    }
  }
  func outputChanged() {
    if output.users == 0 {
      outputStart = .invalid
      timer?.cancel()
      timer = nil
      latest = nil
      stamp = .invalid
      return
    }
    guard timer == nil else { return }
    started = false
    lastOutput = .invalid
    presented = .invalid
    phase = CameraPhase()
    reanchor = false
    outputStart = hostClock()
    let timer = DispatchSource.makeTimerSource(queue: serial)
    self.timer = timer
    timer.schedule(deadline: input.users > 0 ? .now() : .distantFuture, repeating: .nanoseconds(33_333_333))
    timer.setEventHandler { [weak self] in self?.tick() }
    timer.resume()
  }
  func consume() {
    guard output.users > 0, input.users > 0, let client = input.client, !pending else { return }
    pending = true
    let epoch = input.epoch
    input.stream.consumeSampleBuffer(from: client) { [weak self] b, n, _, _, error in
      serial.async {
        guard let self, self.input.epoch == epoch else { return }
        self.pending = false
        guard self.output.users > 0, error == nil else { return }
        guard let b else {
          // Some sinks return nil immediately. Poll only during active delivery.
          if self.stamp.isValid, (hostClock() - self.stamp).seconds < 0.25 {
            self.pending = true
            let elapsed = (hostClock() - self.stamp).seconds
            let interval = (0.020...0.045).contains(elapsed) ? 2 : 8
            serial.asyncAfter(deadline: .now() + .milliseconds(interval)) { [weak self] in
              guard let self, self.input.epoch == epoch else { return }
              self.pending = false
              self.consume()
            }
          }
          return
        }
        // Drain queued frames even if the one just consumed was stale.
        defer { self.consume() }
        let pts = b.presentationTimeStamp
        let now = hostClock()
        self.input.stream.notifyScheduledOutputChanged(
          CMIOExtensionScheduledOutput(
            sequenceNumber: n, hostTimeInNanoseconds: UInt64(now.seconds * 1e9)))
        guard let im = b.imageBuffer, CVPixelBufferGetWidth(im) == 1280,
          CVPixelBufferGetHeight(im) == 720,
          CVPixelBufferGetPixelFormatType(im) == kCVPixelFormatType_32BGRA,
          acceptsFrame(pts, since: self.outputStart, after: self.stamp, now: now)
        else { return }
        self.latest = im
        self.stamp = pts
        self.present(now)
        self.input.stream.notifyPropertiesChanged([
          receipt: CMIOExtensionPropertyState(value: self.input.ack)
        ])
      }
    }
  }
  func tick() {
    consume()
    present(hostClock())
  }
  func present(_ t: CMTime) {
    // Follow incoming frames, keeping the timer as a heartbeat during stalls.
    // Coalesce bursts and suppress a timer event already queued before a send.
    let fresh = latest != nil && stamp != presented
    let pts = cameraPTS(after: lastOutput, now: t, reanchor: reanchor)
    if pts > t {
      timer?.schedule(deadline: .now() + (pts - t).seconds, repeating: .nanoseconds(33_333_333))
      return
    }
    if fresh, presented.isNumeric {
      let grace = phase.grace(age: (t - stamp).seconds,
        interval: (stamp - presented).seconds, now: t.seconds)
      if grace > 0 {
        reanchor = true
        timer?.schedule(deadline: .now() + grace, repeating: .nanoseconds(33_333_333))
        return
      }
    }
    // Reject stale arrivals above, but keep showing the last good avatar during jitter.
    // Closing the sink calls reset() immediately. A stalled client times out separately.
    if stamp.isValid, (t - stamp).seconds > 3.0 { latest = nil }
    guard output.users > 0,
      let image = cameraImage(latest: latest, slate: slate, started: started),
      let frame = sample(image, pts)
    else { return }
    started = true
    lastOutput = pts
    reanchor = false
    // Give a slightly late frame priority over a duplicate while keeping
    // the heartbeat tied to the nominal PTS, including on 15/25 Hz input.
    let heartbeat = (pts + duration - t).seconds + (fresh ? 0.006 : 0)
    timer?.schedule(deadline: .now() + heartbeat, repeating: .nanoseconds(33_333_333))
    output.stream.send(frame, discontinuity: [], hostTimeInNanoseconds: UInt64(pts.seconds * 1e9))
    if fresh, latest != nil {
      presented = stamp
      #if DEBUG
      timing.debug("PuriOut \(Int64((self.stamp.seconds*1e6).rounded())),\(Int64((t-self.stamp).seconds*1e6))")
      #endif
    }
  }
  var availableProperties: Set<CMIOExtensionProperty> {
    [.providerManufacturer, .deviceModel, .deviceTransportType]
  }
  func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
    -> CMIOExtensionProviderProperties
  {
    let p = CMIOExtensionProviderProperties(dictionary: [:])
    p.manufacturer = "Ama"
    return p
  }
  func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
    -> CMIOExtensionDeviceProperties
  {
    let p = CMIOExtensionDeviceProperties(dictionary: [:])
    p.model = "PuriCamera"
    p.transportType = 0x7669_7274
    return p
  }
  func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
  func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}
  func connect(to client: CMIOExtensionClient) throws {}
  func disconnect(from client: CMIOExtensionClient) {
    if input.client?.clientID == client.clientID { input.reset() }
  }
}
final class Stream: NSObject, CMIOExtensionStreamSource {
  weak var owner: Provider?
  let sink: Bool
  var users = 0, epoch = 0
  var client: CMIOExtensionClient?
  init(_ sink: Bool) { self.sink = sink }
  lazy var stream = CMIOExtensionStream(
    localizedName: sink ? "Avatar Input" : "PuriCamera",
    streamID: UUID(
      uuidString: sink
        ? "A036D080-6254-485D-AC2C-125BA39292E7" : "CC92208D-756C-4994-B49B-B7C15E3B0D48")!,
    direction: sink ? .sink : .source, clockType: .hostTime, source: self)
  var formats: [CMIOExtensionStreamFormat] {
    var f: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreate(
      allocator: nil, codecType: kCVPixelFormatType_32BGRA, width: 1280, height: 720,
      extensions: nil, formatDescriptionOut: &f)
    return [
      CMIOExtensionStreamFormat(
        formatDescription: f!, maxFrameDuration: duration, minFrameDuration: duration,
        validFrameDurations: nil)
    ]
  }
  var ack: NSString {
    String(Int64(((owner?.stamp.isNumeric == true ? owner!.stamp.seconds : 0) * 1e6).rounded()))
      as NSString
  }
  var availableProperties: Set<CMIOExtensionProperty> {
    sink
      ? [
        .streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
        .streamSinkBuffersRequiredForStartup, receipt, demand,
      ] : [.streamActiveFormatIndex, .streamFrameDuration]
  }
  func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
    -> CMIOExtensionStreamProperties
  {
    let p = CMIOExtensionStreamProperties(dictionary: [:])
    p.activeFormatIndex = 0
    p.frameDuration = duration
    if sink {
      p.sinkBufferQueueSize = 2
      p.sinkBuffersRequiredForStartup = 1
      p.setPropertyState(CMIOExtensionPropertyState(value: ack), forProperty: receipt)
      p.setPropertyState(
        CMIOExtensionPropertyState(value: String(owner?.output.users ?? 0) as NSString),
        forProperty: demand)
    }
    return p
  }
  func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {}
  func authorizedToStartStream(for c: CMIOExtensionClient) -> Bool {
    if !sink { return true }
    let logger = Logger(subsystem: "dev.amas.PuriCamera.macOS.Camera", category: "auth")
    let id = c.signingID ?? ""
    guard client == nil || client?.clientID == c.clientID else { return false }
    var code: SecCode?
    var req: SecRequirement?
    let rule =
      #"anchor apple generic and identifier "dev.amas.PuriCamera.macOS" and certificate leaf[subject.OU] = "P5X9736J6B""#
    let status = SecCodeCopyGuestWithAttributes(
      nil,
      [kSecGuestAttributePid: NSNumber(value: c.pid), kSecGuestAttributeDynamicCode: true]
        as CFDictionary, [], &code)
    let parsed = SecRequirementCreateWithString(rule as CFString, [], &req)
    let valid = code.flatMap { guest in req.map { SecCodeCheckValidity(guest, [], $0) } } ?? -1
    logger.notice(
      "PuriAuth id=\(id,privacy:.public) pid=\(c.pid) lookup=\(status) parse=\(parsed) check=\(valid)"
    )
    guard status == 0 && parsed == 0 && valid == 0 else { return false }
    client = c
    return true
  }
  func changed() {
    if !sink {
      owner?.outputChanged()
      owner?.input.stream.notifyPropertiesChanged([
        demand: CMIOExtensionPropertyState(value: String(users) as NSString)
      ])
    }
  }
  func startStream() throws {
    users += 1
    changed()
    if sink, let owner {
      if !owner.started {
        owner.timer?.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333))
      }
      owner.consume()
    }
  }
  func stopStream() throws {
    users = max(0, users - 1)
    changed()
    if sink && users == 0 { reset() }
  }
  func reset() {
    users = 0
    client = nil
    epoch += 1
    owner?.latest = nil
    owner?.stamp = .invalid
    owner?.pending = false
  }
}
let source = Provider()
try source.setup()
CMIOExtensionProvider.startService(provider: source.provider)
dispatchMain()
