import CoreVideo
import CryptoKit
import ImageIO
import MetalKit

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
final class Arena {
  let bytes: UnsafeMutableRawPointer
  init(_ size: Int) { bytes = .allocate(byteCount: size, alignment: 64) }
  deinit { bytes.deallocate() }
}
final class Avatar {
  let moc: Arena, memory: Arena, model: OpaquePointer
  let fingerprint: String
  let textures: [URL]
  var ids = [String: Int]()
  var base = [Float]()
  let count: Int
  var scale = SIMD4<Float>(1, 1, 0, 0)
  let file: ModelFile
  var parameters: [Parameter] {
    ids.map { id, j in
      let label = file.labels[id]
      return Parameter(
        id: id, name: label?.Name ?? id, group: file.labels[label?.GroupId ?? ""]?.Name ?? "その他",
        low: csmGetParameterMinimumValues(model)[j], base: base[j],
        high: csmGetParameterMaximumValues(model)[j])
    }.sorted { ids[$0.id]! < ids[$1.id]! }
  }
  init(_ file: ModelFile) throws {
    self.file = file
    let data = file.moc
    textures = file.textures
    fingerprint = file.id
    moc = Arena(data.count)
    data.copyBytes(to: moc.bytes.assumingMemoryBound(to: UInt8.self), count: data.count)
    guard csmHasMocConsistency(moc.bytes, UInt32(data.count)) != 0,
      let m = csmReviveMocInPlace(moc.bytes, UInt32(data.count))
    else { throw Failure("MOC3 読み込み失敗") }
    let size = csmGetSizeofModel(m)
    memory = Arena(Int(size))
    guard let p = csmInitializeModelInPlace(m, memory.bytes, size) else {
      throw Failure("モデル初期化失敗")
    }
    model = p
    count = Int(csmGetParameterCount(p))
    for i in 0..<count { ids[String(cString: csmGetParameterIds(p)[i]!)] = i }
    guard count > 0, count <= 4096 else { throw Failure("モデルのパラメータ数が非対応です") }
    base = Array(UnsafeBufferPointer(start: csmGetParameterDefaultValues(p), count: count))
    var canvas = csmVector2()
    var origin = csmVector2()
    var ppu: Float = 0
    csmReadCanvasInfo(p, &canvas, &origin, &ppu)
    guard canvas.Y > 0, ppu > 0 else { throw Failure("モデル寸法が不正です") }
    let y: Float = 5.6 * ppu / canvas.Y
    scale = SIMD4(y * 9 / 16, y, 0, 0.94 - origin.Y * y / ppu)
  }
  func pose(_ values: [String: Float]) -> [Float] {
    var a = base
    for (name, v) in values {
      if let i = ids[name] {
        a[i] = min(
          csmGetParameterMaximumValues(model)[i], max(csmGetParameterMinimumValues(model)[i], v))
      }
    }
    return a
  }
}
final class CameraBackground {
  private static let file = URL.applicationSupportDirectory
    .appending(path: "PuriCamera/background.jpg")
  // Session queue owns mutations. Render queues receive immutable snapshots.
  static var current = (try? Data(contentsOf: file)).flatMap(CameraBackground.init)

  static func save(_ image: CameraBackground?) throws {
    if let image {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      try image.data.write(to: file, options: .atomic)
    } else if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }

  let data: Data
  let image: CGImage

  init?(_ data: Data) {
    guard data.count <= 2_000_000,
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      properties[kCGImagePropertyPixelWidth] as? Int == 1280,
      properties[kCGImagePropertyPixelHeight] as? Int == 720,
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    self.image = image
    self.data = data
  }

