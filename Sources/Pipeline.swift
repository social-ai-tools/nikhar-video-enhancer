import Foundation
import AVFoundation
import Metal
import VideoToolbox

struct VideoInfo: Equatable { var w = 0, h = 0, fps = 0.0, duration = 0.0, codec = "", bitrate = 0.0, transform = CGAffineTransform.identity, hasAudio = false, hdr = false
  var rotated: Bool { abs(transform.b) == 1 }; var shown: (Int, Int) { rotated ? (h, w) : (w, h) } 
  static func load(_ u: URL) async throws -> VideoInfo {
    let a = AVURLAsset(url: u); guard let t = try await a.loadTracks(withMediaType: .video).first else { throw AppError("\(u.lastPathComponent) has no video in it.") }
    let (s, r, x, f, b) = try await t.load(.naturalSize, .nominalFrameRate, .preferredTransform, .formatDescriptions, .estimatedDataRate); var i = VideoInfo()
    i.w = Int(s.width); i.h = Int(s.height); i.fps = r > 0 ? Double(r) : 30; i.transform = x; i.duration = try await a.load(.duration).seconds; i.bitrate = Double(b); i.hasAudio = try await !a.loadTracks(withMediaType: .audio).isEmpty
    if let d = f.first { let c = CMFormatDescriptionGetMediaSubType(d); i.codec = String(bytes: [24, 16, 8, 0].map { UInt8(c >> $0 & 255) }, encoding: .ascii) ?? ""; let tf = CMFormatDescriptionGetExtension(d, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String; i.hdr = tf == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String || tf == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String }
    guard i.w > 15, i.h > 15 else { throw AppError("This video's size could not be read.") }; return i
  }
}
struct Frame { let pb: CVPixelBuffer; let pts: CMTime; let dup: Bool; let cut: Bool }

/// Decodes, marks repeated frames and scene cuts, and applies temporal noise reduction.
final class Source { let g: GPU, q: MTLCommandQueue, reader: AVAssetReader, out: AVAssetReaderTrackOutput, counter: MTLBuffer; var last: Img?; var dn: Any?; var win: [(Frame, CVPixelBuffer)] = [], idx = 0, eof = false
  init(_ g: GPU, _ asset: AVAsset, _ track: AVAssetTrack, _ i: VideoInfo, _ s: Settings, from: CMTime? = nil) throws {
    self.g = g; q = g.dev.makeCommandQueue()!; counter = g.dev.makeBuffer(length: 16, options: .storageModeShared)!; reader = try AVAssetReader(asset: asset)
    if let from { reader.timeRange = CMTimeRange(start: from, duration: .positiveInfinity) }
    out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelBufferMetalCompatibilityKey as String: true]); out.alwaysCopiesSampleData = false; reader.add(out)
    guard reader.startReading() else { throw reader.error ?? AppError("The video could not be opened.") }
    if #available(macOS 26.0, *), s.denoise > 0.01 { dn = TemporalDenoiser(w: i.w, h: i.h, strength: s.denoise) }
  }
  private func raw() throws -> Frame? {
    while let b = out.copyNextSampleBuffer() { guard let pb = CMSampleBufferGetImageBuffer(b) else { continue }
      let y = try g.wrap(pb, .r16Unorm, 0); var dup = false, cut = last == nil
      if let l = last { let r = counter.contents().bindMemory(to: UInt32.self, capacity: 3); r[0] = 0; r[1] = 0; r[2] = 0; let n = (y.w / 8, y.h / 8)
        try g.run(q) { g.go($0, "diffK", [l.tex, y.tex], UInt32(0), n, buf: counter) }
        let mean = Double(r[0]) * 16 / 65535 / Double(n.0 * n.1); dup = Double(r[1]) / 65535 < 0.003 && Double(r[2]) / 65535 < 0.02; cut = mean > 0.11 }
      if !dup { last = y }
      return Frame(pb: pb, pts: CMSampleBufferGetPresentationTimeStamp(b), dup: dup, cut: cut) }
    if reader.status == .failed { throw reader.error ?? AppError("The video is damaged and could not be read to the end.") }; return nil
  }
  func next() throws -> Frame? {
    guard #available(macOS 26.0, *), let d = dn as? TemporalDenoiser else { return try raw() }
    while !eof && win.count <= idx + d.nextN { if let f = try raw() { win.append((f, try d.prepare(f.pb))) } else { eof = true } }
    guard idx < win.count else { return nil }
    let (f, z) = win[idx]; let e = min(win.count, idx + 1 + d.nextN); var nx = Array(win[(idx + 1)..<max(idx + 1, e)]); if let k = nx.firstIndex(where: { $0.0.cut }) { nx = Array(nx[..<k]) }
    var pv = Array(win[max(0, idx - d.prevN)..<idx]); if f.cut { pv = [] } else if let k = pv.lastIndex(where: { $0.0.cut }) { pv = Array(pv[k...]) }
    var res = f; if !f.dup, !(nx.isEmpty && pv.isEmpty) { res = Frame(pb: try d.run((z, f.pts), prev: pv.reversed().map { ($0.1, $0.0.pts) }.reversed(), next: nx.map { ($0.1, $0.0.pts) }, cut: f.cut), pts: f.pts, dup: false, cut: f.cut) }
    idx += 1; while idx > d.prevN { win.removeFirst(); idx -= 1 }; return res
  }
  func stop() { reader.cancelReading() }
}
struct Mid { let f: Frame; let src: Img?, work: Img?, ai: Img? }

