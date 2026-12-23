import AVFoundation
import Foundation
import os

enum AudioPermission: Equatable { case undetermined, denied, granted }

/// "" is the system route; otherwise a device UID.
struct AudioInput: Equatable, Identifiable {
  let id: String
  let name: String
}

struct AudioLearningState: Equatable {
  var label: String
  var repetition: Int
  var recording: Bool
  var progress: Float
  var level: Float
  var hint = ""
  var needsPause = false
}

/// Live comparison for an unapplied learning result. Shown on this device only.
struct AudioCandidateState: Equatable {
  var id: UUID
  /// Nil when this mic has no statistics yet.
  var before: [Float]?
  var after: [Float]
}

struct AudioCaptureState: Equatable {
  var consent = false
  // A local test never changes the saved opt-in or advertises the mic to a peer.
  var testing = false
  var canPublishFeatures: Bool { active && consent }
  /// The mic is running for the current demand.
  var active = false
  var permission: AudioPermission = .undetermined
  var requesting = false
  var available = false
  var reason = "この端末のマイクはオフです"
  var input: AudioInput?
  var preferred = ""
  var learned: String?
  var learning: AudioLearningState?
  var candidate: AudioCandidateState?
  var restorable = false
  var notice = ""
  var issue = ""
  var level: Float = 0
  var speech: Float = 0
  private var meterTime: Double?

  mutating func updateMeter(_ values: [String: Float], at time: Double) {
    level = values[AudioChannel.level] ?? 0
    speech = values[AudioChannel.speech] ?? 0
    meterTime = time
  }

  mutating func expireMeter(at time: Double) {
    guard let meterTime, !active || time - meterTime >= AudioAnalysis.latency else { return }
    level = 0
    speech = 0
    self.meterTime = nil
  }
}

private enum CaptureProblem: LocalizedError {
  case extractor, missing, busy, start
  var errorDescription: String? {
    switch self {
    case .extractor: return "音声解析を初期化できません"
    case .missing: return "マイクが見つかりません"
    case .busy: return "マイクが他のアプリで使用中です"
    case .start: return "マイクを開始できません"
    }
  }
}

/// Converts whatever the device delivers into mono 16 kHz and copies it into the ring.
/// Capture callbacks only reach receive(); nothing here prompts, keeps PCM or waits for work.
final class AudioSink {
  let ring: OSAllocatedUnfairLock<AudioSampleRing>
  private let gate = NSLock()
  private let target = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: AudioAnalysis.rate, channels: 1, interleaved: false
  )!
  private var converter: AVAudioConverter?
  private var enabled = false
  /// Output frames the converter has absorbed but not yet produced, per source format.
  private var pending: Double = 0
  private var generation: UInt64 = 0
  /// Reused between callbacks; released on stop.
  private var converted: AVAudioPCMBuffer?

  init(ring: OSAllocatedUnfairLock<AudioSampleRing>) { self.ring = ring }
  /// The returned token lets a callback source be refused once capture has been restarted.
  @discardableResult func enable() -> UInt64 {
    gate.lock()
    defer { gate.unlock() }
    enabled = true
    generation += 1
    return generation
  }
  func disable() {
    gate.lock()
    enabled = false
    // The resampler holds a few ms of input; none of it may surface in the next generation.
    converter = nil
    converted = nil
    pending = 0
    gate.unlock()
  }
  /// `start` is the uptime of the first frame of `buffer`.
  func receive(_ buffer: AVAudioPCMBuffer, start: Double, token: UInt64? = nil) {
    guard buffer.frameLength > 0, start.isFinite else { return }
    gate.lock()
    defer { gate.unlock() }
    guard enabled, token ?? generation == generation else { return }
    if converter?.inputFormat != buffer.format {
      converter = AVAudioConverter(from: buffer.format, to: target)
      converter?.downmix = true
      pending = 0
    }
    guard let converter else { return }
    let ratio = AudioAnalysis.rate / buffer.format.sampleRate
    // At most one second per callback, the size of the ring.
    guard ratio.isFinite, ratio > 0,
      Double(buffer.frameLength) * ratio <= Double(AudioAnalysis.capacity)
    else { return }
    if converted == nil {
      converted = AVAudioPCMBuffer(
        pcmFormat: target, frameCapacity: AVAudioFrameCount(AudioAnalysis.capacity + 64))
    }
    guard let out = converted, let data = out.floatChannelData?[0]
    else { return }
    var supplied = false, failure: NSError?
    let status = converter.convert(to: out, error: &failure) { _, availability in
      if supplied {
        availability.pointee = .noDataNow
        return nil
      }
      supplied = true
      availability.pointee = .haveData
      return buffer
    }
    guard status != .error, out.frameLength > 0 else { return }
    let pointer = SamplePointer(base: data), count = Int(out.frameLength)
    // Resampling holds a few ms back; the first output sample belongs to earlier input.
    let origin = start - pending / AudioAnalysis.rate
    pending = max(0, pending + Double(buffer.frameLength) * ratio - Double(count))
    ring.withLock { $0.push(pointer.base, count: count, time: origin) }
  }
}

