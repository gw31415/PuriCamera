import Foundation
import simd

var checks = 0
func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
  checks += 1
  if !condition {
    print("FAIL line \(line): \(message)")
    exit(1)
  }
}
do {
  var use = MacCameraUse()
  expect(!use.started(preview: false, camera: false), "idle connection preserves playback")
  expect(use.started(preview: true, camera: false), "Mac preview starts")
  expect(!use.started(preview: true, camera: false), "manual resume during preview")
  expect(use.started(preview: true, camera: true), "camera starts alongside preview")
  expect(!use.started(preview: true, camera: true), "manual resume with both active")
  expect(!use.started(preview: false, camera: true), "closing preview preserves playback")
  expect(use.started(preview: true, camera: true), "preview restarts during camera use")
  expect(!use.started(preview: false, camera: false), "disconnect preserves playback")
  expect(use.started(preview: false, camera: true), "camera starts alone")
}
do {
  func axis(_ x: Float, _ y: Float) -> SIMD4<Float> {
    let h = x * Float.pi / 180, v = y * Float.pi / 180
    return SIMD4(sin(h) * cos(v), sin(v), cos(h) * cos(v), 0)
  }
  for x: Float in [-16, 0, 16] {
    for y: Float in [-12, 0, 12] {
      let angles = EyeDirection.measure(axis(x + 3, y), axis(x - 3, y), blink: .zero)!
      let value = EyeDirection.normalized(angles, center: .zero)
      expect(simd_length(value - SIMD2(x / 16, y / 12)) < 0.001, "both eyes, horizontal and vertical signs")
    }
  }
  for sign: Float in [-1, 1] {
    let center = SIMD2<Float>(2, -1)
    for (fraction, expected): (Float, Float) in [(0.05, 0.05), (0.5, 0.75), (0.7, 1)] {
      let angles = center + SIMD2<Float>(16, 12) * (fraction * sign)
      let gaze = EyeDirection.normalized(angles, center: center)
      expect(simd_length(gaze - SIMD2(repeating: expected * sign)) < 0.001, "stable center and wider glances")
    }
  }
  let left = axis(-12, 3), right = axis(8, -5)
  expect(EyeDirection.measure(left, right, blink: .one) == nil, "blink holds previous gaze")
  let wink = EyeDirection.measure(left, right, blink: SIMD2(1, 0))!
  expect(simd_length(wink - SIMD2(8, -5)) < 0.001, "open eye wins")
  expect(EyeDirection.measure(SIMD4(repeating: .nan), .zero, blink: .zero) == nil, "unavailable transforms")
  var center = FaceCenter()
  let straight = simd_quatf(angle: 0, axis: SIMD3<Float>(0,1,0))
  center.beginManual()
  for i in 0..<30 {
    _ = center.sample(straight, .zero, manual: true, eyeAngles: i < 5 ? nil : wink)
  }
  expect(simd_length(EyeDirection.normalized(wink, center: center.gaze)) < 0.001, "recenter ignores blinks")
  expect(EyeDirection.normalized(SIMD2(40,-40), center: center.gaze) == SIMD2(1,-1), "bounded travel")
}
func update(_ s: inout TrackingState, _ wanted: Bool, _ access: CameraAccess = .granted)
  -> TrackingState.Action
{ s.update(wanted: wanted, access: access, supported: true) }
func started() -> TrackingState {
  var s = TrackingState()
  _ = update(&s, true)
  return s
}

do {
  var camera = started()
  let front = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
  let turned = simd_quatf(angle: 1, axis: SIMD3<Float>(0, 1, 0))
  let moved = SIMD3<Float>(1, 0, 0)
  for _ in 0..<29 { _ = camera.center.sample(turned, moved, manual: false) }
  camera.interrupt()
  expect(camera.frame(capture: 1) && camera.center.empty, "implicit recovery drops partial center")
  for _ in 0..<30 { _ = camera.center.sample(front, .zero, manual: false) }
  expect(camera.center.orientation?.angle == 0 && camera.center.position == SIMD3<Float>.zero,
         "automatic center uses only recovered samples")
  camera.center.beginManual()
  for _ in 0..<29 { _ = camera.center.sample(front, .zero, manual: true) }
  _ = camera.fail(.stalled)
  _ = camera.retry()
  expect(update(&camera, true) == .start, "restart during manual calibration")
  for _ in 0..<29 {
    expect(!camera.center.sample(turned, moved, manual: true), "manual retry needs a fresh window")
  }
  expect(camera.center.position == SIMD3<Float>.zero, "completed center survives retry")
  expect(camera.center.sample(turned, moved, manual: true) && camera.center.position == moved,
         "manual center commits only new samples")
  _ = camera.reset()
  _ = update(&camera, true)
  for _ in 0..<40 { _ = camera.center.sample(front, .zero, manual: false) }
  expect(camera.center.position == moved && abs((camera.center.orientation?.angle ?? 0) - 1) < 0.001,
         "reconnection cannot replace the manual center")
}