/// Turns one decoded frame into one finished RGB frame. `prep`+`infer` and `finish` may run on different threads.
final class Enhancer { let g: GPU, s: Settings, ow: Int, oh: Int, ww: Int, wh: Int, up: Upscaler?, qa: MTLCommandQueue, qf: MTLCommandQueue; private var prevOut: Img?, prevSrc: Img?, n: UInt32 = 0
  init(_ g: GPU, _ i: VideoInfo, _ s: Settings) throws { self.g = g; self.s = s; (ow, oh) = s.outSize(i.w, i.h); qa = g.dev.makeCommandQueue()!; qf = g.dev.makeCommandQueue()!
    // Working size: the networks always enlarge 4x, so feed them only the pixels the output needs.
    var k = 1.0; let need = Double(ow) / Double(i.w)
    if s.quality == .fast { k = min(1, max(need / 4, 540 / Double(min(i.w, i.h)))) } else { k = min(1, 1080 / Double(min(i.w, i.h))) }
    if s.engine == .natural { k = min(k, 1920 / Double(max(i.w, i.h)), 1080 / Double(min(i.w, i.h))) } else { k = min(k, 2048 / Double(max(i.w, i.h))) }
    if s.engine == .turbo { k = 1 }
    ww = Int((Double(i.w) * k / 2).rounded()) * 2; wh = Int((Double(i.h) * k / 2).rounded()) * 2
    switch s.engine { case .turbo: up = nil; case .detail: up = try DetailUpscaler(g, w: ww, h: wh)
    case .natural: if #available(macOS 26.0, *) { up = try NaturalUpscaler(g, w: ww, h: wh) } else { throw AppError("Natural AI needs macOS 26 or newer. Use Detail AI.") } } }
  func toRGB(_ f: Frame) throws -> Img { let y = try g.wrap(f.pb, .r16Unorm, 0), c = try g.wrap(f.pb, .rg16Unorm, 1), o = try g.half(y.w, y.h)
    try g.run(qa) { g.go($0, "yuv2rgb", [y.tex, c.tex, o.tex], matrix(f.pb), (o.w, o.h)) }; return o }
  func infer(_ f: Frame) throws -> Mid { if f.dup { return Mid(f: f, src: nil, work: nil, ai: nil) }
    var src = try toRGB(f); var work = src; let raw = src
    try withExtendedLifetime(raw) { try g.run(qa) { e in if s.clean > 0.01 { let o = try g.half(src.w, src.h); g.go(e, "clean", [src.tex, o.tex], Float(s.clean), (o.w, o.h)); src = o }; work = try g.resize(e, src, ww, wh) } }
    return Mid(f: f, src: src, work: work, ai: try up?.run(work, cut: f.cut, pts: f.pts) ?? src) }
  func finish(_ m: Mid) throws -> Img { guard let src = m.src, let work = m.work, let ai0 = m.ai else { if let p = prevOut { return p }; throw AppError("Missing first frame.") }
    let o = try g.half(ow, oh); n &+= 1; let first = prevOut == nil || m.f.cut; let rad = Float(max(1, Double(min(ow, oh)) / 1080)) * (s.engine == .turbo ? 1.0 : 0.8)
    var p = FinP(strength: Float(s.engine == .turbo ? 1 : s.strength), recover: Float(s.engine == .turbo ? 0 : s.recover), sharpen: Float(s.sharpen), clarity: Float(s.clarity), vibrance: Float(s.vibrance), contrast: Float(s.contrast), dehalo: Float(s.dehalo), grain: Float(s.grain), stability: first ? 0 : Float(s.stability), radius: rad, seed: n, reduced: ww < src.w ? 1 : 0)
    var res = o, kept = o; var ai = ai0
    try g.run(qf) { e in ai = try g.resize(e, ai0, ow, oh); g.go(e, "finish", [ai.tex, src.tex, work.tex, (prevOut ?? src).tex, (prevSrc ?? src).tex, o.tex], p, (ow, oh))
      if s.lockColor { let lw = max(2, ow / 16), lh = max(2, oh / 16), a = try g.resize(e, src, lw, lh), b = try g.resize(e, o, lw, lh), t = try g.half(ow, oh); g.go(e, "lockK", [o.tex, a.tex, b.tex, t.tex], UInt32(0), (ow, oh)); g.hold(e, a); g.hold(e, b); res = t; kept = t }
      if s.grain > 0.001 { let t = try g.half(ow, oh); p.radius = Float(max(1, Double(min(ow, oh)) / 1440)); g.go(e, "grainK", [res.tex, t.tex], p, (ow, oh)); res = t } }
    prevOut = kept; prevSrc = src; return res }
}

final class Job: ObservableObject, Identifiable, @unchecked Sendable { enum State: Equatable { case waiting, running, done, failed(String), cancelled }
  let id = UUID(), url: URL, info: VideoInfo; var settings: Settings; let out: URL
  @Published var state = State.waiting; @Published var progress = 0.0; @Published var fps = 0.0; @Published var eta = 0.0; @Published var took = 0.0
  private let lock = NSLock(); private var _stop = false; var stopped: Bool { lock.lock(); defer { lock.unlock() }; return _stop }
  func cancel() { lock.lock(); _stop = true; lock.unlock() }
  init(_ u: URL, _ i: VideoInfo, _ s: Settings, folder: URL?) { let s = s.resolved(hdr: i.hdr); url = u; info = i; settings = s; let (w, h) = s.outSize(i.w, i.h); let k = [2160: "4K", 4320: "8K", 1080: "1080p"][min(w, h)] ?? "\(w)x\(h)"
    let dir = folder ?? u.deletingLastPathComponent(), base = u.deletingPathExtension().lastPathComponent + "_Nikhar_" + (s.reel ? "Instagram" : k); var o = dir.appendingPathComponent(base + "." + s.codec.ext), n = 2
    while FileManager.default.fileExists(atPath: o.path) { o = dir.appendingPathComponent("\(base)_\(n).\(s.codec.ext)"); n += 1 }; out = o }
  var outFPS: Double { settings.fps > 0 ? settings.fps : info.fps }
  var expectedBytes: Double { let (w, h) = settings.outSize(info.w, info.h); return settings.bitsPerSecond(w, h, outFPS, info.duration * Double(settings.slowmo)) * info.duration * Double(settings.slowmo) / 8 }
}
private final class ErrBox: @unchecked Sendable { private let l = NSLock(); private var e: Error?; func set(_ x: Error) { l.lock(); if e == nil { e = x }; l.unlock() }; var get: Error? { l.lock(); defer { l.unlock() }; return e } }

func export(_ job: Job, _ report: @escaping (Double, Double, Double) -> Void) async throws {
  let g = try GPU.shared.get(), i = job.info, s = try await tuned(job.url, i, job.settings), (ow, oh) = s.outSize(i.w, i.h), slow = max(1, s.slowmo)
  if let f = try? job.out.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, f > 0, Double(f) < job.expectedBytes * 1.2 + 3e8 {
    throw AppError(String(format: "Not enough disk space: this export needs about %.1f GB and %.1f GB is free. Choose a smaller size or another folder.", job.expectedBytes / 1e9, Double(f) / 1e9)) }
  if s.codec == .h264 && (max(ow, oh) > 4096 || min(ow, oh) > 2304) { throw AppError("H.264 stops at 4K. Choose HEVC for larger sizes.") }
  let asset = AVURLAsset(url: job.url); guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw AppError("No video track.") }; let at = slow == 1 ? try await asset.loadTracks(withMediaType: .audio).first : nil
  let afmt = try await at?.load(.formatDescriptions).first
  let interp = s.fps > 0 && abs(s.fps - i.fps) > 0.5 || slow > 1; var frc: Any?
  if interp { if #available(macOS 26.0, *) { frc = try Interpolator(g, w: ow, h: oh) } else { throw AppError("Smooth motion and slow motion need macOS 26 or newer.") } }
  let tdir = job.out.deletingLastPathComponent().appendingPathComponent(".nikhar-\(job.id.uuidString)"); try FileManager.default.createDirectory(at: tdir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: tdir) }
  let tmp = tdir.appendingPathComponent("out.\(s.codec.ext)")
  let wr = try AVAssetWriter(outputURL: tmp, fileType: s.codec == .prores ? .mov : .mp4); wr.shouldOptimizeForNetworkUse = true
  var ok = false; defer { if !ok { if wr.status == .writing { wr.cancelWriting() } } }
  let ten = i.hdr || s.codec == .hevc10 || s.codec == .prores, cfr = s.reel ? Reel.rate(job.outFPS) : nil, fpsOut = cfr?.0 ?? job.outFPS, bps = s.bitsPerSecond(ow, oh, fpsOut, i.duration * Double(slow))
  // Instagram files get their rotation applied to the picture instead of stored as a flag.
  let turn = !s.reel ? 0 : i.transform.b == 1 ? 1 : i.transform.a == -1 && i.transform.d == -1 ? 2 : i.transform.b == -1 ? 3 : 0, (fw, fh) = turn & 1 == 1 ? (oh, ow) : (ow, oh)
  var vs: [String: Any] = [AVVideoWidthKey: fw, AVVideoHeightKey: fh, AVVideoCodecKey: s.codec == .prores ? AVVideoCodecType.proRes422HQ : s.codec == .h264 ? .h264 : .hevc]
  if s.codec != .prores { var c: [String: Any] = [AVVideoAverageBitRateKey: bps, AVVideoExpectedSourceFrameRateKey: fpsOut, AVVideoMaxKeyFrameIntervalDurationKey: 2]; c[AVVideoProfileLevelKey] = s.codec == .h264 ? AVVideoProfileLevelH264HighAutoLevel : (ten ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : kVTProfileLevel_HEVC_Main_AutoLevel as String)
    if s.reel { c[AVVideoAllowFrameReorderingKey] = false; c[kVTCompressionPropertyKey_DataRateLimits as String] = [Int(max(bps, min(Reel.peak, bps * 1.25)) / 8), 1]; if s.codec != .h264 { c[kVTCompressionPropertyKey_AllowOpenGOP as String] = false } }
    vs[AVVideoCompressionPropertiesKey] = c }
  let src = try Source(g, asset, vt, i, s), enh = try Enhancer(g, i, s)
  let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vs); vi.expectsMediaDataInRealTime = false; vi.transform = turn == 0 ? i.transform : .identity; if let cfr { vi.mediaTimeScale = cfr.1.timescale < 1000 ? cfr.1.timescale * 1000 : cfr.1.timescale }
  let pf = ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
  let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: pf, kCVPixelBufferWidthKey as String: fw, kCVPixelBufferHeightKey as String: fh, kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]); wr.add(vi)
  var ar: AVAssetReader?, ao: AVAssetReaderTrackOutput?, ai: AVAssetWriterInput?
  // The AAC encoder adds 2112 samples of lead-in. Skipping as much sound keeps it in step once the edit list is gone.
  let lead = CMTime(value: 2112, timescale: 48000); var plain = s.reel; if s.reel, let at { plain = abs(try await at.load(.timeRange).start.seconds) < 0.002 }
  if let at { let r = try AVAssetReader(asset: asset); if s.reel && plain { r.timeRange = CMTimeRange(start: lead, duration: .positiveInfinity) }; let sub = afmt.map { CMFormatDescriptionGetMediaSubType($0) }; let copy = !s.reel && sub == kAudioFormatMPEG4AAC || s.codec == .prores && sub == kAudioFormatLinearPCM
    let o = AVAssetReaderTrackOutput(track: at, outputSettings: copy ? nil : s.reel ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2] : [AVFormatIDKey: kAudioFormatLinearPCM]); r.add(o)
    let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: copy ? nil : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48000, AVEncoderBitRateKey: 256000], sourceFormatHint: copy ? afmt : nil); inp.expectsMediaDataInRealTime = false
    if wr.canAdd(inp) { wr.add(inp); ar = r; ao = o; ai = inp } }
  guard wr.startWriting() else { throw wr.error ?? AppError("The output file could not be created.") }; wr.startSession(atSourceTime: .zero)
  let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Video export"); defer { ProcessInfo.processInfo.endActivity(activity) }
  let c1 = Channel<Frame>(3), c2 = Channel<Mid>(max(ow, oh) > 5000 ? 1 : 2), err = ErrBox(), group = DispatchGroup()
  func stage(_ name: String, _ body: @escaping () throws -> Void) { group.enter(); let t = Thread { do { try body() } catch { err.set(error); c1.abort(); c2.abort() }; group.leave() }; t.name = name; t.qualityOfService = s.cool ? .utility : .userInitiated; t.start() }
  if let ar, let ao, let ai { stage("audio") { ar.startReading(); while !job.stopped && err.get == nil { if !ai.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005); continue }; guard let b = ao.copyNextSampleBuffer() else { break }; if !ai.append(b) { break } }; ai.markAsFinished() } }
  stage("decode") { while !job.stopped, let f = try autoreleasepool(invoking: { try src.next() }) { if !c1.send(f) { break } }; c1.close(); src.stop() }
  stage("ai") { while !job.stopped, let f = c1.next() { let t = Date(); let m = try autoreleasepool { try enh.infer(f) }; if !c2.send(m) { break }
      let hot = ProcessInfo.processInfo.thermalState; let rest = hot == .critical ? 2.0 : hot == .serious ? 0.6 : s.cool ? 0.5 : 0; if rest > 0 { Thread.sleep(forTimeInterval: min(3, -t.timeIntervalSinceNow * rest)) } }; if job.stopped { c1.abort() }; c2.close() }
  let col = Box<(ColorP, [String: Any])>()
  stage("encode") { let q = g.dev.makeCommandQueue()!, start = Date(); var count = 0, seed: UInt32 = 0, lastPTS = CMTime.negativeInfinity, prev: (Img, CMTime)?, k = 0, dups = 0; let total = max(1, i.duration * i.fps)
    func write(_ m: Img, _ t: CMTime) throws { if t <= lastPTS { return }; lastPTS = t; seed &+= 1; var m = m; if turn > 0 { let r = try g.half(fw, fh); try g.run(q) { g.go($0, "turnK", [m.tex, r.tex], UInt32(turn), (fw, fh)) }; m = r }; var pb: CVPixelBuffer?; guard let pool = ad.pixelBufferPool else { throw wr.error ?? AppError("The encoder stopped.") }; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb); guard let pb else { throw AppError("Out of memory.") }
      let y = try g.wrap(pb, ten ? .r16Unorm : .r8Unorm, 0), c = try g.wrap(pb, ten ? .rg16Unorm : .rg8Unorm, 1), (mx, att) = col.v!; let p = OutP(kr: mx.kr, kb: mx.kb, bits: ten ? 10 : 8, seed: seed)
      try g.run(q) { g.go($0, "rgb2y", [m.tex, y.tex], p, (y.w, y.h)); g.go($0, "rgb2c", [m.tex, c.tex], p, (c.w, c.h)) }; for (a, b) in att { CVBufferSetAttachment(pb, a as CFString, b as CFTypeRef, .shouldPropagate) }
      while !vi.isReadyForMoreMediaData { if job.stopped || wr.status != .writing { if wr.status == .failed { throw wr.error ?? AppError("Encoding failed.") }; return }; Thread.sleep(forTimeInterval: 0.002) }
      if !ad.append(pb, withPresentationTime: t) { throw wr.error ?? AppError("Encoding failed.") } }
    let tick = cfr?.1 ?? CMTimeMakeWithSeconds(1 / fpsOut, preferredTimescale: 90000), srcDur = 1 / i.fps * Double(slow)
    while !job.stopped, let m = c2.next() { try autoreleasepool {
      if col.v == nil { var a: [String: Any] = [:]; for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] { a[key as String] = CVBufferCopyAttachment(m.f.pb, key, nil) ?? (key == kCVImageBufferYCbCrMatrixKey ? matrixName(m.f.pb) as CFString : key == kCVImageBufferColorPrimariesKey ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferTransferFunction_ITU_R_709_2) }; col.v = (matrix(m.f.pb), a)
        if s.reel && !i.hdr { a[kCVImageBufferYCbCrMatrixKey as String] = kCVImageBufferYCbCrMatrix_ITU_R_709_2; col.v = (ColorP(kr: 0.2126, kb: 0.0722), a) } }
      let img = try enh.finish(m), t = slow == 1 ? m.f.pts : CMTimeMultiply(m.f.pts, multiplier: Int32(slow))
      if #available(macOS 26.0, *), let frc = frc as? Interpolator {
        dups = m.f.dup ? dups + 1 : 0
        if m.f.dup && dups < 2 { /* single repeats (30 fps inside 60 fps) are replaced by real in-between frames */ }
        else if let (pi, pt) = prev { var ts: [(CMTime, Float)] = []; let span = CMTimeSubtract(t, pt).seconds
          while true { let kt = CMTimeMultiply(tick, multiplier: Int32(k)); if kt >= t { break }; ts.append((kt, Float(max(0, CMTimeSubtract(kt, pt).seconds) / span))); k += 1 }
          let hold = m.f.cut || m.f.dup || span > srcDur * 4.5; let mids = hold ? [] : ts.filter { $0.1 > 0.04 && $0.1 < 0.96 }
          let made = mids.isEmpty ? [] : try frc.run(pi, pt, img, t, mids.map { $0.1 }); var mi = 0
          for (kt, ph) in ts { if !hold && ph > 0.04 && ph < 0.96 { try write(made[mi], kt); mi += 1 } else { try write(!hold && ph >= 0.96 ? img : pi, kt) } }
          prev = (img, t) } else { prev = (img, t); k = max(0, Int((t.seconds * fpsOut).rounded(.up))) }
      } else if cfr != nil { // even frame spacing: each slot takes the nearest source frame
        while let (pi, _) = prev { let kt = CMTimeMultiply(tick, multiplier: Int32(k)); if kt.seconds > t.seconds - 0.5 / fpsOut + 1e-4 { break }; try write(pi, kt); k += 1 }; prev = (img, t)
      } else { try write(img, t) } }
      count += 1; if count % 2 == 0 { let el = -start.timeIntervalSinceNow, f = Double(count) / el; report(min(1, Double(count) / total), f, max(0, total - Double(count)) / f) } }
    if interp || cfr != nil, let (pi, pt) = prev, !job.stopped { let end = CMTimeAdd(pt, CMTimeMakeWithSeconds(srcDur, preferredTimescale: 90000)); while true { let kt = CMTimeMultiply(tick, multiplier: Int32(k)); if CMTimeSubtract(end, kt).seconds < (interp ? 0.001 : 0.5 / fpsOut) { break }; try write(pi, kt); k += 1 } }
    vi.markAsFinished(); if job.stopped { c2.abort() } }
  await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }
  if let e = err.get { throw e }; if job.stopped { throw CancellationError() }
  await wr.finishWriting(); guard wr.status == .completed else { throw wr.error ?? AppError("The file could not be finished.") }
  if plain { try dropEditLists(tmp) }
  try FileManager.default.moveItem(at: tmp, to: job.out); ok = true
}
/// Instagram asks for files without edit lists. Renames each `edts` box to `free`, which players skip; nothing else in the file moves.
func dropEditLists(_ u: URL) throws { let f = try FileHandle(forUpdating: u); defer { try? f.close() }; let end = try f.seekToEnd()
  func scan(_ a: UInt64, _ b: UInt64) throws { var p = a
    while p + 8 <= b { try f.seek(toOffset: p); guard let d = try f.read(upToCount: 16), d.count >= 8 else { return }; let x = [UInt8](d); var n = x[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }, head: UInt64 = 8
      if n == 1, x.count == 16 { n = x[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }; head = 16 }; if n == 0 { n = b - p }; guard n >= head, p + n <= b else { return }
      switch String(decoding: x[4..<8], as: UTF8.self) { case "moov", "trak": try scan(p + head, p + n); case "edts": try f.seek(toOffset: p + 4); try f.write(contentsOf: Data("free".utf8)); default: break }; p += n } }
  try scan(0, end) }
