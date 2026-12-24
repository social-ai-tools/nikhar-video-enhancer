import Foundation
import SwiftUI
import ImageIO

// `Nikhar --cli in.mp4 [--preset "4K Enhance"] [--engine turbo|detail|natural] [--size 4K] [--fps 60] [--slow 2] [--best] [--out folder] [--auto] [--preview seconds]`
let argv = CommandLine.arguments
if argv.count > 2, argv[1] == "--cli" {
  func val(_ k: String) -> String? { argv.firstIndex(of: k).flatMap { $0 + 1 < argv.count ? argv[$0 + 1] : nil } }
  setvbuf(stdout, nil, _IOLBF, 0)
  Task.detached { do {
    let u = URL(fileURLWithPath: argv[2]), i = try await VideoInfo.load(u); var s = Settings()
    if let p = val("--preset") { guard let q = presets.first(where: { $0.name == p }) else { throw AppError("No preset called \(p). Available: \(presets.map(\.name).joined(separator: ", "))") }; s = q.s }
    if let e = val("--engine") { guard let q = Engine.allCases.first(where: { $0.rawValue.lowercased().hasPrefix(e.lowercased()) }) else { throw AppError("Unknown engine \(e)") }; s.engine = q }
    if let z = val("--size") { guard let q = OutSize.allCases.first(where: { $0.rawValue == z }) else { throw AppError("Sizes: \(OutSize.allCases.map(\.rawValue))") }; s.size = q }
    if let c = val("--codec") { guard let q = Codec.allCases.first(where: { $0.rawValue == c }) else { throw AppError("Codecs: \(Codec.allCases.map(\.rawValue))") }; s.codec = q }
    if let f = val("--fps").flatMap(Double.init) { s.fps = f }; if let f = val("--slow").flatMap(Int.init) { s.slowmo = f }; if let f = val("--denoise").flatMap(Double.init) { s.denoise = f }
    // `--set sharpen=0.3,grain=0` changes any numeric or on/off setting
    if let kv = val("--set") { var d = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]; for p in kv.split(separator: ",") { let q = p.split(separator: "=").map(String.init); guard q.count == 2, d[q[0]] != nil else { throw AppError("Unknown setting \(p)") }; d[q[0]] = q[1] == "true" ? true : q[1] == "false" ? false : Double(q[1]) as Any? ?? q[1] }; s = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: d)) }
    if argv.contains("--best") { s.quality = .best }
    if argv.contains("--auto") { s = try await analyse(u, i, base: s); print("auto: denoise \(s.denoise) clean \(s.clean) sharpen \(s.sharpen) recover \(s.recover)") }
    let dir = val("--out").map { URL(fileURLWithPath: $0) }
    if let t = val("--preview").flatMap(Double.init) { let st = Date(), (a, b) = try await previewPair(u, i, s, at: t); print(String(format: "preview %.2fs", -st.timeIntervalSinceNow))
      for (n, c) in [("before", a), ("after", b)] { let f = (dir ?? URL(fileURLWithPath: ".")).appendingPathComponent("preview_\(n).png"); let d = CGImageDestinationCreateWithURL(f as CFURL, "public.png" as CFString, 1, nil)!; CGImageDestinationAddImage(d, c, nil); CGImageDestinationFinalize(d) }; exit(0) }
    let j = Job(u, i, s, folder: dir), st = Date(); var last = 0.0
    try await export(j) { p, f, e in if -st.timeIntervalSinceNow - last > 3 { last = -st.timeIntervalSinceNow; print(String(format: "%3.0f%%  %.1f fps  %.0fs left", p * 100, f, e)) } }
    print(String(format: "done in %.1fs  ", -st.timeIntervalSinceNow) + j.out.path); exit(0)
  } catch { FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8)); exit(1) } }
  dispatchMain()
}
NikharApp.main()
