import Foundation
import VideoToolbox

// Independent IDR access units can be dropped without retaining decoder dependencies.
final class Codec {
  var encoder: VTCompressionSession?
  var decoder: VTDecompressionSession?
  var format: CMFormatDescription?
  deinit {
    if let encoder { VTCompressionSessionInvalidate(encoder) }
    if let decoder { VTDecompressionSessionInvalidate(decoder) }
  }
  func encode(_ b: CVPixelBuffer, _ seq: UInt64, _ done: @escaping (Data?) -> Void) {
    if encoder == nil {
      let hw =
        [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
      guard
        VTCompressionSessionCreate(
          allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_H264,
          encoderSpecification: hw, imageBufferAttributes: nil, compressedDataAllocator: nil,
          outputCallback: nil, refcon: nil, compressionSessionOut: &encoder) == 0, let encoder
      else {
        done(nil)
        return
      }
      let opts: [CFString: Any] = [
        kVTCompressionPropertyKey_MaxFrameDelayCount: 0, kVTCompressionPropertyKey_RealTime: true,
        kVTCompressionPropertyKey_AllowFrameReordering: false,
        kVTCompressionPropertyKey_MaxKeyFrameInterval: 1,
        kVTCompressionPropertyKey_AverageBitRate: 8_000_000,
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
    let status = VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: b, presentationTimeStamp: CMTime(value: Int64(seq), timescale: 30),
      duration: .invalid,
      frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
      infoFlagsOut: nil
    ) { status, _, s in
      guard status == 0, let s, let fmt = s.formatDescription, let block = s.dataBuffer else {
        done(nil)
        return
      }
      var parts = [Data]()
      for i in 0...1 {
        var ptr: UnsafePointer<UInt8>?
        var len = 0
        guard
          CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == 0, let ptr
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
      done(try? PropertyListEncoder().encode(parts))
    }
    if status != 0 { done(nil) }
  }
  func decode(_ data: Data) -> CVPixelBuffer? {
    guard let a = try? PropertyListDecoder().decode([Data].self, from: data), a.count == 3,
      a.allSatisfy({ !$0.isEmpty })
    else { return nil }
    var f: CMFormatDescription?
    let result = a[0].withUnsafeBytes { (s: UnsafeRawBufferPointer) in
      a[1].withUnsafeBytes { (p: UnsafeRawBufferPointer) in
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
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
          allocator: nil, formatDescription: f, decoderSpecification: nil,
          imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
            as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder) == 0
      else { return nil }
    }
    var bb: CMBlockBuffer?
    var sample: CMSampleBuffer?
    let n = a[2].count
    guard let decoder,
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &bb) == 0,
      let bb
    else { return nil }
    guard
      a[2].withUnsafeBytes({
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
    return rc == 0 ? output : nil
  }
}