/// The pointer stays valid for the duration of the locked copy.
private struct SamplePointer: @unchecked Sendable {
  let base: UnsafePointer<Float>
}

#if os(macOS)
  /// AVCapture delivers CMSampleBuffers in the device's own PCM layout.
  final class DeviceRelay: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let sink: AudioSink
    let token: UInt64
    let queue = DispatchQueue(label: "dev.amas.PuriCamera.audio", qos: .userInitiated)
    init(_ sink: AudioSink, token: UInt64) {
      self.sink = sink
      self.token = token
    }

    func captureOutput(
      _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
      from connection: AVCaptureConnection
    ) {
      guard CMSampleBufferIsValid(sampleBuffer), let pcm = Self.decode(sampleBuffer) else { return }
      sink.receive(
        pcm, start: now() - Double(pcm.frameLength) / pcm.format.sampleRate, token: token)
    }
    /// Wraps the buffer's PCM without copying. AVAudioPCMBuffer owns the list's memory.
    static func decode(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
      guard let description = CMSampleBufferGetFormatDescription(sample),
        CMSampleBufferGetDataBuffer(sample) != nil, CMSampleBufferGetNumSamples(sample) > 0,
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
      else { return nil }
      var layoutSize: size_t = 0
      let format = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &layoutSize)
        .flatMap { AVAudioChannelLayout(layout: $0) }
        .flatMap { AVAudioFormat(streamDescription: asbd, channelLayout: $0) }
        ?? AVAudioFormat(streamDescription: asbd)
      guard let format else { return nil }
      var needed: size_t = 0
      CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sample, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0,
        blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
      guard needed > 0 else { return nil }
      let memory = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
      let list = memory.assumingMemoryBound(to: AudioBufferList.self)
      let retained = UnsafeMutablePointer<CMBlockBuffer?>.allocate(capacity: 1)
      retained.initialize(to: nil)
      defer { retained.deallocate() }
      let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed,
        blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: retained)
      guard status == noErr, let keeper = retained.pointee else {
        memory.deallocate()
        return nil
      }
      let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list) { _ in
        memory.deallocate()
        withExtendedLifetime(keeper) {}
      }
      guard buffer != nil else {
        memory.deallocate()
        return nil
      }
      return buffer
    }
  }
#endif

/// Local microphone input. Every method runs on `work`; callbacks are delivered there too.
/// PCM is analysed on this device and never leaves it: only contract values are reported.
///
/// Streaming requires demand, saved opt-in and system permission. A user-initiated local
/// test or learning session can use the mic temporarily with system permission. It does
/// not opt in to streaming. Neither setDemand nor refresh can prompt for permission.
final class AudioCapture {
  static let shared = AudioCapture()
  var onStopped: (() -> Void)?
  /// Window centre in uptime microseconds, contract values, input quality 0...1.
  var onFeatures: ((Int64, [String: Float], Float) -> Void)?
  /// Enabled locally, authorized and present. When true, `reason` names the input.
  var onAvailability: ((Bool, String) -> Void)?
  var onState: ((AudioCaptureState) -> Void)?