  static func prepare(_ data: Data) throws -> CameraBackground {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 4096,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let context = CGContext(
        data: nil, width: 1280, height: 720, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure("背景に使える画像ファイルを1枚選んでください。") }
    let scale = max(1280 / CGFloat(image.width), 720 / CGFloat(image.height))
    let w = CGFloat(image.width) * scale
    let h = CGFloat(image.height) * scale
    context.setFillColor(red: 0.12, green: 0.18, blue: 0.26, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: (1280 - w) / 2, y: (720 - h) / 2, width: w, height: h))
    let jpeg = NSMutableData()
    guard let result = context.makeImage(),
      let output = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)
    else { throw Failure("背景画像を変換できませんでした。") }
    CGImageDestinationAddImage(
      output, result,
      [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    guard CGImageDestinationFinalize(output), let background = CameraBackground(jpeg as Data)
    else { throw Failure("背景画像を変換できませんでした。") }
    return background
  }

  func texture(_ device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    desc.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: desc),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.premultipliedFirst.rawValue),
      let bytes = context.data
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
      withBytes: bytes, bytesPerRow: width * 4)
    return texture
  }
}

final class Renderer {
  private struct Mesh {
    let positions, uvs, indices: MTLBuffer
  }
  private let pool: CVPixelBufferPool
  private var meshes: [Mesh?]
  // Bound persistent allocations for models with many alternate outfits.
  private var remainingMeshBytes = 32 * 1024 * 1024
  private var background: CameraBackground?
  private var backdrop: MTLTexture?
  private(set) var gpuTime = 0.0
  let avatar: Avatar, device: MTLDevice, queue: MTLCommandQueue
  var textures = [MTLTexture](), states = [MTLRenderPipelineState]()
  var cache: CVMetalTextureCache?
  let mask: MTLTexture
  private let width: Int, height: Int
  init(_ avatar: Avatar, preview: Bool = false) throws {
    width = preview ? 640 : 1280
    height = preview ? 360 : 720
    self.avatar = avatar
    meshes = Array(repeating: nil, count: Int(csmGetDrawableCount(avatar.model)))
    var buffers: CVPixelBufferPool?
    let attributes: [CFString: Any] = [
      kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    ]
    guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &buffers) == kCVReturnSuccess,
      let buffers else { throw Failure("描画バッファの作成に失敗しました") }
    pool = buffers
    guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
      throw Failure("Metal が使えません")
    }
    device = d
    queue = q
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]
    guard let t = d.makeTexture(descriptor: desc) else { throw Failure("マスク作成失敗") }
    mask = t
    CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
    let loader = MTKTextureLoader(device: d)
    textures = try avatar.textures.map {
      try loader.newTexture(
        URL: $0, options: [.SRGB: false, .origin: MTKTextureLoader.Origin.bottomLeft])
    }
    guard let lib = d.makeDefaultLibrary() else { throw Failure("Metalライブラリが見つかりません") }
    for mode in 0...2 {
      let p = MTLRenderPipelineDescriptor()
      p.vertexFunction = lib.makeFunction(name: "vert")
      p.fragmentFunction = lib.makeFunction(name: "frag")
      let a = p.colorAttachments[0]!
      a.pixelFormat = .bgra8Unorm
      a.isBlendingEnabled = true
      a.sourceRGBBlendFactor = mode == 2 ? .destinationColor : .one
      a.destinationRGBBlendFactor = mode == 1 ? .one : .oneMinusSourceAlpha
      a.sourceAlphaBlendFactor = .one
      a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
      states.append(try d.makeRenderPipelineState(descriptor: p))
    }
  }
  func draw(_ values: [Float], background: CameraBackground? = nil) -> CVPixelBuffer? {
    let p = avatar.model
    var buffer: CVPixelBuffer?
    guard values.count == avatar.count, values.allSatisfy({ $0.isFinite }),
      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let b = buffer,
      let cache, let cb = queue.makeCommandBuffer()
    else { return nil }
    for i in values.indices { csmGetParameterValues(p)[i] = values[i] }
    csmResetDrawableDynamicFlags(p)
    csmUpdateModel(p)
    var ref: CVMetalTexture?
    CVMetalTextureCacheCreateTextureFromImage(
      nil, cache, b, nil, .bgra8Unorm, width, height, 0, &ref)
    guard let ref, let target = CVMetalTextureGetTexture(ref) else { return nil }
    func begin(_ dst: MTLTexture, _ clear: Bool) -> MTLRenderCommandEncoder? {
      let pass = MTLRenderPassDescriptor()
      let a = pass.colorAttachments[0]!
      a.texture = dst
      a.loadAction = clear ? .clear : .load
      a.storeAction = .store
      a.clearColor =
        dst === mask ? MTLClearColorMake(0, 0, 0, 0) : MTLClearColorMake(0.12, 0.18, 0.26, 1)
      return cb.makeRenderCommandEncoder(descriptor: pass)
    }
    let flags = csmGetDrawableConstantFlags(p)!
    let order = csmGetDrawableRenderOrders(p)!
    func mesh(_ i: Int, _ enc: MTLRenderCommandEncoder, _ clip: Float, _ masking: Bool) {
      let n = Int(csmGetDrawableVertexCounts(p)[i])
      let k = Int(csmGetDrawableIndexCounts(p)[i])
      let ti = Int(csmGetDrawableTextureIndices(p)[i])
      guard flags[i] & 3 != 3, n > 0, k > 0, textures.indices.contains(ti),
        let pos = csmGetDrawableVertexPositions(p)[i]
      else { return }
      let buffers: Mesh
      if let cached = meshes[i] {
        buffers = cached
      } else {
        guard let uv = csmGetDrawableVertexUvs(p)[i], let ix = csmGetDrawableIndices(p)[i],
          let vb = device.makeBuffer(length: n * 8, options: .storageModeShared),
          let ub = device.makeBuffer(bytes: uv, length: n * 8),
          let ib = device.makeBuffer(bytes: ix, length: k * 2)
        else { return }
        buffers = Mesh(positions: vb, uvs: ub, indices: ib)
        let bytes = vb.allocatedSize + ub.allocatedSize + ib.allocatedSize
        if bytes <= remainingMeshBytes {
          meshes[i] = buffers
          remainingMeshBytes -= bytes
        }
      }
      // Topology is fixed. The previous draw waits for GPU completion before reuse.
      buffers.positions.contents().copyMemory(from: pos, byteCount: n * 8)
      var s = avatar.scale
      var opt = SIMD2<Float>(masking ? 1 : csmGetDrawableOpacities(p)[i], clip)
      enc.setRenderPipelineState(states[masking ? 0 : Int(flags[i] & 3) % 3])
      enc.setVertexBuffer(buffers.positions, offset: 0, index: 0)
      enc.setVertexBuffer(buffers.uvs, offset: 0, index: 1)
      enc.setVertexBytes(&s, length: 16, index: 2)
      enc.setFragmentTexture(textures[ti], index: 0)
      enc.setFragmentTexture(masking ? textures[ti] : mask, index: 1)
      enc.setFragmentBytes(&opt, length: 8, index: 0)
      enc.drawIndexedPrimitives(
        type: .triangle, indexCount: k, indexType: .uint16, indexBuffer: buffers.indices, indexBufferOffset: 0)
    }
    if self.background !== background {
      self.background = background
      backdrop = background?.texture(device, width: width, height: height)
    }
    var clear = true
    if let backdrop, let blit = cb.makeBlitCommandEncoder() {
      blit.copy(from: backdrop, to: target)
      blit.endEncoding()
      clear = false
    }
    guard var e = begin(target, clear) else { return nil }
    // Only a mask pass writes this texture. Inversion is applied by the reader.
    var currentMask = UnsafeBufferPointer<Int32>(start: nil, count: 0)
    for i in (0..<Int(csmGetDrawableCount(p))).sorted(by: { order[$0] < order[$1] })
    where csmGetDrawableDynamicFlags(p)[i] & 1 != 0 {
      let count = Int(csmGetDrawableMaskCounts(p)[i])
      let sources = UnsafeBufferPointer(start: csmGetDrawableMasks(p)[i], count: count)
      if count > 0 && !currentMask.elementsEqual(sources) {
        e.endEncoding()
        guard let m = begin(mask, true) else { return nil }
        for source in sources { mesh(Int(source), m, 0, true) }
        currentMask = sources
        m.endEncoding()
        guard let next = begin(target, false) else { return nil }
        e = next
      }
      mesh(i, e, count == 0 ? 0 : (flags[i] & 8 == 0 ? 1 : -1), false)
    }
    e.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    gpuTime = max(0, cb.gpuEndTime - cb.gpuStartTime) * 1000
    withExtendedLifetime(ref) {}
    return cb.status == .completed ? b : nil
  }
}
