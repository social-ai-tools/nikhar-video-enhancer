import Foundation
import Metal
import CoreVideo
import CoreMedia
import AVFoundation

struct AppError: LocalizedError { let m: String; init(_ m: String) { self.m = m }; var errorDescription: String? { m } }

enum Engine: String, Codable, CaseIterable, Identifiable { case turbo = "Turbo", detail = "Detail AI", natural = "Natural AI"; var id: String { rawValue }
  var info: String { switch self {
    case .turbo: return "Fastest. GPU sharpening and resizing, no AI. Good for clean footage and older computers."
    case .detail: return "Rebuilds crisp edges and texture on the Neural Engine. Best for stock and compressed clips."
    case .natural: return "Apple's video super-resolution. Softer and steadier between frames. Needs macOS 26." } } }
enum Quality: String, Codable, CaseIterable, Identifiable { case fast = "Fast", best = "Best"; var id: String { rawValue } }
enum OutSize: String, Codable, CaseIterable, Identifiable { case same = "Original size", hd = "Full HD (1080p)", uhd = "4K", uhd8 = "8K", x2 = "2×", x4 = "4×"; var id: String { rawValue } }
enum Codec: String, Codable, CaseIterable, Identifiable { case hevc = "HEVC (H.265)", hevc10 = "HEVC 10-bit", h264 = "H.264", prores = "ProRes 422 HQ"; var id: String { rawValue }
  var ext: String { self == .prores ? "mov" : "mp4" } }

struct Settings: Codable, Equatable {
  var engine: Engine = .detail, quality: Quality = .fast, size: OutSize = .uhd
  var strength = 0.85, recover = 0.6, denoise = 0.15, clean = 0.0, sharpen = 0.35, dehalo = 0.8
  var clarity = 0.15, contrast = 0.0, vibrance = 0.0, grain = 0.08, stability = 0.5
  var fps = 0.0, slowmo = 1, codec: Codec = .hevc, bitrate = 0.5, cool = false
  /// Instagram upload format, colours held to the source, and per-clip clean-up levels.
  var reel = false, lockColor = false, auto = false
  /// Fills in what the Instagram format decides for itself.
  func resolved(hdr: Bool) -> Settings { guard reel else { return self }; var s = self; s.size = .hd; s.codec = hdr ? .hevc10 : .h264; s.fps = min(s.fps, 60); return s }
  func outSize(_ w: Int, _ h: Int) -> (Int, Int) {
    let short = Double(min(w, h)); var k = 1.0
    switch size { case .same: k = 1; case .hd: k = 1080 / short; case .uhd: k = 2160 / short; case .uhd8: k = 4320 / short; case .x2: k = 2; case .x4: k = 4 }
    k = min(k, (reel ? Reel.maxSide : 8192) / Double(max(w, h)))
    return (Int((Double(w) * k / 2).rounded()) * 2, Int((Double(h) * k / 2).rounded()) * 2)
  }
  func bitsPerSecond(_ w: Int, _ h: Int, _ fps: Double, _ seconds: Double) -> Double {
    if reel { return min(Reel.average, Reel.maxBytes * 8 / max(1, seconds) - Reel.audio) }
    let bpp = 0.05 * pow(5.0, bitrate) * (codec == .h264 ? 1.4 : 1); return codec == .prores ? Double(w * h) * fps * 3.5 : Double(w * h) * pow(fps / 30, 0.7) * 30 * bpp
  }
}
/// Meta's published limits for a Reel upload (Instagram Platform docs, IG User Media, "Reel Specifications", read December 2026).
enum Reel { static let maxSide = 1920.0, peak = 25e6, average = 22e6, maxBytes = 285e6, audio = 256e3, seconds = 3.0...900.0
  static let rates: [(Double, CMTime)] = [(24000 / 1001, CMTime(value: 1001, timescale: 24000)), (24, CMTime(value: 1, timescale: 24)), (25, CMTime(value: 1, timescale: 25)), (30000 / 1001, CMTime(value: 1001, timescale: 30000)), (30, CMTime(value: 1, timescale: 30)), (50, CMTime(value: 1, timescale: 50)), (60000 / 1001, CMTime(value: 1001, timescale: 60000)), (60, CMTime(value: 1, timescale: 60))]
  /// Constant frame rate nearest to the clip's own, inside Instagram's 23 to 60 range.
  static func rate(_ f: Double) -> (Double, CMTime) { f < 23 ? rates[4] : rates.min { abs($0.0 - f) < abs($1.0 - f) }! } }
