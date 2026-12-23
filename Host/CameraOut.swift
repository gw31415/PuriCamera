import CoreMediaIO
import Foundation
import SystemExtensions

final class Activation: NSObject, OSSystemExtensionRequestDelegate {
  var note: (String) -> Void = { _ in }
  private var maintenance: OSSystemExtensionRequest?
  private var deferred: OSSystemExtensionRequest?

  func install(update: Bool = false) {
    let probe = CameraOut()
    if update {
      guard probe.viewerCount == 0 else {
        note("カメラ使用中または状態不明のため更新を保留しました。通話終了後に再実行してください")
        return
      }
    } else if probe.available {
      note("既存のカメラ拡張を維持しました")
      return
    }
    let r = OSSystemExtensionRequest.activationRequest(
      forExtensionWithIdentifier: "dev.amas.PuriCamera.macOS.Camera", queue: .main)
    if update { maintenance = r }
    r.delegate = self
    OSSystemExtensionManager.shared.submitRequest(r)
  }
  func request(
    _ request: OSSystemExtensionRequest,
    actionForReplacingExtension existing: OSSystemExtensionProperties,
    withExtension ext: OSSystemExtensionProperties
  ) -> OSSystemExtensionRequest.ReplacementAction {
    // Recheck after any delay for system approval. Never infer idle from a missing stream.
    guard CameraUpdate.permitsReplacement(
      requested: request === maintenance, installed: existing.bundleVersion,
      bundled: ext.bundleVersion, viewers: CameraOut().viewerCount)
    else {
      deferred = request
      note("既存のカメラ拡張を維持しました。更新が必要な場合は通話終了後に再実行してください")
      return .cancel
    }
    return .replace
  }
  func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
    note("システム設定でカメラ拡張を許可してください")
  }
  func request(
    _ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result
  ) { note(result == .completed ? "拡張を有効化しました" : "再起動が必要です") }
  func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
    note(error.localizedDescription)
  }
}
final class CameraOut {
  var demandChanged: () -> Void = {}
  var received: () -> Void = {}
  var listeners = [UInt32: CMIOObjectPropertyListenerBlock]()
  func observe(_ key: UInt32, _ action: @escaping () -> Void) throws {
    var a = address(key)
    let block: CMIOObjectPropertyListenerBlock = { [weak self, stream] _, _ in
      guard self?.stream == stream, self?.queue != nil else { return }
      action()
    }
    guard CMIOObjectAddPropertyListenerBlock(stream, &a, work, block) == 0 else {
      stop()
      throw Failure("カメラ拡張の通知を登録できません")
    }
    listeners[key] = block
  }
  var device: UInt32 = 0, stream: UInt32 = 0
  var queue: CMSimpleQueue?
  func address(_ key: UInt32) -> CMIOObjectPropertyAddress {
    .init(mSelector: key, mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
  }
  func ids(_ id: UInt32, _ key: UInt32) -> [UInt32] {
    var a = address(key)
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(id, &a, 0, nil, &size) == 0, size > 0 else { return [] }
    var v = [UInt32](repeating: 0, count: Int(size) / 4)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(id, &a, 0, nil, size, &used, &v) == 0 else { return [] }
    return v
  }
  func text(_ id: UInt32, _ key: UInt32) -> String? {
    var a = address(key)
    var s: Unmanaged<CFString>?
    var used: UInt32 = 0
    guard
      CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout.size(ofValue: s)), &used, &s)
        == 0
    else { return nil }
    return s?.takeRetainedValue() as String?
  }
  private var cameraDevice: UInt32? {
    ids(UInt32(kCMIOObjectSystemObject), UInt32(kCMIOHardwarePropertyDevices)).first { d in
      text(d, UInt32(kCMIODevicePropertyDeviceUID))?.lowercased()
        == cameraID.uuidString.lowercased()
    }
  }
  var available: Bool { cameraDevice != nil }
  var viewerCount: Int? {
    guard let d = cameraDevice,
      let sink = ids(d, UInt32(kCMIODevicePropertyStreams)).first(where: {
        ids($0, UInt32(kCMIOStreamPropertyDirection)).first == 0
      }), let value = text(sink, 0x6c32_646d)
    else { return nil }
    return Int(value)
  }
  func start() throws {
    if queue != nil { return }
    for d in ids(UInt32(kCMIOObjectSystemObject), UInt32(kCMIOHardwarePropertyDevices)) {
      guard
        text(d, UInt32(kCMIODevicePropertyDeviceUID))?.lowercased()
          == cameraID.uuidString.lowercased()
      else { continue }
      for s in ids(d, UInt32(kCMIODevicePropertyStreams)) {
        guard ids(s, UInt32(kCMIOStreamPropertyDirection)).first == 0 else { continue }
        var q: Unmanaged<CMSimpleQueue>?
        guard CMIOStreamCopyBufferQueue(s, { _, _, _ in }, nil, &q) == 0, let q else { continue }
        let target = q.takeRetainedValue()
        guard CMIODeviceStartStream(d, s) == 0 else { continue }
        device = d
        stream = s
        queue = target
        try observe(0x6c32_646d, demandChanged)
        try observe(0x6c32_6f6b, received)
        return
      }
    }
    throw Failure("PuriCameraの入力を開けません。拡張の許可と署名を確認してください")
  }
  func send(_ image: CVPixelBuffer) -> Int64? {
    guard let queue, CMSimpleQueueGetCount(queue) == 0 else { return nil }
    let t = hostClock()
    guard let s = sample(image, t) else { return nil }
    let ptr = Unmanaged.passRetained(s)
    guard CMSimpleQueueEnqueue(queue, element: ptr.toOpaque()) == 0 else {
      ptr.release()
      return nil
    }
    CameraFeed.shared.publish(image)
    return Int64((t.seconds * 1e6).rounded())
  }
  var idle: Bool { text(stream, 0x6c32_646d) == "0" }
  var ack: Int64 { Int64(text(stream, 0x6c32_6f6b) ?? "") ?? 0 }
  func stop() {
    if queue != nil { CameraFeed.shared.publish(nil) }
    for (key, block) in listeners {
      var a = address(key)
      CMIOObjectRemovePropertyListenerBlock(stream, &a, work, block)
    }
    listeners.removeAll()
    if queue != nil { CMIODeviceStopStream(device, stream) }
    queue = nil
  }
  deinit { stop() }
}