do {
  var handoff = TrackingHandoff()
  expect(handoff.deferStop(wanted: false, foreground: true, running: true), "bridge subscription gap")
  let first = handoff.pending
  _ = handoff.deferStop(wanted: false, foreground: true, running: true)
  expect(first != nil && first == handoff.pending, "duplicate notifications cannot extend timeout")
  expect(!handoff.deferStop(wanted: true, foreground: true, running: true) && handoff.pending == nil, "resume cancels stop")
  _ = handoff.deferStop(wanted: false, foreground: true, running: true)
  expect(handoff.pending != first, "old timeout cannot stop another handoff")
  expect(!handoff.deferStop(wanted: false, foreground: false, running: true), "background stops immediately")
  expect(!handoff.deferStop(wanted: false, foreground: true, running: false), "never start for a gap")
}

// Demand: the standalone preview needs no listener, pairing or call.
expect(!TrackingDemand(foreground: true).wanted, "nothing requested")
expect(TrackingDemand(foreground: true, localPreview: true).wanted, "standalone preview")
expect(TrackingDemand(foreground: true, calibrating: true).wanted, "standalone calibration")
expect(!TrackingDemand(localPreview: true).wanted, "background")
expect(!TrackingDemand(foreground: true, listening: true).wanted, "idle listener")
expect(TrackingDemand(foreground: true, listening: true, activeRequests: true).wanted, "pairing")
expect(TrackingDemand(foreground: true, listening: true, remotePreview: true).wanted, "Mac preview")
expect(!TrackingDemand(foreground: true, activeRequests: true).wanted, "stale request")

// Cold start asks for permission once, only on demand, then starts.
var s = TrackingState()
expect(update(&s, false, .undetermined) == .none, "no prompt without demand")
expect(update(&s, true, .undetermined) == .requestAccess, "prompt on demand")
expect(update(&s, true, .undetermined) == .none, "single prompt")
// The prompt makes the scene inactive, which drops the preview.
expect(update(&s, false, .undetermined) == .none, "inactive during prompt")
s.accessAnswered()
expect(update(&s, false) == .none && !s.running, "granted while inactive")
expect(update(&s, true) == .start, "active again")
expect(s.label(at: 0) == "カメラを起動中", "starting")
expect(update(&s, true) == .none, "no session churn")

// Denied, recovered in Settings, revoked.
s = TrackingState()
expect(update(&s, true, .denied) == .none && s.issue == .denied, "denied")
expect(!TrackingIssue.denied.canRetry, "denied offers Settings")
expect(update(&s, true) == .start && s.issue == nil, "recovered")
expect(update(&s, true, .denied) == .stop && s.issue == .denied, "revoked")

s = TrackingState()
expect(s.update(wanted: true, access: .granted, supported: false) == .none, "unsupported")
expect(s.issue == .unsupported, "unsupported reason")

// Frames without a face are not a failure and never restart the session.
s = started()
let first = s.watchdog!
expect(s.frame(capture: 100), "frame")
expect(!s.timeout(first), "frames disarm the timeout")
expect(s.label(at: 5) == "顔を探しています" && s.running, "no face")
s.face(received: 5)
expect(s.fresh(at: 5.29) && s.label(at: 5.1) == nil, "fresh by receipt time")
expect(!s.fresh(at: 5.4), "expired")
expect(!s.frame(capture: 100) && !s.frame(capture: 99), "old frame")

// No callback after startup: one timeout, then only the user restarts.
s = started()
var token = s.watchdog!
expect(s.timeout(token) && !s.running && s.issue == .stalled, "stalled")
expect(!s.timeout(token), "timeout fires once")
expect(update(&s, true) == .none, "no retry loop")
expect(s.reset() == .none && update(&s, true) == .start, "retry")
expect(!s.timeout(token), "old timeout")
expect(s.timeout(s.watchdog!), "new timeout")
expect(update(&s, false) == .none && s.issue == nil, "toggle off clears")
expect(update(&s, true) == .start, "re-enter")