/// Clean-up levels measured once per clip.
private let tunedLock = NSLock(); private var tunedCache: [URL: Settings] = [:]
func tuned(_ u: URL, _ i: VideoInfo, _ s: Settings) async throws -> Settings { guard s.auto else { return s }
  var m = tunedLock.withLock { tunedCache[u] }; if m == nil { let r = try await analyse(u, i, base: s); tunedLock.withLock { tunedCache[u] = r }; m = r }
  var o = s; o.denoise = m!.denoise; o.clean = m!.clean; o.recover = min(s.recover, m!.recover); return o }
final class Box<T>: @unchecked Sendable { var v: T? }

/// One enhanced frame plus the original, for the on-screen comparison.
func previewPair(_ u: URL, _ i: VideoInfo, _ s: Settings, at t: Double) async throws -> (CGImage, CGImage) {
  let g = try GPU.shared.get(); let asset = AVURLAsset(url: u); guard let v = try await asset.loadTracks(withMediaType: .video).first else { throw AppError("No video track.") }
  var s = try await tuned(u, i, s.resolved(hdr: i.hdr)); s.stability = 0; let src = try Source(g, asset, v, i, s, from: CMTime(seconds: max(0, min(t, i.duration - 2 / i.fps)), preferredTimescale: 90000)); defer { src.stop() }
  var p = s; p.denoise = 0; let raw = try Source(g, asset, v, i, p, from: src.reader.timeRange.start); defer { raw.stop() }
  let e = try Enhancer(g, i, s); guard let r = try raw.next(), let f = try src.next() else { throw AppError("No frame at this time.") }
  let a = try e.toRGB(r), b = try e.finish(try e.infer(f)); return (try cg(a, i, r.pb), try cg(b, i, r.pb))
}
import CoreImage
private let ci = CIContext(options: [.cacheIntermediates: false])
func cg(_ m: Img, _ i: VideoInfo, _ like: CVPixelBuffer) throws -> CGImage {
  let hdr = CVBufferCopyAttachment(like, kCVImageBufferTransferFunctionKey, nil) as? String
  let cs = CGColorSpace(name: hdr == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String ? CGColorSpace.itur_2100_HLG : hdr == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_709)!
  var im = CIImage(cvPixelBuffer: m.pb, options: [.colorSpace: cs])
  if i.transform.b == 1 { im = im.oriented(.right) } else if i.transform.b == -1 { im = im.oriented(.left) } else if i.transform.a == -1 { im = im.oriented(.down) }
  guard let c = ci.createCGImage(im, from: im.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!) else { throw AppError("Preview could not be drawn.") }; return c
}

