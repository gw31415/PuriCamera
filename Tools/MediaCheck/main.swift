import Foundation
import VideoToolbox

@testable import PuriCamera

func measure(_ original: Packet) throws {
  var p = original
  p.videoVersion = 2
  var samples = [Double]()
  var bytes = 0
  for i in 0..<1100 {
    let start = DispatchTime.now().uptimeNanoseconds
    let data = try MediaWire.encode(p)
    let q = try MediaWire.decode(data)
    let end = DispatchTime.now().uptimeNanoseconds
    precondition(q.seq == p.seq && q.image == p.image && q.values.count == p.values.count)
    bytes = data.count + 4
    if i >= 100 { samples.append(Double(end - start) / 1000) }
  }
  samples.sort()
  print(
    bytes, "bytes", Double(bytes) * 240 / 1e6, "Mbps @30, us p50/p95", samples[499], samples[949])
}
try measure(
  Packet(kind: "frame", seq: 42, image: Data((0..<33333).map { UInt8(truncatingIfNeeded: $0) })))
try measure(
  Packet(
    kind: "frame", hash: String(repeating: "a", count: 64), seq: 42,
    values: (0..<128).map { sin(Float($0)) * 30 }))

var timed = Packet(kind: "frame", seq: 17, image: Data([1, 2, 3]), videoVersion: 2)
let plain = try MediaWire.encode(timed)
timed.timings = [123, 456, 789, 1000]
var extended = try MediaWire.encode(timed)
let decoded = try MediaWire.decode(extended)
precondition(extended.count == plain.count + 16 && decoded.timings == timed.timings)
precondition(decoded.image == timed.image)
for length in 60..<76 {
  precondition((try? MediaWire.decode(extended.prefix(length))) == nil)
}
extended[43] = 15
precondition((try? MediaWire.decode(extended)) == nil)

let snapshot = Packet(
  kind: "frame", hash: "試験", seq: 9, values: [0.1, -2.02, 31], heat: 2,
  health: RenderHealth(battery: 20, lowPower: true, renderMS: 2.3), audioLease: Data([1, 2]),
  videoVersion: 2, visibility: 0.4)
let raw = try MediaWire.encode(snapshot)
let copy = try MediaWire.decode(raw)
precondition(
  copy.id == snapshot.id && copy.hash == snapshot.hash && copy.visibility == snapshot.visibility
    && copy.health?.renderMS == 2.3 && copy.audioLease == snapshot.audioLease)
precondition(zip(copy.values, snapshot.values).allSatisfy { abs($0 - $1) <= 1 / 2048 })
for i in 0..<raw.count { precondition((try? MediaWire.decode(raw.prefix(i))) == nil) }
var wide = snapshot
wide.values = [-2048.39, 0.125]
let full = try MediaWire.decode(MediaWire.encode(wide))
precondition(full.values == wide.values)

let avatar = try Avatar(ModelFile(ModelFile.standard))
let renderer = try Renderer(avatar)
for options: VideoOptions? in [
  nil, VideoOptions(intra: true), VideoOptions(), VideoOptions(hevc: true),
] {
  let codec = Codec(options)
  var times = [Double]()
  var bytes = 0
  var losses = 0
  var error = 0.0
  for i in 1...90 {
    let b = renderer.draw(avatar.pose(["ParamAngleX": sin(Float(i) / 10) * 25]))!
    let start = DispatchTime.now().uptimeNanoseconds
    let sem = DispatchSemaphore(value: 0)
    var result: Data?
    codec.encode(b, UInt64(i), force: i == 9) {
      result = $0
      sem.signal()
    }
    precondition(sem.wait(timeout: .now() + 5) == .success)
    guard let result else {
      print("encoder unavailable", String(describing: options))
      break
    }
    bytes += result.count
    if i == 7 { continue }
    guard let out = codec.decode(result, seq: UInt64(i)) else {
      precondition(i == 8 && options?.intra == false)
      losses += 1
      continue
    }
    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    CVPixelBufferLockBaseAddress(b, .readOnly)
    CVPixelBufferLockBaseAddress(out, .readOnly)
    for y in stride(from: 0, to: 720, by: 12) {
      let a = CVPixelBufferGetBaseAddress(b)!.advanced(by: y * CVPixelBufferGetBytesPerRow(b))
        .assumingMemoryBound(to: UInt8.self)
      let c = CVPixelBufferGetBaseAddress(out)!.advanced(by: y * CVPixelBufferGetBytesPerRow(out))
        .assumingMemoryBound(to: UInt8.self)
      for x in stride(from: 0, to: 1280, by: 16) {
        for j in 0..<3 {
          let v = Double(a[x * 4 + j]) - Double(c[x * 4 + j])
          error += v * v
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(out, .readOnly)
    CVPixelBufferUnlockBaseAddress(b, .readOnly)
  }
  if !times.isEmpty {
    times.sort()
    print(
      String(describing: options), "Mbps", Double(bytes) * 8 / 3e6, "ms p50 p95",
      times[times.count / 2], times[times.count * 95 / 100], "PSNR",
      10 * log10(65025 * Double(times.count * 14400) / error), "blocked", losses)
  }
}
