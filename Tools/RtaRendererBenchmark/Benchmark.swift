import AppKit
import SwiftUI
import MetalKit
import Darwin

// Standalone, deterministic playback: no USB, preferences or app state involved.
// The legacy drawing loop is retained here as the pre-Metal comparison baseline.
final class RtaBarBenchmarkMetrics {
    static var measuring = false
    static var times: [Double] = []
    private static let lock = NSLock()
    private static var gpuTimes: [Double] = []
    static func frame() {
        if measuring { times.append(ProcessInfo.processInfo.systemUptime) }
    }
    static func gpu(seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        if seconds > 0 { gpuTimes.append(seconds) }
    }
    static func result() -> (fps: Double, p95: Double, gpu: Double, gaps: Int) {
        let intervals = zip(times.dropFirst(), times).map { $0 - $1 }.sorted()
        lock.lock(); defer { lock.unlock() }
        return (Double(max(0, times.count - 1)) / max(0.001, (times.last ?? 0) - (times.first ?? 0)),
                intervals.isEmpty ? 0 : intervals[min(intervals.count - 1, Int(Double(intervals.count) * 0.95))] * 1000,
                gpuTimes.isEmpty ? 0 : gpuTimes.reduce(0, +) / Double(gpuTimes.count) * 1000,
                intervals.filter { $0 > 0.025 }.count)
    }
}

final class Playback: ObservableObject {
    @Published var panels: [RtaMetalBarPanel] = []
    let channels: Int
    let still: Bool
    private var timer: Timer?
    private var tick = 0
    init(channels: Int, still: Bool) {
        self.channels = channels; self.still = still
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in self?.update() }
    }
    func update() {
        if !still { tick += 1 }
        let columns = min(3, channels)
        panels = (0..<channels).map { channel -> RtaMetalBarPanel in
            let width = (880.0 - Double(columns - 1) * 12) / Double(columns)
            let levels: [Double] = (0..<37).map { band -> Double in
                let a = Double(tick) * 0.09 + Double(band) * 0.2 + Double(channel) * 0.5
                let b = Double(tick) * 0.3 - Double(band) * 0.6
                return -55.0 + 20.0 * sin(a) + 8.0 * cos(b)
            }
            return RtaMetalBarPanel(identity: channel,
                rect: CGRect(x: 10 + Double(channel % columns) * (width + 12),
                             y: 26 + Double(channel / columns) * 96, width: width, height: 60),
                levels: levels, peaks: levels.map { $0 + 8 }, visible: Array(0..<37),
                color: SIMD4(Float(0.3 + Double(channel % 3) * 0.25), 0.65, 0.95, 1),
                floorDB: -100, ceilingDB: 0, fallTau: 0.06, showPeakHold: true)
        }
    }
}

struct LegacyBands: View {
    let panel: RtaMetalBarPanel
    let recordsFrames: Bool
    @State private var bars = RtaBarSmoother()
    @State private var caps = RtaBarSmoother()
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            Canvas(rendersAsynchronously: true) { ctx, size in
                if recordsFrames { RtaBarBenchmarkMetrics.frame() }
                let avg = bars.step(now: timeline.date, target: panel.levels, identity: panel.identity,
                                    riseTau: panel.fallTau * 0.4, fallTau: panel.fallTau)
                let peak = caps.step(now: timeline.date, target: panel.peaks, identity: panel.identity,
                                     riseTau: 0, fallTau: panel.fallTau)
                let plot = CGRect(origin: .zero, size: size)
                let slot = plot.width / CGFloat(panel.visible.count)
                let gap = min(2.0, max(0.5, slot * 0.18))
                let width = max(1, slot - gap)
                let color = Color(red: Double(panel.color.x), green: Double(panel.color.y), blue: Double(panel.color.z))
                for (pos, i) in panel.visible.enumerated() {
                    let x = CGFloat(pos) * slot + gap / 2
                    let level = min(1, max(0, (avg[i] - panel.floorDB) / (panel.ceilingDB - panel.floorDB)))
                    if level > 0.001 {
                        let h = plot.height * level
                        let bar = CGRect(x: x, y: plot.maxY - h, width: width, height: h)
                        ctx.fill(Path(roundedRect: bar, cornerRadius: min(1.5, width / 3)),
                                 with: .linearGradient(Gradient(colors: [color.opacity(0.95), color.opacity(0.45)]),
                                 startPoint: CGPoint(x: 0, y: bar.minY), endPoint: CGPoint(x: 0, y: plot.maxY)))
                    }
                    let p = min(1, max(0, (peak[i] - panel.floorDB) / (panel.ceilingDB - panel.floorDB)))
                    if p > 0.001 {
                        let y = plot.maxY - plot.height * p
                        ctx.fill(Path(CGRect(x: x, y: max(0, y - 1), width: width, height: 1.5)),
                                 with: .color(color.opacity(0.9)))
                    }
                }
            }
        }
    }
}

