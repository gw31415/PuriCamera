import Foundation

/// Who needs the camera. Pairing is one consumer; the local preview needs none of it.
struct TrackingDemand {
  var foreground = false
  var calibrating = false
  var localPreview = false
  var listening = false
  var remotePreview = false
  var activeRequests = false
  var wanted: Bool {
    foreground && (calibrating || localPreview || (listening && (remotePreview || activeRequests)))
  }
}

enum CameraAccess { case undetermined, granted, denied }

enum TrackingIssue: Equatable {
  case unsupported, denied, interrupted, stalled
  case failed(String)
  var title: String {
    switch self {
    case .unsupported: "顔追跡が利用できません"
    case .denied: "カメラの使用が許可されていません"
    case .interrupted: "カメラ中断中"
    case .stalled: "カメラの映像が届きません"
    case .failed: "顔追跡を開始できません"
    }
  }
  var reason: String {
    switch self {
    case .unsupported: "このiPhoneはTrueDepthによる顔追跡に対応していません。"
    case .denied: "設定アプリでPuriCameraのカメラを許可してください。"
    case .interrupted: "iOSがカメラを停止しています。使えるようになると自動で再開します。戻らない場合は再試行してください。"
    case .stalled: "カメラを使うほかのアプリを確認して、再試行してください。"
    case .failed(let message): message
    }
  }
  var canRetry: Bool { self != .unsupported && self != .denied }
}

struct TrackingState {
  enum Action: Equatable { case none, requestAccess, start, stop }
  static let freshness = 0.3
  static let startupLimit = 8.0

  /// A camera session should exist. The caller creates a new one for every `.start`.
  private(set) var running = false
  private(set) var interrupted = false
  private(set) var failure: TrackingIssue?
  /// Token of the only timeout that may still report missing frames.
  private(set) var watchdog: Int?
  private var serial = 0
  private var requesting = false
  private var capture: Double?
  private var delivering = false
  private var faceReceipt: Double?

  var issue: TrackingIssue? { failure ?? (interrupted ? .interrupted : nil) }

  mutating func update(wanted: Bool, access: CameraAccess, supported: Bool) -> Action {
    guard wanted else {
      failure = nil
      return end()
    }
    guard supported else {
      failure = .unsupported
      return end()
    }
    switch access {
    case .denied:
      failure = .denied
      return end()
    case .undetermined:
      if requesting { return .none }
      requesting = true
      return .requestAccess
    case .granted:
      requesting = false
      if failure == .denied || failure == .unsupported { failure = nil }
      // Other failures wait for the user or a new demand, never a retry loop.
      guard failure == nil, !running else { return .none }
      running = true
      capture = nil
      arm()
      return .start
    }
  }
  mutating func accessAnswered() { requesting = false }

  /// Forgets a failure and ends the session, so the next `update` starts a new one.
  mutating func reset() -> Action {
    failure = nil
    return end()
  }
  mutating func fail(_ issue: TrackingIssue) -> Action {
    failure = issue
    return end()
  }
  mutating func interrupt() {
    guard running else { return }
    interrupted = true
    watchdog = nil
    delivering = false
    faceReceipt = nil
  }
  mutating func interruptionEnded() {
    guard running else { return }
    interrupted = false
    if !delivering { arm() }
  }
  /// `capture` is the camera's clock and only orders frames. A newer frame proves the
  /// camera resumed, even if ARKit has not reported the end of an interruption.
  mutating func frame(capture time: Double) -> Bool {
    guard running, time.isFinite, time > (capture ?? -.infinity) else { return false }
    capture = time
    delivering = true
    interrupted = false
    watchdog = nil
    return true
  }
  /// `received` is local uptime, used to expire the face.
  mutating func face(received: Double) {
    guard running, delivering, received.isFinite else { return }
    faceReceipt = received
  }
  mutating func timeout(_ token: Int) -> Bool {
    guard running, watchdog == token else { return false }
    _ = fail(.stalled)
    return true
  }
  func fresh(at time: Double) -> Bool {
    guard running, !interrupted, let faceReceipt else { return false }
    return (0...Self.freshness).contains(time - faceReceipt)
  }
  /// Overrides the connection status while the camera has something to say.
  func label(at time: Double) -> String? {
    if let issue { return issue.title }
    guard running else { return nil }
    if !delivering { return "カメラを起動中" }
    return fresh(at: time) ? nil : "顔を探しています"
  }
  private mutating func arm() {
    serial += 1
    watchdog = serial
  }
  private mutating func end() -> Action {
    let was = running
    running = false
    interrupted = false
    watchdog = nil
    delivering = false
    faceReceipt = nil
    return was ? .stop : .none
  }
}
