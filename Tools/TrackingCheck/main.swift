import Foundation

var checks = 0
func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
  checks += 1
  if !condition {
    print("FAIL line \(line): \(message)")
    exit(1)
  }
}
func update(_ s: inout TrackingState, _ wanted: Bool, _ access: CameraAccess = .granted)
  -> TrackingState.Action
{ s.update(wanted: wanted, access: access, supported: true) }
func started() -> TrackingState {
  var s = TrackingState()
  _ = update(&s, true)
  return s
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

print("Tracking check passed: \(checks) assertions")