struct Preset: Identifiable { let name: String, icon: String, note: String; let s: Settings; var id: String { name } }
let presets: [Preset] = [
  Preset(name: "Instagram Reel", icon: "sparkles.rectangle.stack", note: "One click: natural AI detail, original colours, and the format Instagram asks for", s: { var s = Settings(); s.quality = .best; s.size = .hd; s.strength = 0.5; s.recover = 0.8; s.sharpen = 0.35; s.clarity = 0.1; s.grain = 0; s.reel = true; s.lockColor = true; s.auto = true; return s }()),
  Preset(name: "4K Enhance", icon: "4k.tv", note: "Everyday choice for stock clips", s: Settings()),
  Preset(name: "8K Max", icon: "wand.and.stars", note: "Highest detail, slowest", s: { var s = Settings(); s.size = .uhd8; s.quality = .best; return s }()),
  Preset(name: "Fix Old / Noisy", icon: "bandage", note: "Cleans blocks and grain first", s: { var s = Settings(); s.denoise = 0.6; s.clean = 0.5; s.strength = 1; s.recover = 0.15; s.stability = 0.8; return s }()),
  Preset(name: "Natural", icon: "leaf", note: "Gentle, for faces and people", s: { var s = Settings(); s.engine = .natural; s.sharpen = 0.2; s.clarity = 0.05; return s }()),
  Preset(name: "Smooth 60 fps", icon: "figure.run", note: "4K with extra in-between frames", s: { var s = Settings(); s.fps = 60; return s }()),
  Preset(name: "Slow Motion 2×", icon: "tortoise", note: "Half speed, new frames, no sound", s: { var s = Settings(); s.slowmo = 2; return s }()),
  Preset(name: "Turbo 4K", icon: "bolt", note: "Quick sharpen and resize, no AI", s: { var s = Settings(); s.engine = .turbo; s.recover = 0; s.sharpen = 0.6; return s }()),
]

/// GPU image backed by a pixel buffer; storage goes back to its pool when released.
final class Img: @unchecked Sendable { let pb: CVPixelBuffer; let tex: MTLTexture; private let ref: CVMetalTexture
  var w: Int { tex.width }; var h: Int { tex.height }
  init(pb: CVPixelBuffer, tex: MTLTexture, ref: CVMetalTexture) { self.pb = pb; self.tex = tex; self.ref = ref } }

struct ColorP { var kr: Float, kb: Float }
struct OutP { var kr: Float, kb: Float, bits: UInt32, seed: UInt32 }
struct TileP { var x, y, w, h, cx0, cy0, cx1, cy1: Int32 }
struct FinP { var strength, recover, sharpen, clarity, vibrance, contrast, dehalo, grain, stability, radius: Float; var seed, reduced: UInt32 }

