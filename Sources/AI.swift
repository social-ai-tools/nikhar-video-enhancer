import Foundation
import CoreML
import Metal
import VideoToolbox
import CoreMedia

protocol Upscaler: AnyObject { func run(_ i: Img, cut: Bool, pts: CMTime) throws -> Img }

/// Real-ESRGAN compact network on the Neural Engine, in overlapping tiles. Always 4x.
final class DetailUpscaler: Upscaler {
  struct Tile { let x, y, cx0, cy0, cx1, cy1: Int }
  private static let shapes = [(576, 992), (992, 576), (384, 672), (672, 384)] // h, w
  private static var cache: [String: MLModel] = [:]; private static let lock = NSLock()
  let g: GPU, q: MTLCommandQueue, model: MLModel, th: Int, tw: Int, tiles: [Tile], inB: MTLBuffer, outB: MTLBuffer, x: MLFeatureProvider, opt = MLPredictionOptions()
  static func plan(_ n: Int, _ t: Int) -> [(Int, Int, Int)] { // origin, valid start, valid end
    if n <= t { return [(-(t - n) / 2, 0, n)] }
    let ov = 32, c = Int((Double(n - ov) / Double(t - ov)).rounded(.up)); let o = (0..<c).map { $0 * (n - t) / (c - 1) }
    return (0..<c).map { i in (o[i], i == 0 ? 0 : (o[i - 1] + t + o[i]) / 2, i == c - 1 ? n : (o[i] + t + o[i + 1]) / 2) }
  }
  init(_ g: GPU, w: Int, h: Int) throws {
    self.g = g; q = g.dev.makeCommandQueue()!
    func cost(_ s: (Int, Int)) -> Int { Self.plan(h, s.0).count * Self.plan(w, s.1).count * s.0 * s.1 }
    let s = Self.shapes.min { cost($0) < cost($1) }!; th = s.0; tw = s.1
    var t: [Tile] = []; for a in Self.plan(h, s.0) { for b in Self.plan(w, s.1) { t.append(Tile(x: b.0, y: a.0, cx0: b.1, cy0: a.1, cx1: b.2, cy1: a.2)) } }; tiles = t
    let name = "detail_\(th)x\(tw)"; Self.lock.lock(); defer { Self.lock.unlock() }
    if let m = Self.cache[name] { model = m } else {
      guard let u = Bundle.main.url(forResource: name, withExtension: "mlmodelc") else { throw AppError("AI model \(name) is missing from the app.") }
      let c = MLModelConfiguration(); c.computeUnits = ProcessInfo.processInfo.environment["NIKHAR_GPU"] != nil ? .cpuAndGPU : (Self.hasANE ? .cpuAndNeuralEngine : .all); model = try MLModel(contentsOf: u, configuration: c); Self.cache[name] = model }
    let n = th * tw * 2; inB = g.dev.makeBuffer(length: n * 3, options: .storageModeShared)!; outB = g.dev.makeBuffer(length: n * 48, options: .storageModeShared)!
    let (th, tw) = (th, tw); func arr(_ b: MTLBuffer, _ c: Int) throws -> MLMultiArray { try MLMultiArray(dataPointer: b.contents(), shape: [1, c, th, tw] as [NSNumber], dataType: .float16, strides: [c * th * tw, th * tw, tw, 1] as [NSNumber]) }
    x = try MLDictionaryFeatureProvider(dictionary: ["x": try arr(inB, 3)]); opt.outputBackings = ["res": try arr(outB, 48)]
  }
  static var hasANE: Bool { MLComputeDevice.allComputeDevices.contains { if case .neuralEngine = $0 { return true }; return false } }
  func run(_ i: Img, cut: Bool, pts: CMTime) throws -> Img {
    let o = try g.half(i.w * 4, i.h * 4)
    for t in tiles { try autoreleasepool {
      let p = TileP(x: Int32(t.x), y: Int32(t.y), w: Int32(tw), h: Int32(th), cx0: Int32(t.cx0), cy0: Int32(t.cy0), cx1: Int32(t.cx1), cy1: Int32(t.cy1))
      try g.run(q) { g.go($0, "toTile", [i.tex], p, (tw, th), buf: inB) }
      _ = try model.prediction(from: x, options: opt)
      try g.run(q) { g.go($0, "fromTile", [i.tex, o.tex], p, (t.cx1 - t.cx0, t.cy1 - t.cy0), buf: outB) } } }
    return o
  }
}