/// Picks slider values from measured noise, blur and compression.
func analyse(_ u: URL, _ i: VideoInfo, base: Settings) async throws -> Settings {
  let g = try GPU.shared.get(); let asset = AVURLAsset(url: u); guard let v = try await asset.loadTracks(withMediaType: .video).first else { return base }
  var off = base; off.denoise = 0; var noise: [Double] = [], sharp: [Double] = []
  for k in [0.15, 0.5, 0.8] { let src = try Source(g, asset, v, i, off, from: CMTime(seconds: i.duration * k, preferredTimescale: 90000)); defer { src.stop() }; guard let pb = try src.next()?.pb else { continue }
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }; let st = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2, p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
    var ns: [Double] = [], gs: [Double] = []
    for by in stride(from: 16, to: i.h - 32, by: 32) { for bx in stride(from: 16, to: i.w - 32, by: 32) { var n = 0.0, gr = 0.0
      for y in by..<by + 16 { for x in bx..<bx + 16 { func a(_ dx: Int, _ dy: Int) -> Double { Double(p[(y + dy) * st + x + dx]) / 65535 }
        n += abs(a(-1, -1) + a(1, -1) + a(-1, 1) + a(1, 1) - 2 * (a(0, -1) + a(0, 1) + a(-1, 0) + a(1, 0)) + 4 * a(0, 0)); let g1 = abs(a(1, 0) - a(-1, 0)), g2 = abs(a(4, 0) - a(-4, 0)); gr += g2 > 0.03 ? g1 / g2 : 0 } }
      ns.append(n / 256 * 0.2089); gs.append(gr / 256) } }
    ns.sort(); gs.sort(); if !ns.isEmpty { noise.append(ns[ns.count / 4]); sharp.append(gs[gs.count * 9 / 10]) } }
  guard !noise.isEmpty else { return base }
  let n = noise.reduce(0, +) / Double(noise.count), sh = sharp.reduce(0, +) / Double(sharp.count), bpp = i.bitrate / (Double(i.w * i.h) * i.fps); var s = base; func c(_ x: Double, _ a: Double, _ b: Double) -> Double { (min(b, max(a, x)) * 20).rounded() / 20 }
  s.denoise = c((n - 0.0015) * 70, 0, 0.8); s.clean = c((0.05 - bpp) * 10, 0, 0.5); s.sharpen = c(0.6 - sh, 0.2, 0.55); s.recover = c(0.7 - s.denoise - s.clean * 0.6, 0.1, 0.7); return s
}