// Call interruption: wait for ARKit, then accept current frames.
s = started()
token = s.watchdog!
s.interrupt()
expect(!s.timeout(token) && s.running && s.issue == .interrupted, "interrupted, not paused")
expect(s.label(at: 0) == "カメラ中断中", "label")
expect(update(&s, true) == .none, "keeps session for auto resume")
s.interruptionEnded()
expect(s.issue == nil && s.watchdog != nil, "recovery is bounded")
token = s.watchdog!
expect(s.timeout(token) && s.issue == .stalled, "no frames after recovery")

// A newer frame without the end callback clears the flag.
s = started()
expect(s.frame(capture: 10), "frame")
s.face(received: 1)
s.interrupt()
expect(!s.fresh(at: 1), "face dropped")
expect(!s.frame(capture: 10) && s.interrupted, "queued old frame")
expect(!s.frame(capture: .infinity) && s.interrupted, "bad timestamp cannot wedge the next update")
expect(s.frame(capture: 11) && !s.interrupted, "current frame")
s.face(received: 2)
expect(!s.fresh(at: 1), "future sample is not current")
expect(s.fresh(at: 2) && s.label(at: 2) == nil, "tracking again")
s.interruptionEnded()
expect(s.watchdog == nil, "already delivering")

// Retry while interrupted, explicit stop, late callbacks.
s = started()
s.interrupt()
expect(s.reset() == .stop && update(&s, true) == .start, "manual restart")
expect(s.reset() == .stop, "explicit stop")
s.interrupt()
s.interruptionEnded()
s.face(received: 3)
expect(!s.frame(capture: 50) && s.issue == nil && s.label(at: 3) == nil, "stopped ignores")

// Session failure keeps the reason until retry or a new demand.
s = started()
expect(s.fail(.failed("x")) == .stop && s.issue == .failed("x"), "failed")
expect(update(&s, true) == .none, "no loop")
expect(update(&s, false) == .none && update(&s, true) == .start, "new demand")

// Sustained missing face: guidance with retry, session kept, automatic recovery.
func stream(_ s: inout TrackingState, from: Int, to: Int) {
  for i in from...to {
    _ = s.frame(capture: Double(i))
    s.tick(at: Double(i))
  }
}
s = started()
stream(&s, from: 1, to: 5)
expect(s.issue == nil && s.label(at: 5) == "顔を探しています", "brief search is not an error")
stream(&s, from: 6, to: 6)
expect(s.issue == .noFace && s.running && TrackingIssue.noFace.canRetry, "sustained loss")
expect(update(&s, true) == .none, "no automatic restart")
_ = s.frame(capture: 7)
s.face(received: 7)
expect(s.issue == nil && s.fresh(at: 7), "face returns by itself")

// Anchor loss on a current frame drops the face at once, without a notice.
_ = s.frame(capture: 8)
s.faceMissing()
s.tick(at: 7.1)
expect(!s.fresh(at: 7.1) && s.issue == nil, "no stale face")
s.face(received: 7.2)
stream(&s, from: 9, to: 12)
expect(s.issue == nil, "loss timer restarts after a face")

// Intermittent loss must never pass stale measurements to tracking consumers.
do {
  var preview = started()
  for i in 0..<120 {
    let t = 1 + Double(i) / 30
    _ = preview.frame(capture: t)
    if i.isMultiple(of: 2) { preview.face(received: t) } else { preview.faceMissing() }
    preview.tick(at: t)
    expect(preview.showsFace(at: t) && preview.label(at: t) == nil, "no preview flicker")
    expect(preview.fresh(at: t) == i.isMultiple(of: 2), "stale face stays absent")
  }
  expect(!preview.showsFace(at: 5.6) && preview.label(at: 5.6) == "顔を探しています", "persistent loss")
  _ = preview.frame(capture: 6)
  preview.face(received: 6)
  expect(!preview.showsFace(at: 6) && preview.fresh(at: 6), "single hit cannot flash preview")
  _ = preview.frame(capture: 6.04)
  preview.face(received: 6.04)
  expect(preview.showsFace(at: 6.04), "confirmed return")
  preview.interrupt()
  expect(!preview.showsFace(at: 6.05) && preview.label(at: 6.05) == "カメラ中断中", "interrupt immediately")
  _ = preview.reset()
  expect(!preview.showsFace(at: 6.06), "stop clears confirmation")
}

