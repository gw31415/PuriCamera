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
    return try prepare(source(data), crop: BackgroundCrop())
  }

  static func source(_ data: Data) throws -> CGImage {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 4096,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw Failure("背景に使える画像ファイルを1枚選んでください。") }
    return image
  }

  static func prepare(_ image: CGImage, crop: BackgroundCrop) throws -> CameraBackground {
    guard let context = CGContext(
        data: nil, width: 1280, height: 720, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure("背景に使える画像ファイルを1枚選んでください。") }
    let rect = crop.rect(image, width: 1280)
    context.setFillColor(red: 0.12, green: 0.18, blue: 0.26, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: rect.minX, y: 720 - rect.maxY, width: rect.width, height: rect.height))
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

struct DrawableOrder {
  private var previous = [Int32]()
  private(set) var indices = [Int]()

  // Hidden parts can change order too. Visibility is tested on every draw.
  mutating func update(_ orders: UnsafeBufferPointer<Int32>) {
    guard let base = orders.baseAddress, !orders.isEmpty else {
      previous.removeAll()
      indices.removeAll()
      return
    }
    if previous.count == orders.count && previous.withUnsafeBytes({
      memcmp($0.baseAddress!, base, $0.count) == 0
    }) { return }
    previous = Array(orders)
    indices = orders.indices.sorted { orders[$0] < orders[$1] }
  }
}

// The encoder and camera always see 1280x720. Never trade detail for a
// network stall or a single slow draw. Quality priority pins native pixels.
struct RenderResolution {
  private(set) var reduced = false
  private var pressure = 0
  private var recovery = 0

  mutating func observe(gpuMS: Double, hot: Bool, quality: Int) {
    if quality == 2 { self = Self(); return }
    let budget = quality == 3 ? 14.0 : 21.0
    if reduced {
      recovery = !hot && gpuMS > 0 && gpuMS < budget * 0.5 ? recovery + 1 : 0
      if recovery >= 150 { self = Self() }
    } else {
      pressure = hot || gpuMS > budget ? pressure + 1 : max(0, pressure - 2)
      if pressure >= 60 { reduced = true }
    }
  }
}