  private let ring = OSAllocatedUnfairLock(initialState: AudioSampleRing())
  private let sink: AudioSink
  private let extractor: AudioFeatureExtractor?
  private let calibration = VoiceCalibration()
  let store = VoiceProfileStore()
  func reloadLearning() {
    extractor?.setProfile(store.profile(for: profileKey))
    refreshStored()
    publish()
  }
  private func learningChanged() {
    guard let id = store.identifier(profileKey) else { return }
    Studio.shared.mark("mic." + id, deleted: store.profile(for: profileKey) == nil)
    Studio.shared.announce()
  }
  private let consentKey = "audio.consent", inputKey = "audio.input"
  private var demand = false
  private var learning: (token: UUID, state: AudioLearningState, since: Double)? {
    // Meter ticks send state directly, without calling publish().
    didSet { state.learning = learning?.state }
  }
  /// Profile key of the mic being learned.
  private var learningInput = ""
  private var candidate: VoiceCandidate?
  private var latest: [Float]?
  private var hold: String?
  private var interruptionHold: String?
  private var running: UInt64?
  private var generation: UInt64 = 0
  private var attempts: [Double] = []
  private var tick: DispatchSourceTimer?
  private var window = [Float](repeating: 0, count: AudioAnalysis.window)
  private var observers: [NSObjectProtocol] = []
  private var meterAt = 0.0
  private var hostOffset = 0.0
  private var state = AudioCaptureState()
  private var pendingLearning = false
  private var testOnlyPermission = false
  private var availability: (Bool, String)?
  #if os(iOS)
    private var engine: AVAudioEngine?
    private var activated = false
  #else
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var relay: DeviceRelay?
  #endif

  private init() {
    sink = AudioSink(ring: ring)
    extractor = AudioFeatureExtractor()
    state.consent = UserDefaults.standard.bool(forKey: consentKey)
    state.permission = Self.permission()
    state.input = currentInput()
    observe()
  }

  // MARK: Demand and availability. Neither prompts.

  func setDemand(_ active: Bool) {
    demand = active
    reconcile()
  }

  /// Re-evaluates consent, permission, device presence and the need to run after an explicit
  /// action or an external event. One start attempt at most; no retry loop.
  func refresh(retry: Bool = false) {
    // Camera, foreground and settings changes cannot authorize an audio resumption.
    if retry { interruptionHold = nil }
    state.consent = UserDefaults.standard.bool(forKey: consentKey)
    state.permission = Self.permission()
    if state.permission == .granted { state.notice = "" }
    hold = nil
    reselect()
  }

  // MARK: Consent. Explicit user actions only.

  /// A test grants no permission to use the mic for streaming.
  func startTest(learning: Bool) {
    guard !state.requesting else { return }
    state.testing = true
    pendingLearning = learning
    state.issue = ""
    requestConsent(testOnly: true)
  }

  func endTest() {
    guard state.testing else { return }
    pendingLearning = false
    state.testing = false
    if testOnlyPermission { state.requesting = false }
    cancelLearning()
    reconcile()
  }

