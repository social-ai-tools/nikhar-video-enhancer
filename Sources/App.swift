import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import UserNotifications

final class Delegate: NSObject, NSApplicationDelegate { static weak var model: Model?
  func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
  func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply { MainActor.assumeIsolated {
    guard let m = Delegate.model, let j = m.jobs.first(where: { $0.state == .running }) else { return .terminateNow }
    let q = NSAlert(); q.messageText = "Stop the export and quit?"; q.informativeText = "\(j.out.lastPathComponent) is \(Int(j.progress * 100))% done and will not be saved."; q.addButton(withTitle: "Keep Exporting"); q.addButton(withTitle: "Stop and Quit")
    if q.runModal() == .alertFirstButtonReturn { a.windows.first?.makeKeyAndOrderFront(nil); return .terminateCancel }
    m.jobs.forEach { m.cancel($0) }; Task { @MainActor in for _ in 0..<60 where m.jobs.contains(where: { $0.state == .running }) { try? await Task.sleep(nanoseconds: 100_000_000) }; a.reply(toApplicationShouldTerminate: true) }; return .terminateLater } }
}
struct NikharApp: App {
  @NSApplicationDelegateAdaptor(Delegate.self) var del
  @StateObject var m = Model()
  var body: some Scene {
    Window("Nikhar Video Enhancer", id: "main") { Root().environmentObject(m).frame(minWidth: 1060, minHeight: 680).preferredColorScheme(.dark).tint(Color.brand) }
      .defaultSize(width: 1320, height: 840).windowToolbarStyle(.unified)
      .commands { CommandGroup(replacing: .newItem) { Button("Open Videos…") { m.pick() }.keyboardShortcut("o"); Button("Export") { m.exportCurrent() }.keyboardShortcut("e").disabled(m.current == nil) } }
  }
}
/// Read from the file, because the system version follows the tinted icon style chosen in System Settings.
let appIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) } ?? NSImage()
extension Color { static let brand = Color(red: 1.0, green: 0.62, blue: 0.26), panel = Color(white: 0.115), stage = Color(white: 0.065) }