final class GPU: @unchecked Sendable {
  let dev: MTLDevice; private var pipes: [String: MTLComputePipelineState] = [:]; private var cache: CVMetalTextureCache!; private var pools: [Int: CVPixelBufferPool] = [:]; private let lock = NSLock()
  static let shared: Result<GPU, Error> = Result { try GPU() }
  init() throws {
    guard let d = MTLCreateSystemDefaultDevice() else { throw AppError("This computer has no Metal GPU.") }; dev = d
    guard let u = Bundle.main.url(forResource: "Shaders", withExtension: "metal") else { throw AppError("Shaders are missing from the app.") }
    let lib = try d.makeLibrary(source: String(contentsOf: u, encoding: .utf8), options: nil)
    for n in lib.functionNames { pipes[n] = try d.makeComputePipelineState(function: lib.makeFunction(name: n)!) }
    CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
  }
  private var keep: [(MTLComputeCommandEncoder, Img)] = []
  func hold(_ e: MTLComputeCommandEncoder, _ i: Img) { lock.lock(); keep.append((e, i)); lock.unlock() }
  private func release(_ e: MTLComputeCommandEncoder) { lock.lock(); keep.removeAll { $0.0 === e }; lock.unlock() }
  func half(_ w: Int, _ h: Int) throws -> Img {
    lock.lock(); let key = w << 16 | h; var pool = pools[key]
    if pool == nil { let a: [String: Any] = [kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h, kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf, kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
      CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMaximumBufferAgeKey as String: 1] as CFDictionary, a as CFDictionary, &pool); pools[key] = pool }
    lock.unlock(); var pb: CVPixelBuffer?; guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == 0, let pb else { throw AppError("Not enough memory for a \(w)×\(h) frame.") }
    return try wrap(pb, .rgba16Float, 0)
  }
  func wrap(_ pb: CVPixelBuffer, _ f: MTLPixelFormat, _ plane: Int) throws -> Img {
    let planar = CVPixelBufferIsPlanar(pb); let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb), h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
    var t: CVMetalTexture?; lock.lock(); defer { lock.unlock() }
    guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue] as CFDictionary, f, w, h, plane, &t) == 0, let t, let m = CVMetalTextureGetTexture(t) else { throw AppError("Could not map a video frame to the GPU.") }
    return Img(pb: pb, tex: m, ref: t)
  }
  func run(_ q: MTLCommandQueue, _ body: (MTLComputeCommandEncoder) throws -> Void) throws {
    guard let cb = q.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { throw AppError("GPU is unavailable.") }
    do { try body(e) } catch { e.endEncoding(); throw error }
    e.endEncoding(); cb.commit(); cb.waitUntilCompleted(); release(e); if let x = cb.error { throw x }
  }
  func go<T>(_ e: MTLComputeCommandEncoder, _ k: String, _ tx: [MTLTexture], _ p: T, _ size: (Int, Int), buf: MTLBuffer? = nil) {
    let s = pipes[k]!; e.setComputePipelineState(s); for (i, t) in tx.enumerated() { e.setTexture(t, index: i) }
    if let buf { e.setBuffer(buf, offset: 0, index: 0) }; var p = p; e.setBytes(&p, length: MemoryLayout<T>.stride, index: buf == nil ? 0 : 1)
    let tw = s.threadExecutionWidth; e.dispatchThreads(MTLSize(width: size.0, height: size.1, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: max(1, min(8, s.maxTotalThreadsPerThreadgroup / tw)), depth: 1))
  }
  func resize(_ e: MTLComputeCommandEncoder, _ i: Img, _ w: Int, _ h: Int) throws -> Img {
    if i.w == w && i.h == h { return i }
    let m = try half(w, i.h), o = try half(w, h); hold(e, m); go(e, "resizeAxis", [i.tex, m.tex], UInt32(0), (w, i.h)); go(e, "resizeAxis", [m.tex, o.tex], UInt32(1), (w, h)); return o
  }
}
/// Unlabelled video follows the usual rule: BT.601 for standard definition, BT.709 above it.
func matrixName(_ pb: CVPixelBuffer) -> String { CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String ?? ((min(CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)) <= 576 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2) as String) }
func matrix(_ pb: CVPixelBuffer) -> ColorP {
  switch matrixName(pb) {
  case let m where m == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String: return ColorP(kr: 0.299, kb: 0.114)
  case let m where m == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String: return ColorP(kr: 0.2627, kb: 0.0593)
  default: return ColorP(kr: 0.2126, kb: 0.0722) }
}

/// Small blocking queue joining the pipeline stages.
final class Channel<T>: @unchecked Sendable { private var a: [T] = []; private let c = NSCondition(); private let cap: Int; private var closed = false
  init(_ n: Int) { cap = n }
  @discardableResult func send(_ x: T) -> Bool { c.lock(); defer { c.unlock() }; while a.count >= cap && !closed { c.wait() }; if closed { return false }; a.append(x); c.broadcast(); return true }
  func next() -> T? { c.lock(); defer { c.unlock() }; while a.isEmpty && !closed { c.wait() }; if a.isEmpty { return nil }; let x = a.removeFirst(); c.broadcast(); return x }
  func close() { c.lock(); closed = true; c.broadcast(); c.unlock() }
  func abort() { c.lock(); closed = true; a.removeAll(); c.broadcast(); c.unlock() }
}