// Frames stop after arriving: stalled notice, cleared by a newer frame.
s = started()
_ = s.frame(capture: 1)
s.face(received: 10)
s.tick(at: 10)
s.tick(at: 12.9)
expect(s.issue == nil, "short gap")
s.tick(at: 13)
expect(s.issue == .stalled && s.running && !s.fresh(at: 10.1), "silent stall")
expect(!s.frame(capture: 1) && s.issue == .stalled, "old frame does not recover")
expect(s.frame(capture: 2) && s.issue == nil, "stream resumed")
s.tick(at: 20)
expect(s.issue == nil, "loss timing restarts after a stall")

// Retry acts once; a repeated tap does nothing.
s.tick(at: 23)
expect(s.issue == .stalled && s.retry() == .stop, "retry")
expect(update(&s, true) == .start && s.issue == nil, "new session")
expect(s.retry() == nil && s.running, "repeated retry ignored")

// Interruption takes precedence and resets the timers.
_ = s.frame(capture: 30)
s.tick(at: 30)
s.interrupt()
s.tick(at: 60)
expect(s.issue == .interrupted, "interrupted, not stalled")
_ = s.frame(capture: 31)
s.tick(at: 61)
expect(s.issue == nil, "fresh timers after interruption")

// Camera timestamps on uptime pass through unchanged, including delivery delay.
var clock = CaptureClock()
expect(clock.align(100, now: 100.02) == 100, "ordinary timestamp")
expect(clock.align(100.033, now: 100.4) == 100.033, "late delivery unchanged")

// An offset clock is shifted onto uptime, in either direction.
for offset in [-5000.0, 5000.0] {
  clock = CaptureClock()
  let first = clock.align(100 + offset, now: 100)
  expect(abs(first - 100) < 1e-6, "offset aligned")
  let next = clock.align(100.1 + offset, now: 100.13)
  expect(abs(next - 100.1) < 1e-6, "frame spacing kept")
}

// The motion wait ends on local time, whatever the camera clock says.
expect(CaptureClock.awaitsMotion(since: 100, now: 100.49), "brief wait")
expect(!CaptureClock.awaitsMotion(since: 100, now: 100.5), "delayed clock does not hang")

// An interruption keeps the clock; only a new session replaces it.
clock = CaptureClock()
_ = clock.align(10, now: 100)
expect(clock.align(11, now: 101.5) == 101, "lag kept after a short gap")
clock = CaptureClock()
expect(clock.align(200, now: 200.01) == 200, "new session forgets lag")

do {
  var center = FaceCenter()
  let forward = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
  let right = simd_quatf(angle: 1, axis: SIMD3<Float>(0, 1, 0))
  for _ in 0..<30 { _ = center.sample(forward, .zero, manual: false) }
  let transition = CenterTransition(origin: CenterTransition.Reference(center), start: 1)
  center.beginManual()
  for _ in 0..<30 {
    _ = center.sample(right, SIMD3(1, 0, 0), manual: true, eyeAngles: SIMD2(10, 0))
  }
  let middle = transition.reference(center, at: 1.275)!
  expect(abs(middle.rotation.angle - 0.5) < 0.001 && abs(middle.position.x - 0.5) < 0.001 &&
    abs(middle.gaze.x - 5) < 0.001, "center, position and gaze blend together")
  expect(transition.reference(center, at: 2)!.position.x == 1, "transition ends at the new center")
  expect(CenterTransition().reference(center, at: 1)!.position.x == 1, "disabled recenter is immediate")
}
for axis in 0...1 {
  for sign: Float in [-1, 1] {
    var presence = FacePresence()
    for i in 0...8 {
      var point = SIMD2<Float>(repeating: 0.5)
      point[axis] += sign * Float(i) * 0.045
      presence.observe(point, at: Double(i) / 30)
    }
    for i in 9...16 { presence.observe(nil, at: Double(i) / 30) }
    expect(!presence.exited, "brief obstruction at edge")
    for i in 17...35 {
      presence.observe(nil, at: Double(i) / 30)
      _ = presence.visibility(at: Double(i) / 30, enabled: true)
    }
    expect(presence.exited && presence.visibility(at: 1.2, enabled: true) == 0, "exit on each edge")
    presence.observe(.zero, at: 1.21)
    presence.observe(nil, at: 1.26)
    expect(presence.exited, "one frame does not resurrect model")
    presence.interrupt()
    expect(presence.exited && presence.visibility(at: 1.26, enabled: true) == 0, "camera interruption keeps exit")
    var intermittent = presence
    for i in 1...12 {
      intermittent.observe(i % 4 == 0 ? nil : SIMD2(repeating: 0.5), at: 1.26 + Double(i) / 30)
    }
    expect(!intermittent.exited, "short intermittent misses do not prevent return")
    var disabled = presence
    for i in 1...12 { _ = disabled.visibility(at: 1.26 + Double(i) / 30, enabled: false) }
    expect(disabled.visibility(at: 1.7, enabled: false) == 1, "disable exit while absent")
    for i in 1...18 {
      let t = 1.26 + Double(i) / 30
      presence.observe(SIMD2(repeating: 0.5), at: t)
      _ = presence.visibility(at: t, enabled: true)
    }
    expect(!presence.exited && presence.visibility(at: 1.9, enabled: true) == 1, "stable return")
  }
}
for points: [Float] in [[0.55, 0.74, 0.85, 0.86, 0.86, 0.86, 0.86], [0.5, 0.5, 0.51, 0.49], [0.88, 0.88, 0.88, 0.89],
  [0.98, 0.93, 0.88, 0.83], [0.5, 0.5, 0.5, 0.93]] {
  var presence = FacePresence()
  for (i, x) in points.enumerated() { presence.observe(SIMD2(x, 0.5), at: Double(i) / 20) }
  for i in points.count...20 { presence.observe(nil, at: Double(i) / 20) }
  expect(!presence.exited, "center obstruction, stationary edge, inward motion and outlier")
}