struct Clip: Identifiable { let id = UUID(); let url: URL; let info: VideoInfo; let thumb: NSImage? }
@MainActor final class Model: ObservableObject {
  @Published var clips: [Clip] = []; @Published var sel: UUID?; @Published var s: Settings { didSet { if s != oldValue { UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: "settings"); schedule() } } }
  @Published var time = 0.0 { didSet { if time != oldValue { schedule() } } }
  @Published var before: CGImage?; @Published var after: CGImage?; @Published var busy = false; @Published var zoom = 1.0; @Published var hold = false; @Published var note: String?; @Published var error: String?
  @Published var jobs: [Job] = []; @Published var folder: URL? { didSet { UserDefaults.standard.set(folder?.path, forKey: "folder") } }
  private var work: Task<Void, Never>?; private var running = false, gen = 0
  var current: Clip? { clips.first { $0.id == sel } }
  var preset: String? { presets.first { $0.s == s }?.name }
  init() { defer { Delegate.model = self }; s = UserDefaults.standard.data(forKey: "settings").flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? presets[0].s
    if let p = UserDefaults.standard.string(forKey: "folder"), FileManager.default.fileExists(atPath: p) { folder = URL(fileURLWithPath: p) } }
  /// Exercises the same queue the buttons use: one export to completion, one cancelled midway. Run with NIKHAR_SELFTEST=1.
  func selfTest() { Task { while after == nil { try? await Task.sleep(nanoseconds: 200_000_000) }; exportCurrent(); while jobs[0].state == .running || jobs[0].state == .waiting { try? await Task.sleep(nanoseconds: 100_000_000) }
    exportCurrent(); try? await Task.sleep(nanoseconds: 2_500_000_000); let p = jobs[1].progress; cancel(jobs[1]); let t = Date(); while jobs[1].state == .running { try? await Task.sleep(nanoseconds: 50_000_000) }
    FileHandle.standardError.write(Data("selftest first=\(jobs[0].state) second=\(jobs[1].state) at \(Int(p * 100))% stop took \(String(format: "%.1f", -t.timeIntervalSinceNow))s\n".utf8)) } }
  func pick() { let p = NSOpenPanel(); p.allowedContentTypes = [.movie]; p.allowsMultipleSelection = true; if p.runModal() == .OK { add(p.urls) } }
  func pickFolder() { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; if p.runModal() == .OK { folder = p.url } }
  func add(_ us: [URL]) { Task { for u in us { do { let i = try await VideoInfo.load(u); let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: 160, height: 160)
      let c = try? await g.image(at: CMTime(seconds: i.duration * 0.2, preferredTimescale: 600)).image; let k = Clip(url: u, info: i, thumb: c.map { NSImage(cgImage: $0, size: .zero) }); clips.append(k); if sel == nil || us.count == 1 { select(k) }; if clips.count == 1, ProcessInfo.processInfo.environment["NIKHAR_SELFTEST"] != nil { selfTest() } } catch { self.error = "\(u.lastPathComponent): \(error.localizedDescription)" } } } }
  func select(_ c: Clip) { sel = c.id; before = nil; after = nil; time = c.info.duration * 0.3; schedule() }
  func remove(_ c: Clip) { clips.removeAll { $0.id == c.id }; if sel == c.id { sel = nil; before = nil; after = nil; if let f = clips.first { select(f) } } }
  func schedule() { gen += 1; let me = gen; work?.cancel(); guard let c = current else { return }; let s = self.s, t = time
    work = Task { try? await Task.sleep(nanoseconds: 220_000_000); if Task.isCancelled { return }; busy = true
      do { let (a, b) = try await Task.detached(priority: .userInitiated) { try await PreviewGate.shared.run { try await previewPair(c.url, c.info, s, at: t) } }.value; if me == gen { before = a; after = b; note = nil } } catch { if me == gen { note = error.localizedDescription } }
      if me == gen { busy = false } } }
  func auto() { guard let c = current else { return }; let b = s; busy = true; Task { do { let r = try await Task.detached { try await analyse(c.url, c.info, base: b) }.value; busy = false; if r == s { schedule() } else { s = r } } catch { busy = false; self.error = error.localizedDescription } } }
  func exportCurrent() { if let c = current { enqueue([c]) } }
  func enqueue(_ cs: [Clip]) { for c in cs { let j = Job(c.url, c.info, s, folder: folder); if jobs.contains(where: { $0.out == j.out && ($0.state == .waiting || $0.state == .running) }) { error = "\(c.url.lastPathComponent) is already in the queue at this size."; continue }; jobs.append(j) }
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }; pump() }
  func pump() { guard !running, let j = jobs.first(where: { $0.state == .waiting }) else { return }; running = true; j.state = .running; let t = Date()
    Task { do { try await Task.detached(priority: .userInitiated) { try await export(j) { p, f, e in DispatchQueue.main.async { j.progress = p; j.fps = f; j.eta = e } } }.value; j.took = -t.timeIntervalSinceNow; j.progress = 1; j.state = .done; notify(j) }
      catch is CancellationError { j.state = .cancelled } catch { j.state = .failed(error.localizedDescription) }
      running = false; pump() } }
  func cancel(_ j: Job) { if j.state == .waiting { j.state = .cancelled } else { j.cancel() } }
  private func notify(_ j: Job) { let c = UNMutableNotificationContent(); c.title = "Video ready"; c.body = j.out.lastPathComponent; c.sound = .default; UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: j.id.uuidString, content: c, trigger: nil)) }
}
/// Previews run one at a time; the GPU and Neural Engine are shared with exports.
actor PreviewGate { static let shared = PreviewGate(); private var tail: Task<Void, Never>?
  func run<T: Sendable>(_ f: @escaping @Sendable () async throws -> T) async throws -> T { let p = tail; let t = Task { await p?.value; return try await f() }; tail = Task { _ = try? await t.value }; return try await t.value } }

