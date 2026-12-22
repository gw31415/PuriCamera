import CoreVideo
import CryptoKit
import MetalKit

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
let width = 1280
let height = 720
func pixel() -> CVPixelBuffer? {
  var b: CVPixelBuffer?
  CVPixelBufferCreate(
    nil, width, height, kCVPixelFormatType_32BGRA,
    [
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    ] as CFDictionary, &b)
  return b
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
  init() throws {
    let root = Bundle.main.bundleURL
    #if os(macOS)
      let folder = root.appendingPathComponent("Contents/Resources/Hiyori")
    #else
      let folder = root.appendingPathComponent("Hiyori")
    #endif
    let meta = try Data(contentsOf: folder.appendingPathComponent("hiyori_pro_t11.model3.json"))
    struct Doc: Decodable {
      struct Files: Decodable {
        let Moc: String
        let Textures: [String]
      }
      let FileReferences: Files
    }
    let f = try JSONDecoder().decode(Doc.self, from: meta).FileReferences
    let data = try Data(contentsOf: folder.appendingPathComponent(f.Moc))
    textures = f.Textures.map { folder.appendingPathComponent($0) }
    var digest = SHA256()
    digest.update(data: meta)
    digest.update(data: data)
    digest.update(
      data: try Data(contentsOf: folder.appendingPathComponent("hiyori_pro_t11.physics3.json")))
    for url in textures { digest.update(data: try Data(contentsOf: url)) }
    fingerprint = Data(digest.finalize()).base64EncodedString()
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
    base = Array(UnsafeBufferPointer(start: csmGetParameterDefaultValues(p), count: count))
    for i in 0..<Int(csmGetPartCount(p)) {
      let id = String(cString: csmGetPartIds(p)[i]!)
      if id == "PartArmB" || id == "PartSketch" || id == "PartBackground" { csmGetPartOpacities(p)[i] = 0 }
      if id == "PartArmA" { csmGetPartOpacities(p)[i] = 1 }
    }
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
final class Renderer {
  private(set) var gpuTime = 0.0
  let avatar: Avatar, device: MTLDevice, queue: MTLCommandQueue
  var textures = [MTLTexture](), states = [MTLRenderPipelineState]()
  var cache: CVMetalTextureCache?
  let mask: MTLTexture
  init(_ avatar: Avatar) throws {
    self.avatar = avatar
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
  func draw(_ values: [Float]) -> CVPixelBuffer? {
    let p = avatar.model
    guard values.count == avatar.count, values.allSatisfy({ $0.isFinite }), let b = pixel(),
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
    func mesh(_ i: Int, _ enc: MTLRenderCommandEncoder?, _ clip: Float, _ masking: Bool) {
      let n = Int(csmGetDrawableVertexCounts(p)[i])
      let k = Int(csmGetDrawableIndexCounts(p)[i])
      let ti = Int(csmGetDrawableTextureIndices(p)[i])
      guard let enc, n > 0, k > 0, textures.indices.contains(ti),
        let pos = csmGetDrawableVertexPositions(p)[i], let uv = csmGetDrawableVertexUvs(p)[i],
        let ix = csmGetDrawableIndices(p)[i], let vb = device.makeBuffer(bytes: pos, length: n * 8),
        let ub = device.makeBuffer(bytes: uv, length: n * 8),
        let ib = device.makeBuffer(bytes: ix, length: k * 2)
      else { return }
      var s = avatar.scale
      var opt = SIMD2<Float>(masking ? 1 : csmGetDrawableOpacities(p)[i], clip)
      enc.setRenderPipelineState(states[masking ? 0 : Int(flags[i] & 3) % 3])
      enc.setVertexBuffer(vb, offset: 0, index: 0)
      enc.setVertexBuffer(ub, offset: 0, index: 1)
      enc.setVertexBytes(&s, length: 16, index: 2)
      enc.setFragmentTexture(textures[ti], index: 0)
      enc.setFragmentTexture(masking ? textures[ti] : mask, index: 1)
      enc.setFragmentBytes(&opt, length: 8, index: 0)
      enc.drawIndexedPrimitives(
        type: .triangle, indexCount: k, indexType: .uint16, indexBuffer: ib, indexBufferOffset: 0)
    }
    var e = begin(target, true)
    for i in (0..<Int(csmGetDrawableCount(p))).sorted(by: { order[$0] < order[$1] })
    where csmGetDrawableDynamicFlags(p)[i] & 1 != 0 {
      let count = Int(csmGetDrawableMaskCounts(p)[i])
      if count > 0 {
        e?.endEncoding()
        let m = begin(mask, true)
        for j in 0..<count { mesh(Int(csmGetDrawableMasks(p)[i]![j]), m, 0, true) }
        m?.endEncoding()
        e = begin(target, false)
      }
      mesh(i, e, count == 0 ? 0 : (flags[i] & 8 == 0 ? 1 : -1), false)
    }
    e?.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    gpuTime = max(0, cb.gpuEndTime - cb.gpuStartTime) * 1000
    withExtendedLifetime(ref) {}
    return cb.status == .completed ? b : nil
  }
}