struct BenchmarkView: View {
    @ObservedObject var playback: Playback
    let metal: Bool
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(NSColor.controlBackgroundColor)
            ForEach(0..<playback.channels, id: \.self) { index in
                let rect = playback.panels[index].rect
                Text("CHANNEL \(index + 1)").font(.system(size: 9, weight: .semibold))
                    .position(x: rect.midX, y: rect.minY - 8)
                if !metal {
                    LegacyBands(panel: playback.panels[index], recordsFrames: index == 0)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            if metal { RtaMetalBars(panels: playback.panels) }
        }
        .frame(width: 900, height: CGFloat((playback.channels + min(3, playback.channels) - 1) / min(3, playback.channels)) * 96)
        .environment(\.colorScheme, .dark)
    }
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

let arguments = CommandLine.arguments
let metal = arguments.contains("metal")
let compare = arguments.contains("compare")
let seconds = Double(ProcessInfo.processInfo.environment["RTA_BENCH_SECONDS"] ?? "20") ?? 20
let channels = min(16, max(1, Int(ProcessInfo.processInfo.environment["RTA_BENCH_CHANNELS"] ?? "9") ?? 9))
let app = NSApplication.shared
app.setActivationPolicy(.regular)
if (metal || compare) && RtaMetalBarResources.shared == nil {
    fputs("Metal unavailable: benchmark cannot run.\n", stderr)
    exit(1)
}
let playback = Playback(channels: channels, still: arguments.contains("still") || compare)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "RTA renderer benchmark — \(metal ? "Metal" : "Canvas")"
if compare {
    window.title = "RTA bars — Canvas above, Metal below"
    window.contentView = NSHostingView(rootView: VStack(spacing: 10) {
        Text("Canvas").font(.headline)
        BenchmarkView(playback: playback, metal: false)
        Text("Metal").font(.headline)
        BenchmarkView(playback: playback, metal: true)
    }.padding().environment(\.colorScheme, .dark))
} else {
    window.contentView = NSHostingView(rootView: BenchmarkView(playback: playback, metal: metal))
}
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
print("PID \(ProcessInfo.processInfo.processIdentifier), \(metal ? "Metal" : "Canvas"), \(channels) channels; warmup 3 s, measure \(seconds) s")
fflush(stdout)
Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in
    let cpuStart = cpuSeconds(), wallStart = ProcessInfo.processInfo.systemUptime
    RtaBarBenchmarkMetrics.measuring = true
    Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
        let cpu = cpuSeconds() - cpuStart
        let elapsed = ProcessInfo.processInfo.systemUptime - wallStart
        RtaBarBenchmarkMetrics.measuring = false
        let metrics = RtaBarBenchmarkMetrics.result()
        print(String(format: "CPU %.2f%% of one core | %.2f draw callbacks/s | p95 interval %.2f ms | >25 ms gaps %d | GPU mean %.3f ms",
                     cpu / elapsed * 100, metrics.fps, metrics.p95, metrics.gaps, metrics.gpu))
        fflush(stdout)
        app.terminate(nil)
    }
}
app.run()