struct Root: View { @EnvironmentObject var m: Model; @State private var over = false
  var body: some View {
    HStack(spacing: 0) {
      VStack(spacing: 0) { if m.current == nil { Welcome(over: over) } else { Stage(); Scrub() }; if !m.clips.isEmpty { Strip() }; if !m.jobs.isEmpty { Queue() } }.background(Color.stage)
      Divider(); Inspector().frame(width: 330).background(Color.panel)
    }
    .onDrop(of: [.fileURL], isTargeted: $over) { ps in for p in ps { _ = p.loadObject(ofClass: URL.self) { u, _ in if let u { DispatchQueue.main.async { m.add([u]) } } } }; return true }
    .onOpenURL { m.add([$0]) }
    .toolbar { ToolbarItem(placement: .navigation) { Image(nsImage: appIcon).resizable().frame(width: 26, height: 26).accessibilityHidden(true) }; ToolbarItemGroup(placement: .primaryAction) { Button { m.pick() } label: { Label("Add videos", systemImage: "plus") }.help("Add videos (⌘O)"); Button { m.auto() } label: { Label("Auto", systemImage: "wand.and.rays") }.help("Measure this clip's noise and blur, then set the sliders").disabled(m.current == nil) } }
    .alert("Something went wrong", isPresented: Binding(get: { m.error != nil }, set: { if !$0 { m.error = nil } })) { Button("OK") {} } message: { Text(m.error ?? "") }
  } }
struct Welcome: View { @EnvironmentObject var m: Model; let over: Bool
  var body: some View { VStack(spacing: 14) { Image(nsImage: appIcon).resizable().frame(width: 104, height: 104).accessibilityHidden(true); Text("Drop videos here").font(.title2.weight(.semibold)); Text("MP4 or MOV. Everything is processed on this Mac.").foregroundStyle(.secondary); Button("Choose Videos…") { m.pick() }.controlSize(.large).buttonStyle(.borderedProminent) }
    .frame(maxWidth: .infinity, maxHeight: .infinity).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(over ? Color.brand : .white.opacity(0.12), style: StrokeStyle(lineWidth: 2, dash: [8, 6])).padding(24)) } }

