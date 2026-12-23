import Foundation
import VideoToolbox

// Every dependent unit names the actual previous encode, not the previous ARKit tick.
struct AccessUnit {
  let hevc: Bool
  let reference: UInt64
  let parts: [Data]
  var bytes: Data {
    var d = Data([0x56, 2, hevc ? 1 : 0, 0])
    withUnsafeBytes(of: reference.bigEndian) { d.append(contentsOf: $0) }
    for i in 0..<4 {
      let size = i < parts.count ? parts[i].count : 0
      withUnsafeBytes(of: UInt32(size).bigEndian) { d.append(contentsOf: $0) }
    }
    for part in parts { d.append(part) }
    return d
  }
  static func isDependent(_ d: Data) -> Bool {
    guard d.count >= 28, d.first == 0x56 else { return false }
    return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) != 0 }
  }
  static func parse(_ d: Data) -> AccessUnit? {
    guard d.count >= 28, d.prefix(2) == Data([0x56, 2]) else { return nil }
    return d.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> AccessUnit? in
      let h = b[2] == 1
      guard b[2] <= 1, h || b.loadUnaligned(fromByteOffset: 24, as: UInt32.self) == 0 else {
        return nil
      }
      let ref = b.loadUnaligned(fromByteOffset: 4, as: UInt64.self).bigEndian
      var pos = 28
      var parts = [Data]()
      for i in 0..<(h ? 4 : 3) {
        let length = Int(b.loadUnaligned(fromByteOffset: 12 + i * 4, as: UInt32.self).bigEndian)
        guard length > 0, length <= b.count - pos else { return nil }
        parts.append(Data(b[pos..<(pos + length)]))
        pos += length
      }
      return pos == b.count ? AccessUnit(hevc: h, reference: ref, parts: parts) : nil
    }
  }
}
final class Codec {
  let options: VideoOptions?
  private var previous: UInt64 = 0
  private var decoded: UInt64 = 0
  private var bitrate = 0
  init(_ options: VideoOptions? = nil) { self.options = options }
  var encoder: VTCompressionSession?
  var decoder: VTDecompressionSession?
  var format: CMFormatDescription?
  deinit {
    if let encoder { VTCompressionSessionInvalidate(encoder) }
    if let decoder { VTDecompressionSessionInvalidate(decoder) }
  }
  func encode(
    _ b: CVPixelBuffer, _ seq: UInt64, force: Bool = false, limit: Int? = nil,
    _ done: @escaping (Data?) -> Void
  ) {
    let hevc = options?.hevc == true
    let intra = options?.intra ?? true
    let rate = min(options?.bitrate ?? 8_000_000, limit ?? 8_000_000)
    if encoder == nil {
      let hw =
        [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
      guard
        VTCompressionSessionCreate(
          allocator: nil, width: 1280, height: 720,
          codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
          encoderSpecification: hw, imageBufferAttributes: nil, compressedDataAllocator: nil,
          outputCallback: nil, refcon: nil, compressionSessionOut: &encoder) == 0, let encoder
      else {
        done(nil)
        return
      }
      if options?.quality == 1 {
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
      }
      let opts: [CFString: Any] = [
        kVTCompressionPropertyKey_MaxFrameDelayCount: 0, kVTCompressionPropertyKey_RealTime: true,
        kVTCompressionPropertyKey_AllowFrameReordering: false,
        kVTCompressionPropertyKey_MaxKeyFrameInterval: intra ? 1 : 15,
        kVTCompressionPropertyKey_AverageBitRate: rate,
        kVTCompressionPropertyKey_ExpectedFrameRate: 30,
      ]
      guard VTSessionSetProperties(encoder, propertyDictionary: opts as CFDictionary) == 0 else {
        VTCompressionSessionInvalidate(encoder)
        self.encoder = nil
        done(nil)
        return
      }
    }
    guard let encoder else {
      done(nil)
      return
    }
    if rate != bitrate {
      VTSessionSetProperty(
        encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as NSNumber)
      bitrate = rate
    }
    let ref = previous
    previous = seq
    let binary = options != nil
    let status = VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: b, presentationTimeStamp: CMTime(value: Int64(seq), timescale: 30),
      duration: .invalid,
      frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: intra || force || ref == 0]
        as CFDictionary,
      infoFlagsOut: nil
    ) { status, _, s in
      guard status == 0, let s, let fmt = s.formatDescription, let block = s.dataBuffer else {
        done(nil)
        return
      }
      var parts = [Data]()
      for i in 0..<(hevc ? 3 : 2) {
        var ptr: UnsafePointer<UInt8>?
        var len = 0
        let rc =
          hevc
          ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard rc == 0, let ptr
        else {
          done(nil)
          return
        }
        parts.append(Data(bytes: ptr, count: len))
      }
      var data = Data(count: CMBlockBufferGetDataLength(block))
      let rc = data.withUnsafeMutableBytes {
        CMBlockBufferCopyDataBytes(
          block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
      }
      guard rc == 0 else {
        done(nil)
        return
      }
      parts.append(data)
      if binary {
        let attachments =
          CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]]
        let dependent = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        done(AccessUnit(hevc: hevc, reference: dependent ? ref : 0, parts: parts).bytes)
      } else {
        done(try? PropertyListEncoder().encode(parts))
      }
    }
    if status != 0 { done(nil) }
  }
  func decode(_ data: Data, seq: UInt64) -> CVPixelBuffer? {
    let a: [Data]
    if let u = AccessUnit.parse(data) {
      guard u.reference == 0 || u.reference == decoded else { return nil }
      a = u.parts
    } else {
      guard let parts = try? PropertyListDecoder().decode([Data].self, from: data),
        parts.count == 3, parts.allSatisfy({ !$0.isEmpty })
      else { return nil }
      a = parts
    }
    var f: CMFormatDescription?
    let result = a[0].withUnsafeBytes { (s: UnsafeRawBufferPointer) in
      a[1].withUnsafeBytes { (p: UnsafeRawBufferPointer) in
        if a.count == 4 {
          return a[2].withUnsafeBytes { (q: UnsafeRawBufferPointer) in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
              allocator: nil, parameterSetCount: 3,
              parameterSetPointers: [
                s.bindMemory(to: UInt8.self).baseAddress!,
                p.bindMemory(to: UInt8.self).baseAddress!,
                q.bindMemory(to: UInt8.self).baseAddress!,
              ],
              parameterSetSizes: [s.count, p.count, q.count], nalUnitHeaderLength: 4,
              extensions: nil, formatDescriptionOut: &f)
          }
        }
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: 2,
          parameterSetPointers: [
            s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!,
          ], parameterSetSizes: [s.count, p.count], nalUnitHeaderLength: 4, formatDescriptionOut: &f
        )
      }
    }
    guard result == 0, let f, f.dimensions.width == 1280, f.dimensions.height == 720 else {
      return nil
    }
    if decoder == nil || format != f {
      if let decoder { VTDecompressionSessionInvalidate(decoder) }
      decoder = nil
      format = f
      guard
        VTDecompressionSessionCreate(
          allocator: nil, formatDescription: f,
          decoderSpecification: [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
          ] as CFDictionary,
          imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
            as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder) == 0
      else { return nil }
    }
    var bb: CMBlockBuffer?
    var sample: CMSampleBuffer?
    let n = a.last!.count
    guard let decoder,
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &bb) == 0,
      let bb
    else { return nil }
    guard
      a.last!.withUnsafeBytes({
        CMBlockBufferReplaceDataBytes(
          with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: n)
      }) == 0,
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: bb, formatDescription: f, sampleCount: 1,
        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
        sampleSizeArray: [n], sampleBufferOut: &sample) == 0, let sample
    else { return nil }
    var output: CVPixelBuffer?
    let rc = VTDecompressionSessionDecodeFrame(
      decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil
    ) { status, _, image, _, _ in if status == 0 { output = image } }
    guard rc == 0, let output else { return nil }
    decoded = seq
    return output
  }
}