/// Apple's temporal super-resolution model. Always 4x, landscape input up to 1920x1080, so portrait video is transposed.
@available(macOS 26.0, *) final class NaturalUpscaler: Upscaler {
  let g: GPU, q: MTLCommandQueue, p = VTFrameProcessor(), flip: Bool; var prev: VTFrameProcessorFrame?, prevO: VTFrameProcessorFrame?, keep: [Img] = []
  static func config(_ w: Int, _ h: Int) throws -> VTSuperResolutionScalerConfiguration {
    guard VTSuperResolutionScalerConfiguration.isSupported, let c = VTSuperResolutionScalerConfiguration(frameWidth: max(w, h), frameHeight: min(w, h), scaleFactor: 4, inputType: .video, usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1) else { throw AppError("Natural AI does not support this Mac or video size. Use Detail AI.") }; return c }
  init(_ g: GPU, w: Int, h: Int) throws { self.g = g; q = g.dev.makeCommandQueue()!; flip = h > w; let c = try Self.config(w, h)
    if c.configurationModelStatus != .ready { let s = DispatchSemaphore(value: 0); var err: Error?
      for _ in 0..<3 { c.downloadConfigurationModel { err = $0; s.signal() }; s.wait(); if err == nil { break }; Thread.sleep(forTimeInterval: 2) }
      if err != nil { throw AppError("Apple's model (about 120 MB) could not be downloaded. Check the internet connection, or use Detail AI.") } }
    try p.startSession(configuration: c) }
  func turn(_ i: Img) throws -> Img { let o = try g.half(i.h, i.w); try g.run(q) { g.go($0, "transposeK", [i.tex, o.tex], UInt32(0), (o.w, o.h)) }; return o }
  func run(_ i: Img, cut: Bool, pts: CMTime) throws -> Img {
    let a = flip ? try turn(i) : i, o = try g.half(a.w * 4, a.h * 4)
    let f = VTFrameProcessorFrame(buffer: a.pb, presentationTimeStamp: pts)!, d = VTFrameProcessorFrame(buffer: o.pb, presentationTimeStamp: pts)!
    if cut { prev = nil; prevO = nil }
    guard let r = VTSuperResolutionScalerParameters(sourceFrame: f, previousFrame: prev, previousOutputFrame: prevO, opticalFlow: nil, submissionMode: prev == nil ? .random : .sequential, destinationFrame: d) else { throw AppError("Natural AI rejected a frame.") }
    try p.finishProcessing(r); prev = f; prevO = d; keep = [a, o]; return flip ? try turn(o) : o
  }
  deinit { p.endSession() }
}

/// Swift only exposes the asynchronous call, so wait here until the output frame is really filled.
@available(macOS 26.0, *) extension VTFrameProcessor { func finishProcessing(_ r: any VTFrameProcessorParameters) throws { let s = DispatchSemaphore(value: 0); var e: Error?; process(parameters: r) { _, x in e = x; s.signal() }; if s.wait(timeout: .now() + 120) == .timedOut { throw AppError("The system video AI stopped responding.") }; if let e { throw e } } }