struct Stage: View { @EnvironmentObject var m: Model; @State private var split = 0.5; @State private var pan = CGSize.zero; @State private var start = CGSize.zero; @State private var onLine: Bool?
  func rect(_ s: CGSize) -> CGRect { let (w, h) = m.current!.info.shown, k = min(s.width / Double(w), s.height / Double(h)) * 0.96 * m.zoom; let z = CGSize(width: Double(w) * k, height: Double(h) * k); return CGRect(x: (s.width - z.width) / 2 + pan.width, y: (s.height - z.height) / 2 + pan.height, width: z.width, height: z.height) }
  var body: some View { GeometryReader { geo in let r = rect(geo.size), a = max(0, r.minX), b = max(a + 1, min(geo.size.width, r.maxX)), x = a + (b - a) * split
      ZStack(alignment: .top) {
        Canvas { c, s in
          if let i = m.before { c.draw(Image(decorative: i, scale: 1).interpolation(.high), in: r) }
          if let i = m.after, !m.hold {
            c.drawLayer { l in l.clip(to: Path(CGRect(x: x, y: 0, width: s.width, height: s.height))); l.draw(Image(decorative: i, scale: 1).interpolation(.high), in: r) }
            c.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: s.height)), with: .color(.white)); c.fill(Path(ellipseIn: CGRect(x: x - 15, y: s.height / 2 - 15, width: 30, height: 30)), with: .color(.white))
            c.draw(Text(Image(systemName: "arrow.left.and.right")).font(.system(size: 12, weight: .bold)).foregroundStyle(.black), at: CGPoint(x: x, y: s.height / 2)) } }
          .contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 1).onChanged { g in if onLine == nil { onLine = m.zoom == 1 || abs(g.startLocation.x - x) < 24 }
            if onLine! { split = min(1, max(0, (g.location.x - a) / (b - a))) } else { pan = CGSize(width: start.width + g.translation.width, height: start.height + g.translation.height) } }.onEnded { _ in start = pan; onLine = nil })
          .accessibilityLabel("Before and after comparison")
        HStack { tag("Original"); Spacer(); if m.busy { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Updating preview") }.font(.caption).padding(.horizontal, 9).padding(.vertical, 5).background(.black.opacity(0.75), in: Capsule()) }; Spacer(); if !m.hold { tag("Enhanced") } }.padding(14)
        if let n = m.note { Label(n, systemImage: "exclamationmark.triangle").font(.callout).padding(10).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8)).padding(.top, 54) }
      }.onChange(of: m.zoom) { pan = .zero; start = .zero }.onChange(of: m.sel) { m.zoom = 1; pan = .zero; start = .zero }
    }.clipped() }
  func tag(_ t: String) -> some View { Text(t).font(.caption.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 5).background(.black.opacity(0.75), in: Capsule()) }
}
func clock(_ t: Double) -> String { let s = Int(max(0, t.isFinite ? t : 0).rounded()); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60) }
struct Scrub: View { @EnvironmentObject var m: Model; var body: some View { if let c = m.current { HStack(spacing: 12) { Text(clock(m.time)).monospacedDigit(); Slider(value: $m.time, in: 0...max(0.1, c.info.duration)).accessibilityLabel("Preview position"); Text(clock(c.info.duration)).monospacedDigit().foregroundStyle(.secondary)
    Text("Hold for original").padding(.horizontal, 10).padding(.vertical, 5).background(.white.opacity(m.hold ? 0.25 : 0.1), in: RoundedRectangle(cornerRadius: 6)).gesture(DragGesture(minimumDistance: 0).onChanged { _ in m.hold = true }.onEnded { _ in m.hold = false }).help("Press and hold to see the original")
    Picker("Zoom", selection: $m.zoom) { Text("Fit").tag(1.0); Text("2×").tag(2.0); Text("4×").tag(4.0); Text("8×").tag(8.0) }.pickerStyle(.segmented).labelsHidden().frame(width: 180) }.font(.callout).padding(.horizontal, 16).padding(.vertical, 10).background(Color.panel) } } }
struct Strip: View { @EnvironmentObject var m: Model
  var body: some View { ScrollView(.horizontal) { HStack(spacing: 8) { ForEach(m.clips) { c in Button { m.select(c) } label: { HStack(spacing: 8) { if let t = c.thumb { Image(nsImage: t).resizable().scaledToFill().frame(width: 36, height: 44).clipShape(RoundedRectangle(cornerRadius: 5)) }
      VStack(alignment: .leading, spacing: 2) { Text(c.url.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 170, alignment: .leading); Text("\(c.info.shown.0)×\(c.info.shown.1)  \(String(format: "%g", (c.info.fps * 100).rounded() / 100)) fps  \(clock(c.info.duration))").font(.caption).foregroundStyle(.secondary) } }
      .padding(7).background(c.id == m.sel ? Color.brand.opacity(0.18) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9)).overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(c.id == m.sel ? Color.brand : .clear)) }.buttonStyle(.plain).contextMenu { Button("Remove from list") { m.remove(c) } } } }.padding(10) }.scrollIndicators(.never).fixedSize(horizontal: false, vertical: true).background(Color.panel) } }
struct Queue: View { @EnvironmentObject var m: Model; var body: some View { VStack(spacing: 0) { Divider(); HStack { Text("Exports").font(.headline); Spacer(); Button("Clear finished") { m.jobs.removeAll { $0.state != .waiting && $0.state != .running } }.buttonStyle(.plain).foregroundStyle(.secondary) }.padding(.horizontal, 16).padding(.top, 10)
    ScrollView { VStack(spacing: 6) { ForEach(m.jobs) { Row(j: $0) } }.padding(.horizontal, 16).padding(.vertical, 8) }.frame(height: min(190, Double(m.jobs.count) * 54 + 16)) }.background(Color.panel) } }