final class Renderer {
  private struct Mesh {
    let positions, uvs, indices: MTLBuffer
  }
  private let pool: CVPixelBufferPool
  private var meshes: [Mesh?]
  private var orderCache = DrawableOrder()
  private(set) var resolution = RenderResolution()
  private var reduced: (color: MTLTexture, mask: MTLTexture)?
  // Bound persistent allocations for models with many alternate outfits.
  private var remainingMeshBytes = 32 * 1024 * 1024
  private var background: CameraBackground?
  private var backdrop: MTLTexture?
  private var smallBackdrop: MTLTexture?
  private var coverage = [MTLTexture]()
  private let batchMasks: Bool
  private(set) var gpuTime = 0.0
  let avatar: Avatar, device: MTLDevice, queue: MTLCommandQueue
  var textures = [MTLTexture](), states = [MTLRenderPipelineState]()
  var cache: CVMetalTextureCache?
  let mask: MTLTexture
  private let width: Int, height: Int
  init(_ avatar: Avatar, preview: Bool = false, resolution: RenderResolution = RenderResolution(),
       batchMasks: Bool = true) throws {
    self.batchMasks = batchMasks
    self.resolution = resolution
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
      pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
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
    for mode in 0...5 {
      let p = MTLRenderPipelineDescriptor()
      p.vertexFunction = lib.makeFunction(name: mode >= 4 ? "fadeVertex" : "vert")
      p.fragmentFunction = lib.makeFunction(name: mode == 5 ? "resizeFragment" : mode == 4 ? "fadeFragment" : mode == 3 ? "maskFragment" : "frag")
      let a = p.colorAttachments[0]!
      a.pixelFormat = mode == 3 ? .r8Unorm : .bgra8Unorm
      a.isBlendingEnabled = mode != 5
      a.sourceRGBBlendFactor = mode == 2 ? .destinationColor : .one
      a.destinationRGBBlendFactor = mode == 1 ? .one : .oneMinusSourceAlpha
      a.sourceAlphaBlendFactor = .one
      a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
      states.append(try d.makeRenderPipelineState(descriptor: p))
    }
  }
  func draw(_ values: [Float], background: CameraBackground? = nil, visibility: Float = 1,
            quality: Int? = nil) -> CVPixelBuffer? {
    let p = avatar.model
    var buffer: CVPixelBuffer?
    guard values.count == avatar.count, values.allSatisfy({ $0.isFinite }),
      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let b = buffer,
      let cache, let cb = queue.makeCommandBuffer()
    else { return nil }
    if visibility > 0 {
      for i in values.indices { csmGetParameterValues(p)[i] = values[i] }
      csmResetDrawableDynamicFlags(p)
      csmUpdateModel(p)
    }
    var ref: CVMetalTexture?
    CVMetalTextureCacheCreateTextureFromImage(
      nil, cache, b, nil, .bgra8Unorm, width, height, 0, &ref)
    guard let ref, let output = CVMetalTextureGetTexture(ref) else { return nil }
    let quality = width == 1280 ? quality : nil
    if quality == nil || quality == 2 { resolution = RenderResolution() }
    if !resolution.reduced { reduced = nil }
    if resolution.reduced, reduced == nil {
      let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm, width: 960, height: 540, mipmapped: false)
      desc.storageMode = .private
      desc.usage = [.renderTarget, .shaderRead]
      let color = device.makeTexture(descriptor: desc)
      desc.pixelFormat = .r8Unorm
      if let color, let coverage = device.makeTexture(descriptor: desc) {
        reduced = (color, coverage)
      } else { resolution = RenderResolution() }
    }
    let surfaces = visibility == 1 ? reduced : nil
    let target = surfaces?.color ?? output
    let mask = surfaces?.mask ?? self.mask
    func begin(_ dst: MTLTexture, _ clear: Bool) -> MTLRenderCommandEncoder? {
      let pass = MTLRenderPassDescriptor()
      let a = pass.colorAttachments[0]!
      a.texture = dst
      a.loadAction = clear ? .clear : .load
      a.storeAction = .store
      a.clearColor =
        dst.pixelFormat == .r8Unorm ? MTLClearColorMake(0, 0, 0, 0) : MTLClearColorMake(0.12, 0.18, 0.26, 1)
      return cb.makeRenderCommandEncoder(descriptor: pass)
    }
    let flags = csmGetDrawableConstantFlags(p)!
    if visibility > 0 {
      orderCache.update(UnsafeBufferPointer(start: csmGetDrawableRenderOrders(p), count: meshes.count))
    }
    var selectedMask = mask
    func mesh(_ i: Int, _ enc: MTLRenderCommandEncoder, _ clip: Float, _ masking: Bool) {
      guard meshes.indices.contains(i) else { return }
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
      enc.setRenderPipelineState(states[masking ? 3 : Int(flags[i] & 3) % 3])
      enc.setVertexBuffer(buffers.positions, offset: 0, index: 0)
      enc.setVertexBuffer(buffers.uvs, offset: 0, index: 1)
      enc.setVertexBytes(&s, length: 16, index: 2)
      enc.setFragmentTexture(textures[ti], index: 0)
      enc.setFragmentTexture(masking ? textures[ti] : selectedMask, index: 1)
      enc.setFragmentBytes(&opt, length: 8, index: 0)
      enc.drawIndexedPrimitives(
        type: .triangle, indexCount: k, indexType: .uint16, indexBuffer: buffers.indices, indexBufferOffset: 0)
    }
    if self.background !== background {
      self.background = background
      backdrop = nil
      smallBackdrop = nil
    }
    if surfaces == nil {
      if backdrop == nil { backdrop = background?.texture(device, width: width, height: height) }
    } else if smallBackdrop == nil {
      smallBackdrop = background?.texture(device, width: target.width, height: target.height)
    }
    let photo = surfaces == nil ? backdrop : smallBackdrop
    let dynamic = csmGetDrawableDynamicFlags(p)
    let indices = visibility > 0 ? orderCache.indices : []
    func sources(_ i: Int) -> UnsafeBufferPointer<Int32> {
      UnsafeBufferPointer(start: csmGetDrawableMasks(p)[i], count: Int(csmGetDrawableMaskCounts(p)[i]))
    }
    func writeMask(_ list: UnsafeBufferPointer<Int32>, to destination: MTLTexture) -> Bool {
      guard let m = begin(destination, true) else { return false }
      for source in list { mesh(Int(source), m, 0, true) }
      m.endEncoding()
      return true
    }