  func requestConsent(testOnly: Bool = false) {
    testOnlyPermission = testOnly
    state.permission = Self.permission()
    switch state.permission {
    case .denied:
      state.testing = false
      pendingLearning = false
      state.notice = "マイクの許可がありません。設定アプリで許可してください"
      publish()
    case .undetermined:
      state.requesting = true
      state.notice = ""
      publish()
      #if os(iOS)
        AVAudioApplication.requestRecordPermission { [weak self] granted in
          work.async { self?.allowed(granted) }
        }
      #else
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
          work.async { self?.allowed(granted) }
        }
      #endif
    case .granted:
      if !testOnly { UserDefaults.standard.set(true, forKey: consentKey) }
      refresh(retry: true)
    }
  }
  /// Stops capture, discards pending samples and clears the local opt-in.
  func revokeConsent() {
    endTest()
    UserDefaults.standard.set(false, forKey: consentKey)
    state.requesting = false
    refresh()
  }

  // MARK: Input. iOS follows the system route; macOS uses the chosen device.

  var inputs: [AudioInput] {
    #if os(macOS)
      return AVCaptureDevice.DiscoverySession(
        deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
      ).devices.map { AudioInput(id: $0.uniqueID, name: $0.localizedName) }
    #else
      return state.input.map { [$0] } ?? []
    #endif
  }
  /// "" selects the system default. A missing device falls back to it until it returns.
  func selectInput(_ id: String) {
    UserDefaults.standard.set(id, forKey: inputKey)
    hold = nil
    reselect()
  }

  // MARK: Learning. Explicit action; runs only while this device's mic is active.

  /// Starts 18 takes (silence, A, I, U, E, O × 3) on the mic that is already running for the
  /// current demand. Never starts the mic, clears a hold or prompts.
  @discardableResult func beginLearning() -> Bool {
    guard Self.canLearn(state) else { return false }
    guard learning == nil else { return true }
    guard !profileKey.isEmpty else { return false }
    discardCandidate()
    calibration.cancel()
    learningInput = profileKey
    state.issue = ""
    learning = (
      UUID(),
      AudioLearningState(
        label: calibration.label, repetition: calibration.repetition, recording: false, progress: 0,
        level: 0), now()
    )
    publish()
    return true
  }
  static func canLearn(_ s: AudioCaptureState) -> Bool {
    (s.consent || s.testing) && s.permission == .granted && s.active
  }
  /// Discards unfinished takes and any unapplied result.
  func cancelLearning() {
    guard learning != nil || candidate != nil else { return }
    discardCandidate()
    abandon("")
  }
  /// The only path that persists learned statistics or changes what is reported.
  func applyLearning(_ id: UUID) {
    // A decision about an older result leaves the current one alone.
    guard let pending = candidate, pending.id == id else { return }
    guard running == generation, state.testing || (state.consent && UserDefaults.standard.bool(forKey: consentKey)),
      Self.permission() == .granted, currentInput()?.id == state.input?.id
    else { return cancelLearning() }
    if pending.accept(id, input: profileKey, into: store) {
      learningChanged()
      extractor?.setProfile(pending.profile)
      state.issue = ""
    } else {
      state.issue = "学習結果を保存できませんでした"
    }
    discardCandidate()
    refreshStored()
    publish()
  }
  /// Undoes the last applied learning of the current mic.
  func restoreLearning() {
    cancelLearning()
    guard store.restore(for: profileKey) else {
      state.issue = "以前の学習結果に戻せませんでした"
      publish()
      return
    }
    learningChanged()
    extractor?.setProfile(store.profile(for: profileKey))
    state.issue = ""
    refreshStored()
    publish()
  }
  /// Deletes the saved statistics of the current mic only, including the previous generation.
  func resetLearning() {
    cancelLearning()
    guard store.remove(for: profileKey) else {
      state.issue = "学習結果を削除できませんでした"
      publish()
      return
    }
    learningChanged()
    extractor?.setProfile(nil)
    state.issue = ""
    refreshStored()
    publish()
  }

  private func discardCandidate() {
    candidate = nil
    latest = nil
    state.candidate = nil
  }
  private func refreshStored() {
    state.learned = store.profile(for: profileKey) == nil ? nil : state.input?.name
    state.restorable = store.canRestore(for: profileKey)
  }

  // MARK: State machine

  private func allowed(_ granted: Bool) {
    // Revoked while the prompt was open: the late answer must not opt back in.
    guard state.requesting else { return }
    state.requesting = false
    if !testOnlyPermission { UserDefaults.standard.set(granted, forKey: consentKey) }
    if !granted {
      state.testing = false
      pendingLearning = false
    }
    refresh(retry: true)
  }

  private static func permission() -> AudioPermission {
    #if os(iOS)
      switch AVAudioApplication.shared.recordPermission {
      case .granted: return .granted
      case .denied: return .denied
      default: return .undetermined
      }
    #else
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: return .granted
      case .denied, .restricted: return .denied
      default: return .undetermined
      }
    #endif
  }

  private func currentInput() -> AudioInput? {
    #if os(iOS)
      let port = AVAudioSession.sharedInstance().currentRoute.inputs.first
      // The route is empty until the session is activated: the mic exists but is not yet known.
      guard let port, port.portType != .builtInMic else {
        return AudioInput(id: port?.uid ?? "", name: "iPhoneのマイク")
      }
      return AudioInput(id: port.uid, name: port.portName)
    #else
      let saved = UserDefaults.standard.string(forKey: inputKey) ?? ""
      guard
        let device = (saved.isEmpty ? nil : AVCaptureDevice(uniqueID: saved))
          ?? AVCaptureDevice.default(for: .audio)
      else { return nil }
      return AudioInput(id: device.uniqueID, name: device.localizedName)
    #endif
  }

  private var profileKey: String {
    // Empty (never stored) until the input's identity is known.
    guard let id = state.input?.id, !id.isEmpty else { return "" }
    #if os(iOS)
      return "iOS:" + id
    #else
      return "macOS:" + id
    #endif
  }

  private func reselect() {
    let input = currentInput()
    let changed = input?.id != state.input?.id || input?.name != state.input?.name
    state.input = input
    if changed { discardCandidate() }
    refreshStored()
    if changed, running != nil { stop() }
    reconcile()
  }

  /// The invariant behind recording: never without demand AND the local opt-in AND the system
  /// permission, and never while held or without an input.
  static func wanted(
    demand: Bool, consent: Bool, permission: AudioPermission, held: Bool, input: Bool
  ) -> Bool {
    demand && consent && permission == .granted && !held && input
  }

  private func reconcile() {
    let wanted = Self.wanted(
      demand: demand || state.testing, consent: state.consent || state.testing,
      permission: state.permission, held: interruptionHold != nil || hold != nil, input: state.input != nil)
    if wanted, running == nil {
      start()
    } else if !wanted, running != nil {
      stop()
    }
    if pendingLearning && !state.requesting {
      pendingLearning = false
      if !beginLearning() {
        state.issue = hold ?? interruptionHold ?? "マイクを開始できませんでした。入力デバイスを確認してください"
        endTest()
        return
      }
    }
    if state.testing && running == nil && !state.requesting {
      state.testing = false
      state.notice = hold ?? interruptionHold ?? "マイクを開始できませんでした"
    }
    publish()
  }

  /// Synchronous on work: when this returns the microphone is released and no callback follows,
  /// except the synchronous stop notification. Empty analysis windows are unrelated.
  private func stop() {
    generation += 1
    running = nil
    state.active = false
    tick?.cancel()
    tick = nil
    sink.disable()
    release()
    // Replace rather than rewind the ring, so that no samples stay in memory.
    ring.withLock { $0 = AudioSampleRing() }
    for i in window.indices { window[i] = 0 }
    extractor?.reset()
    discardCandidate()
    state.expireMeter(at: now())
    if learning != nil { abandon("マイクが停止したため学習を中止しました") }
    onStopped?()
  }

  private func start() {
    let time = now()
    attempts.removeAll { time - $0 > 5 }
    attempts.append(time)
    generation += 1
    let token = generation
    do {
      guard let extractor else { throw CaptureProblem.extractor }
      guard attempts.count <= 8 else { throw CaptureProblem.start }
      ring.withLock { $0.reset() }
      extractor.setProfile(store.profile(for: profileKey))
      extractor.reset()
      let source = sink.enable()
      #if os(iOS)
        hostOffset = now() - AVAudioTime.seconds(forHostTime: mach_absolute_time())
      #endif
      try launch(source)
      // The active route or device decides which saved statistics apply.
      extractor.setProfile(store.profile(for: profileKey))
      refreshStored()
      running = token
      state.active = true
      let timer = DispatchSource.makeTimerSource(queue: work)
      timer.schedule(
        deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
      timer.setEventHandler { [weak self] in self?.drain() }
      timer.resume()
      tick = timer
    } catch {
      sink.disable()
      release()
      hold = describe(error)
    }
  }

  private func release() {
    #if os(iOS)
      if let engine {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
      }
      engine = nil
      // Only undo our own activation.
      if activated {
        activated = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
    #else
      output?.setSampleBufferDelegate(nil, queue: nil)
      session?.stopRunning()
      session = nil
      output = nil
      relay = nil
    #endif
  }

  /// Mixing, without speaker or hands-free options, leaves other audio on its current route.
  private func launch(_ token: UInt64) throws {
    #if os(iOS)
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord, mode: .measurement,
        options: [.mixWithOthers, .allowBluetoothA2DP])
      try session.setPreferredIOBufferDuration(0.02)
      try session.setActive(true)
      activated = true
      let engine = AVAudioEngine()
      let node = engine.inputNode
      let format = node.outputFormat(forBus: 0)
      guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureProblem.missing }
      let sink = self.sink, offset = hostOffset
      node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
        let start =
          time.isHostTimeValid
          ? AVAudioTime.seconds(forHostTime: time.hostTime) + offset
          : now() - Double(buffer.frameLength) / buffer.format.sampleRate
        sink.receive(buffer, start: start, token: token)
      }
      self.engine = engine
      try engine.start()
      guard engine.isRunning else { throw CaptureProblem.start }
      if let input = currentInput() { state.input = input }
    #else
      guard
        let device = AVCaptureDevice(uniqueID: state.input?.id ?? "")
          ?? AVCaptureDevice.default(for: .audio)
      else { throw CaptureProblem.missing }
      let session = AVCaptureSession()
      let source: AVCaptureDeviceInput
      do { source = try AVCaptureDeviceInput(device: device) } catch {
        throw CaptureProblem.busy
      }
      guard session.canAddInput(source) else { throw CaptureProblem.start }
      session.addInput(source)
      let output = AVCaptureAudioDataOutput()
      guard session.canAddOutput(output) else { throw CaptureProblem.start }
      session.addOutput(output)
      let relay = DeviceRelay(sink, token: token)
      output.setSampleBufferDelegate(relay, queue: relay.queue)
      session.startRunning()
      guard session.isRunning else { throw CaptureProblem.start }
      self.session = session
      self.output = output
      self.relay = relay
      state.input = AudioInput(id: device.uniqueID, name: device.localizedName)
    #endif
  }

  private func describe(_ error: Error) -> String {
    #if os(iOS)
      let session = AVAudioSession.sharedInstance()
      if session.secondaryAudioShouldBeSilencedHint || session.isOtherAudioPlaying {
        return "通話などでマイクを使えません"
      }
    #endif
    return (error as? CaptureProblem)?.errorDescription ?? "マイク使用不可"
  }

  /// Enabled locally, authorized and present. An available input is reported by name.
  static func availability(_ s: AudioCaptureState, hold: String?) -> (Bool, String) {
    if !s.consent { return (false, "この端末のマイクはオフです") }
    if s.permission == .denied { return (false, "マイクの許可がありません") }
    if s.permission == .undetermined { return (false, "マイクの許可が未確認です") }
    if let hold { return (false, hold) }
    if let input = s.input { return (true, input.name + "を使用できます") }
    return (false, "マイクが見つかりません")
  }

  private func publish() {
    state.preferred = UserDefaults.standard.string(forKey: inputKey) ?? ""
    let (ok, reason) = Self.availability(state, hold: interruptionHold ?? hold)
    state.available = ok
    state.reason = reason
    let next = (ok, reason)
    if availability?.0 != ok || availability?.1 != reason {
      availability = next
      onAvailability?(ok, reason)
    }
    onState?(state)
  }

  private func abandon(_ message: String) {
    calibration.cancel()
    learning = nil
    state.issue = message
    publish()
  }

  private func conclude() {
    switch calibration.finish() {
    case .success(let profile):
      if learningInput == profileKey {
        let pending = VoiceCandidate(
          input: profileKey, profile: profile, before: store.profile(for: profileKey))
        candidate = pending
        let zeros = [Float](repeating: 0, count: AudioChannel.vowels.count)
        state.candidate = AudioCandidateState(
          id: pending.id, before: pending.before.map { _ in zeros }, after: zeros)
        state.issue = ""
      } else {
        state.issue = "入力が変わったため学習を中止しました"
      }
    case .failure(let issue):
      state.issue = issue.message
    }
    calibration.cancel()
    learning = nil
    reconcile()
  }

  // MARK: Worker. Catch up with batched microphone callbacks without monopolizing work.

  /// Window storage shared with the locked copy for the duration of one pull.
  private struct Scratch: @unchecked Sendable {
    let buffer: UnsafeMutableBufferPointer<Float>
  }
  private func pull() -> (center: Double, gap: Bool)? {
    window.withUnsafeMutableBufferPointer { buffer in
      let scratch = Scratch(buffer: buffer)
      return ring.withLock { $0.pull(into: scratch.buffer, now: now()) }
    }
  }

  private func drain() {
    guard let token = running, token == generation else { return }
    // A 100 ms callback contains ten hops. Draining only three per tick can leave
    // even the newest estimate outside the 60 ms confidence window.
    let deadline = now() + 0.002
    var budget = 12
    while budget > 0 && (budget == 12 || now() < deadline) {
      guard let pulled = pull() else { break }
      budget -= 1
      if pulled.gap {
        extractor?.reset()
        if demand && state.canPublishFeatures { onFeatures?(micros(pulled.center), [:], 0) }
        // A callback may have stopped capture; nothing from the old generation follows.
        guard token == generation else { return }
        if learning != nil { calibration.interruptTake() }
      }
      guard let extractor else { break }
      let measured = window.withUnsafeBufferPointer { extractor.measure($0.baseAddress!) }
      let frame = extractor.features(measured)
      state.updateMeter(frame.values, at: pulled.center)
      if demand && state.canPublishFeatures { onFeatures?(micros(pulled.center), frame.values, frame.confidence) }
      guard token == generation else { return }
      if let l = learning {
        learn(l, measured)
      } else if candidate != nil, frame.values[AudioChannel.speech] ?? 0 > 0.5, let measured {
        // Compared at the meter rate below, not per window.
        latest = measured.coefficients
      }
    }
    if let l = learning {
      let time = now() - l.since
      if time > 5 {
        abandon("マイクの音声が届かないため学習を中止しました")
      }
    }
    if now() - meterAt >= 0.1 {
      meterAt = now()
      state.expireMeter(at: meterAt)
      // The last voiced comparison stays on screen through pauses.
      if let candidate, let latest {
        let compared = candidate.compare(latest)
        state.candidate?.before = compared.before
        state.candidate?.after = compared.after
      }
      // Permission can be revoked in system settings without a notification.
      if Self.permission() != .granted { refresh() } else { onState?(state) }
    }
  }

  private func learn(_ current: (token: UUID, state: AudioLearningState, since: Double), _ measured: VoiceFrame?) {
    var l = current
    guard let measured else {
      calibration.interruptTake()
      return
    }
    l.since = now()  // Watchdog tracks missing input, not time spent waiting for speech.
    if l.state.recording {
      l.state.level = unitAudio((measured.db + 60) / 50)
      if calibration.ingest(measured) {
        l.state.recording = false
        l.state.progress = 0
        l.state.level = 0
        if calibration.complete {
          conclude()
          return
        }
        l.state.label = calibration.label
        l.state.repetition = calibration.repetition
      } else {
        l.state.progress = calibration.progress
      }
    } else {
      calibration.observePause(measured)
      if !calibration.needsPause {
        l.state.recording = true
        calibration.beginTake()
      }
    }
    l.state.needsPause = calibration.needsPause
    l.state.hint = calibration.hint
    learning = l
  }

  // MARK: System events, re-evaluated on work

  private func observe() {
    let center = NotificationCenter.default
    func watch(_ name: Notification.Name, _ handler: @escaping (Notification) -> Void) {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: nil) { n in
          work.async { handler(n) }
        })
    }
    #if os(iOS)
      observeInterruptions(watch)
      watch(AVAudioSession.routeChangeNotification) { [weak self] _ in self?.rerouted() }
      watch(NSNotification.Name.AVAudioEngineConfigurationChange) { [weak self] _ in self?.rerouted() }
      watch(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
        self?.rerouted(force: true)
      }
    #else
      // Only our own session: camera sessions in this process post the same notifications.
      watch(AVCaptureSession.wasInterruptedNotification) { [weak self] n in
        guard let own = self?.session, n.object as? AVCaptureSession === own else { return }
        self?.hold = "マイクが他のアプリで使用中です"
        if self?.running != nil { self?.stop() }
        self?.publish()
      }
      watch(AVCaptureSession.interruptionEndedNotification) { [weak self] _ in self?.refresh() }
      watch(AVCaptureSession.runtimeErrorNotification) { [weak self] n in
        guard let own = self?.session, n.object as? AVCaptureSession === own else { return }
        self?.hold = "マイクでエラーが発生しました"
        if self?.running != nil { self?.stop() }
        self?.publish()
      }
      watch(AVCaptureDevice.wasDisconnectedNotification) { [weak self] n in
        // Stop the removed input at once; refresh falls back to the default device if any.
        if let device = n.object as? AVCaptureDevice, device.uniqueID == self?.state.input?.id,
          self?.running != nil
        {
          self?.stop()
        }
        self?.refresh()
      }
      watch(AVCaptureDevice.wasConnectedNotification) { [weak self] _ in self?.refresh() }
    #endif
  }

  #if os(iOS)
    // iOS 27 reports deactivation and resumption separately; older systems use one notification.
    private func observeInterruptions(_ watch: (Notification.Name, @escaping (Notification) -> Void) -> Void) {
      if #available(iOS 27, *) {
        watch(AVAudioSession.didBecomeInactiveNotification) { [weak self] in self?.deactivated($0) }
        watch(AVAudioSession.resumptionRecommendationNotification) { [weak self] in self?.resumed($0) }
      } else {
        watch(AVAudioSession.interruptionNotification) { [weak self] in self?.interrupted($0) }
      }
    }
    @available(iOS 27, *)
    private func deactivated(_ n: Notification) {
      // Only a running capture can be interrupted; later notices describe an already stopped one.
      guard running != nil,
        let context = n.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
        context.source == .system
      else { return }
      switch context.interruptionContext?.reason {
      case .builtInMicMuted: interruptionHold = "内蔵マイクがミュートされています"
      case .routeDisconnected: interruptionHold = "マイクの接続が切断されました"
      default: interruptionHold = "通話などでマイクを中断されました"
      }
      stop()
      publish()
    }
    @available(iOS 27, *)
    private func resumed(_ n: Notification) {
      guard running == nil, interruptionHold != nil,
        let context = n.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext,
        context.recommendation == .shouldResume
      else { return }
      refresh(retry: true)
    }
    private func interrupted(_ n: Notification) {
      guard let info = n.userInfo, let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
        let type = AVAudioSession.InterruptionType(rawValue: raw)
      else { return }
      if type == .began {
        guard running != nil else { return }
        interruptionHold = "通話などでマイクを中断されました"
        stop()
        publish()
      } else if let options = info[AVAudioSessionInterruptionOptionKey] as? UInt,
        AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
      {
        refresh(retry: true)
      }
    }

    /// The new route may have another format or mic: restart once and discard the old window.
    /// Our own activation also posts route changes, so an unchanged, running input is left alone.
    private func rerouted(force: Bool = false) {
      let input = currentInput()
      if running != nil {
        if !force, input == state.input, engine?.isRunning == true { return }
        stop()
      }
      if input != state.input { discardCandidate() }
      state.input = input
      refreshStored()
      reconcile()
    }
  #endif
}

private func micros(_ seconds: Double) -> Int64 {
  guard seconds.isFinite else { return 0 }
  return Int64(min(Double(Int64.max / 2), max(0, seconds * 1_000_000)).rounded())
}