struct Row: View { @EnvironmentObject var m: Model; @ObservedObject var j: Job
  var body: some View { HStack(spacing: 12) { icon.frame(width: 20); VStack(alignment: .leading, spacing: 4) { Text(j.out.lastPathComponent).lineLimit(1).truncationMode(.middle); if j.state == .running { ProgressView(value: j.progress) }; Text(line).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(2) }; Spacer(minLength: 0)
      if j.state == .running || j.state == .waiting { Button("Cancel") { m.cancel(j) } } else if j.state == .done { Button("Play") { NSWorkspace.shared.open(j.out) }; Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([j.out]) } } }.frame(minHeight: 46) }
  @ViewBuilder var icon: some View { switch j.state { case .waiting: Image(systemName: "clock").foregroundStyle(.secondary); case .running: ProgressView().controlSize(.small); case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red); case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.secondary) } }
  var line: String { switch j.state { case .waiting: return "Waiting"; case .running: return j.fps == 0 ? "Loading AI model" : String(format: "%.0f%%   %.1f frames/s   %@ left", j.progress * 100, j.fps, clock(j.eta)); case .done: return "Finished in \(clock(j.took))"; case .failed(let e): return e; case .cancelled: return "Cancelled" } } }

struct Inspector: View { @EnvironmentObject var m: Model; @State private var more = false
  var body: some View { VStack(spacing: 0) { ScrollView { VStack(alignment: .leading, spacing: 20) {
      let ig = presets[0]; Button { m.s = ig.s } label: { HStack(alignment: .top, spacing: 11) { Image(systemName: ig.icon).font(.title2).frame(width: 26).foregroundStyle(Color.brand); VStack(alignment: .leading, spacing: 3) { Text(ig.name).font(.headline); Text(ig.note + ". Add a video and export.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading) }; Spacer(minLength: 0) }.padding(12).background(m.s == ig.s ? Color.brand.opacity(0.2) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(m.s == ig.s ? Color.brand : .clear)) }.buttonStyle(.plain)
      sec("Other presets") { LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) { ForEach(presets.dropFirst()) { p in let on = m.s == p.s; Button { m.s = p.s } label: { HStack(spacing: 7) { Image(systemName: p.icon).frame(width: 18).foregroundStyle(Color.brand); Text(p.name).font(.callout).lineLimit(1).minimumScaleFactor(0.8); Spacer(minLength: 0) }.padding(9).background(on ? Color.brand.opacity(0.2) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Color.brand : .clear)) }.buttonStyle(.plain).help(p.note) } } }
      sec("Engine") { Picker("Engine", selection: $m.s.engine) { ForEach(Engine.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden(); Text(m.s.engine.info).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if m.s.engine != .turbo { row("AI pass") { Picker("", selection: $m.s.quality) { ForEach(Quality.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden() }.help("Best feeds the AI more pixels. It is up to 4 times slower on 1080p video.") } }
      sec("Clean up") { Toggle("Set for each clip automatically", isOn: $m.s.auto).font(.callout).help("Measures every clip and cleans only as much as it needs"); if !m.s.auto { sl("Reduce noise", $m.s.denoise, "Compares neighbouring frames to remove grain"); sl("Fix compression", $m.s.clean, "Smooths blocks and smearing") }; sl("Steady detail", $m.s.stability, "Stops still areas from flickering") }
      sec("Detail") { if m.s.engine != .turbo { sl("AI strength", $m.s.strength, "How much of the AI result to use"); sl("Keep original detail", $m.s.recover, "Adds back fine texture from the source") }; sl("Sharpen", $m.s.sharpen, "Crisper edges"); sl("Halo control", $m.s.dehalo, "Limits bright outlines around edges"); sl("Film grain", $m.s.grain, "A little grain hides an over-smooth look") }
      sec("Look") { Toggle("Keep original colours", isOn: $m.s.lockColor).font(.callout).help("Holds colour and brightness to the source, so your grade does not shift"); sl("Clarity", $m.s.clarity, "Local contrast"); if !m.s.lockColor { sl("Contrast", $m.s.contrast, "Overall contrast"); sl("Vibrance", $m.s.vibrance, "Lifts dull colours first") } }
      sec("Motion") { row("Frame rate") { Picker("", selection: $m.s.fps) { Text("Same as source").tag(0.0); ForEach([24.0, 25, 30, 50, 60, 120], id: \.self) { Text("\(Int($0)) fps").tag($0) } }.labelsHidden() }; row("Slow motion") { Picker("", selection: $m.s.slowmo) { Text("Off").tag(1); Text("2×").tag(2); Text("4×").tag(4); Text("8×").tag(8) }.labelsHidden() } }
      sec("Output") { Toggle("Instagram upload format", isOn: $m.s.reel).font(.callout); if m.s.reel { Text("Up to 1080×1920 at your clip's own frame rate, H.264 at about 20 Mb/s with a 25 Mb/s ceiling, under 300 MB. HDR clips stay HDR in HEVC. Set from Meta's published Reels limits. Instagram still compresses every upload; this gives it the best file to start from.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } else { row("Size") { Picker("", selection: $m.s.size) { ForEach(OutSize.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden() }; row("Format") { Picker("", selection: $m.s.codec) { ForEach(Codec.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden() }; if m.s.codec != .prores { sl("File quality", $m.s.bitrate, "Higher means a larger file") } }
        row("Save to") { Menu(m.folder?.lastPathComponent ?? "Next to original") { Button("Next to original") { m.folder = nil }; Button("Choose folder…") { m.pickFolder() } } }
        Toggle("Run cooler (slower)", isOn: $m.s.cool).help("Adds pauses so the Mac stays cool and quiet") }
    }.padding(16) }
    Divider(); VStack(alignment: .leading, spacing: 10) { if let c = m.current { if m.s.reel, !Reel.seconds.contains(c.info.duration * Double(m.s.slowmo)) { Label("Instagram accepts Reels from 3 seconds to 15 minutes. This one is \(clock(c.info.duration * Double(m.s.slowmo))).", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.brand).fixedSize(horizontal: false, vertical: true) }; let j = m.s.resolved(hdr: c.info.hdr).outSize(c.info.shown.0, c.info.shown.1), f = m.s.fps > 0 ? m.s.fps : c.info.fps
        let mb = m.s.bitsPerSecond(j.0, j.1, f, c.info.duration * Double(m.s.slowmo)) * c.info.duration * Double(m.s.slowmo) / 8e6; HStack { Text("\(c.info.shown.0)×\(c.info.shown.1)  →  \(j.0)×\(j.1)").fontWeight(.medium); Spacer(); Text(mb > 1000 ? String(format: "~%.1f GB", mb / 1000) : String(format: "~%.0f MB", mb)).foregroundStyle(.secondary) }.font(.callout).monospacedDigit() }
      Button { m.exportCurrent() } label: { Text("Export video").fontWeight(.semibold).foregroundStyle(m.current == nil ? Color.secondary : .black).frame(maxWidth: .infinity).padding(.vertical, 9).background(m.current == nil ? Color.white.opacity(0.08) : .brand, in: Capsule()).contentShape(Capsule()) }.buttonStyle(.plain).disabled(m.current == nil)
      if m.clips.count > 1 { Button { m.enqueue(m.clips) } label: { Text("Export all \(m.clips.count) videos").frame(maxWidth: .infinity) }.controlSize(.large) } }.padding(16) } }
  func sec<V: View>(_ t: String, @ViewBuilder _ v: () -> V) -> some View { VStack(alignment: .leading, spacing: 10) { Text(t).font(.headline); v() } }
  func row<V: View>(_ t: String, @ViewBuilder _ v: () -> V) -> some View { HStack { Text(t); Spacer(); v().frame(width: 170, alignment: .trailing) }.font(.callout) }
  func sl(_ t: String, _ b: Binding<Double>, _ h: String) -> some View { HStack(spacing: 8) { Text(t).frame(width: 128, alignment: .leading); Slider(value: b, in: 0...1).controlSize(.small).accessibilityLabel(t); Text("\(Int((b.wrappedValue * 100).rounded()))").monospacedDigit().foregroundStyle(.secondary).frame(width: 26, alignment: .trailing) }.font(.callout).help(h) }
}