    // Bound extra R8 storage to two masks. Keep the single-mask path on
    // large rigs, under GPU pressure, or when Metal cannot allocate them.
    var groups = [UnsafeBufferPointer<Int32>]()
    if batchMasks && surfaces == nil {
      for i in indices where dynamic![i] & 1 != 0 {
        let list = sources(i)
        guard !list.isEmpty, !groups.contains(where: { $0.elementsEqual(list) }) else { continue }
        if groups.count == 3 { groups.removeAll(); break }
        groups.append(list)
      }
    } else { coverage.removeAll() }
    while groups.count > coverage.count + 1 {
      let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
      desc.storageMode = .private
      desc.usage = [.renderTarget, .shaderRead]
      guard let texture = device.makeTexture(descriptor: desc) else { groups.removeAll(); break }
      coverage.append(texture)
    }
    func layer(_ index: Int) -> MTLTexture { index == 0 ? mask : coverage[index - 1] }
    for (index, list) in groups.enumerated() {
      guard writeMask(list, to: layer(index)) else { return nil }
    }
    guard var e = begin(target, true) else { return nil }
    if let photo {
      var options = SIMD2<Float>(1, 1)
      e.setRenderPipelineState(states[4])
      e.setFragmentTexture(photo, index: 0)
      e.setFragmentBytes(&options, length: 8, index: 0)
      e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
    var currentMask = UnsafeBufferPointer<Int32>(start: nil, count: 0)
    for i in indices where dynamic![i] & 1 != 0 {
      let list = sources(i)
      if !list.isEmpty {
        if let index = groups.firstIndex(where: { $0.elementsEqual(list) }) {
          selectedMask = layer(index)
        } else if !currentMask.elementsEqual(list) {
          e.endEncoding()
          guard writeMask(list, to: mask), let next = begin(target, false) else { return nil }
          currentMask = list
          e = next
        }
      }
      mesh(i, e, list.isEmpty ? 0 : (flags[i] & 8 == 0 ? 1 : -1), false)
    }
    if visibility > 0 && visibility < 1 {
      var options = SIMD2<Float>(1 - visibility, photo == nil ? 0 : 1)
      e.setRenderPipelineState(states[4])
      e.setFragmentTexture(photo ?? mask, index: 0)
      e.setFragmentBytes(&options, length: 8, index: 0)
      e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
    e.endEncoding()
    if surfaces != nil {
      guard let resolve = begin(output, true) else { return nil }
      resolve.setRenderPipelineState(states[5])
      resolve.setFragmentTexture(target, index: 0)
      resolve.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      resolve.endEncoding()
    }
    cb.commit()
    cb.waitUntilCompleted()
    gpuTime = max(0, cb.gpuEndTime - cb.gpuStartTime) * 1000
    if let quality, visibility == 1, cb.status == .completed {
      resolution.observe(gpuMS: gpuTime, hot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue, quality: quality)
    }
    withExtendedLifetime(ref) {}
    return cb.status == .completed ? b : nil
  }
}