/// Motion-aware noise reduction across neighbouring frames.
@available(macOS 26.0, *) final class TemporalDenoiser {
  let p = VTFrameProcessor(), prevN: Int, nextN: Int, s: Float; private var x: VTPixelTransferSession!, inPool: CVPixelBufferPool!, outPool: CVPixelBufferPool!, plain: CVPixelBufferPool!; private let fmt = kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange
  init?(w: Int, h: Int, strength: Double) {
    guard VTTemporalNoiseFilterConfiguration.isSupported, let c = VTTemporalNoiseFilterConfiguration(frameWidth: w, frameHeight: h, sourcePixelFormat: fmt) else { return nil }
    prevN = min(2, c.previousFrameCount ?? 1); nextN = min(1, c.nextFrameCount ?? 0); s = Float(strength); VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &x)
    func pool(_ a: [String: Any], _ f: OSType) -> CVPixelBufferPool? { var a = a, q: CVPixelBufferPool?; a[kCVPixelBufferWidthKey as String] = w; a[kCVPixelBufferHeightKey as String] = h; a[kCVPixelBufferPixelFormatTypeKey as String] = f; if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }; CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &q); return q }
    guard let a = pool(c.sourcePixelBufferAttributes as [String: Any], fmt), let b = pool(c.destinationPixelBufferAttributes as [String: Any], fmt), let d = pool([kCVPixelBufferMetalCompatibilityKey as String: true], kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), (try? p.startSession(configuration: c)) != nil else { return nil }
    inPool = a; outPool = b; plain = d
  }
  private func move(_ a: CVPixelBuffer, _ pool: CVPixelBufferPool) throws -> CVPixelBuffer { var b: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b); guard let b, VTPixelTransferSessionTransferImage(x, from: a, to: b) == 0 else { throw AppError("Noise reduction could not read a frame.") }; return b }
  func prepare(_ pb: CVPixelBuffer) throws -> CVPixelBuffer { try move(pb, inPool) }
  func run(_ cur: (CVPixelBuffer, CMTime), prev: [(CVPixelBuffer, CMTime)], next: [(CVPixelBuffer, CMTime)], cut: Bool) throws -> CVPixelBuffer {
    func f(_ a: (CVPixelBuffer, CMTime)) -> VTFrameProcessorFrame { VTFrameProcessorFrame(buffer: a.0, presentationTimeStamp: a.1)! }
    var o: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, outPool, &o); guard let o else { throw AppError("Out of memory in noise reduction.") }
    guard let r = VTTemporalNoiseFilterParameters(sourceFrame: f(cur), nextFrames: next.map(f), previousFrames: prev.map(f), destinationFrame: f((o, cur.1)), filterStrength: s, hasDiscontinuity: cut) else { throw AppError("Noise reduction rejected a frame.") }
    try p.finishProcessing(r); let out = try move(o, plain); CVBufferPropagateAttachments(cur.0, out); return out
  }
  deinit { p.endSession() }
}

/// Motion-compensated in-between frames.
@available(macOS 26.0, *) final class Interpolator {
  let g: GPU, p = VTFrameProcessor(); let w: Int, h: Int
  init(_ g: GPU, w: Int, h: Int) throws { self.g = g; self.w = w; self.h = h
    guard VTFrameRateConversionConfiguration.isSupported, let c = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1) else { throw AppError("Extra frames cannot be created at \(w)×\(h). Choose a smaller output size.") }
    try p.startSession(configuration: c) }
  func run(_ a: Img, _ at: CMTime, _ b: Img, _ bt: CMTime, _ ph: [Float]) throws -> [Img] {
    let o = try ph.map { _ in try g.half(w, h) }; let span = CMTimeSubtract(bt, at)
    let d = zip(o, ph).map { VTFrameProcessorFrame(buffer: $0.pb, presentationTimeStamp: CMTimeAdd(at, CMTimeMultiplyByFloat64(span, multiplier: Float64($1))))! }
    guard let r = VTFrameRateConversionParameters(sourceFrame: VTFrameProcessorFrame(buffer: a.pb, presentationTimeStamp: at)!, nextFrame: VTFrameProcessorFrame(buffer: b.pb, presentationTimeStamp: bt)!, opticalFlow: nil, interpolationPhase: ph, submissionMode: .random, destinationFrames: d) else { throw AppError("Frame interpolation rejected a frame.") }
    try p.finishProcessing(r); return o
  }
  deinit { p.endSession() }
}