do {
  var presence = FacePresence()
  for i in 0...8 {
    presence.observe(SIMD2(0.5 + Float(i) * 0.045, 0.5), at: Double(i) / 30)
  }
  presence.deviceMoved(at: 0.28)
  for i in 9...40 { presence.observe(nil, at: Double(i) / 30) }
  expect(!presence.exited, "turning the phone is not an exit")
}

do {
  var presence = FacePresence()
  for i in 0...90 { presence.observe(SIMD2(0.5 + Float(i) / 210, 0.5), at: Double(i) / 30) }
  for i in 91...110 { presence.observe(nil, at: Double(i) / 30) }
  expect(presence.exited, "slow outward drift near edge")
}
do {
  expect(MouthCover.foreground([0.2, 0.1]) == nil, "sparse depth is unknown")
  expect(MouthCover.foreground([0, 0, 0, 0, 0.13, 0.2]) == false, "isolated foreground does not trigger")
  expect(MouthCover.foreground([0.08, 0.15, 0.13, 0.14, 0.015, 0.01]) == true, "broad lower face occlusion")
  var cover = MouthCover()
  var clean: [String: Float] = ["ParamMouthForm": 0.7, "arkit.jawOpen": 0.1, "ParamAngleX": 5]
  cover.update(false, at: 0, face: &clean)
  let bad: [String: Float] = ["ParamMouthForm": -0.3, "arkit.jawOpen": 0.9, "ParamAngleX": 15]
  var live = bad
  cover.update(true, at: 0.1, face: &live)
  expect(cover.amount == 0 && live["arkit.jawOpen"] == 0.1, "first candidate blocks a spurious jaw spike")
  cover.update(true, at: 0.14, face: &live)
  expect(cover.amount > 0 && cover.amount < 0.5, "smooth entry instead of snapping shut")
  cover.update(true, at: 0.24, face: &live)
  expect(cover.strength(at: 1) == 0, "absent depth and face cannot permanently suppress speech")
  expect(cover.amount == 1 && live["arkit.jawOpen"] == 0 && live["ParamMouthForm"] == 0.7 &&
    live["ParamAngleX"] == 15, "cup protects the smile and leaves head motion live")
  live = bad
  cover.update(nil, at: 0.32, face: &live)
  expect(cover.amount == 1, "depth gaps do not expose the cup")
  live = bad
  cover.update(false, at: 0.59, face: &live)
  expect(abs(cover.amount - 0.5) < 0.01, "mouth follows gradually after cup leaves")
  live = bad
  cover.update(false, at: 0.8, face: &live)
  expect(cover.amount == 0 && live == bad, "normal tracking recovered")
}

for hz in [30,60] {
  var cadence = CaptureCadence()
  var count = 0
  for i in 0..<(hz*10) {
    let t = Double(i)/Double(hz)
    if cadence.accept(t,at:t + Double(i%3)*0.002) { count += 1 }
  }
  expect(count == 300, "AR callback cadence at \(hz) Hz")
  expect(!cadence.accept(10,at:9.97), "coalesce burst")
  expect(cadence.accept(nil,at:10.03), "timer takes over after interruption")
  expect(!cadence.accept(10.04,at:10.04), "no duplicate on recovery")
  expect(cadence.accept(10.07,at:10.07), "capture resumes")
}
print("Tracking check passed: \(checks) assertions")
