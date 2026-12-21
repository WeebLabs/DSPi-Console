import AppKit
import SwiftUI
import MetalKit
import Darwin

final class RtaCurveBenchmarkMetrics {
    static var measuring = false
    static var times: [Double] = []
    private static let lock = NSLock()
    private static var gpuTimes: [Double] = []
    static func frame() { if measuring { times.append(CACurrentMediaTime()) } }
    static func gpu(_ seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        if seconds > 0 { gpuTimes.append(seconds) }
    }
    static func result() -> String {
        let intervals = zip(times.dropFirst(), times).map { $0 - $1 }.sorted()
        let fps = Double(max(0, times.count - 1)) / max(0.001, (times.last ?? 0) - (times.first ?? 0))
        let p95 = intervals.isEmpty ? 0 : intervals[min(intervals.count - 1, Int(Double(intervals.count) * 0.95))] * 1000
        lock.lock(); defer { lock.unlock() }
        let gpu = gpuTimes.isEmpty ? 0 : gpuTimes.reduce(0, +) / Double(gpuTimes.count) * 1000
        return String(format: "%.2f callbacks/s | p95 %.2f ms | gaps >25 ms %d | Metal GPU mean %.3f ms", fps, p95,
                      intervals.filter { $0 > 0.025 }.count, gpu)
    }
}

final class Playback: ObservableObject {
    @Published var tick = 0
    let count: Int
    let still: Bool
    let glow: Bool
    private var timer: Timer?
    init(count: Int, still: Bool, glow: Bool) {
        self.count = count; self.still = still; self.glow = glow
        timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            guard let self, !self.still else { return }
            self.tick += 1
        }
    }
    var panel: RtaMetalCurvePanel {
        let config = RtaDisplayConfiguration(tap: RTA_TAP_OUTPUT,
            centres: (0..<37).map { 1000 * pow(10, Double($0 - 20) / 10) }, sampleRateHz: 48000,
            fftOrder: 10, bassBands: 14, firstResolvedBand: 0, levelZero: 243)
        var channels: [RtaMetalCurveChannel] = []
        for ch in 0..<count {
            var avg: [UInt8] = []
            for i in 0..<37 {
                let phase: Double = Double(i) * 0.6 + Double(tick) * 0.14 + Double(ch)
                let db: Double = -48.0 + 18.0 * sin(phase)
                avg.append(UInt8(clamping: Int(db * 2 + 243)))
            }
            let band = RtaBandFrame(channel: UInt8(ch), nBands: 37, ageMs: 0, avg: avg,
                                   peak: avg.map { UInt8(clamping: Int($0) + 14) })
            var bins: RtaBinFrame?
            if count == 1 {
                var levels: [Double] = []
                for i in 0..<512 {
                    let phase: Double = Double(i) * 0.09 + Double(tick) * 0.15
                    levels.append(-58 + 22 * sin(phase) + 8 * cos(phase * 1.8))
                }
                let raw = levels.map { UInt8(clamping: Int($0 * 2 + 243)) }
                bins = RtaBinFrame(channel: 0, fftOrder: 10, sampleRateHz: 48000, bins: raw,
                                   levelsDB: levels, smoothedLevelsDB: rtaSmoothBins(levels, octaves: rtaBinSmoothingOctaves))
            }
            channels.append(RtaMetalCurveChannel(channel: ch, color: RtaMetalBarPanel.rgba(eqCurveColor(eqCh: ch, chOut1: 0)),
                                       bands: band, bins: bins))
        }
        return RtaMetalCurvePanel(tap: RTA_TAP_OUTPUT, configuration: config, channels: channels,
            minFreq: 10, maxFreq: 20000, scale: RtaScale(floorDB: -100, ceilingDB: 0),
            fallTau: still ? 0 : 0.1, showPeak: true, glow: glow, opacity: 1)
    }
}

struct Comparison: View {
    @ObservedObject var playback: Playback
    let metal: Bool
    var body: some View {
        let p = playback.panel
        ZStack {
            Color.black
            if metal {
                RtaMetalCurves(panel: p, active: true)
            } else {
                BenchmarkCanvas(plan: .init(tap: p.tap, channels: p.channels.map { .init(eq: $0.channel, rta: $0.channel) },
                    wantsBins: p.channels.count == 1), configuration: p.configuration,
                    frames: Dictionary(uniqueKeysWithValues: p.channels.compactMap { c in c.bands.map { (UInt8(c.channel), $0) } }),
                    bins: p.channels.first?.bins, chOut1: 0, minFreq: Float(p.minFreq), maxFreq: Float(p.maxFreq),
                    scale: p.scale, tau: p.fallTau, showPeak: p.showPeak, glow: p.glow, opacity: p.opacity)
            }
        }.frame(width: 900, height: 300)
    }
}
func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}
let args = CommandLine.arguments
let metal = args.contains("metal"), compare = args.contains("compare")
let env = ProcessInfo.processInfo.environment
let duration = Double(env["RTA_BENCH_SECONDS"] ?? "12") ?? 12
let count = min(16, max(1, Int(env["RTA_BENCH_CHANNELS"] ?? "1") ?? 1))
let app = NSApplication.shared
app.setActivationPolicy(.regular)
if (metal || compare) && RtaMetalCurveResources.shared == nil { fatalError("Metal unavailable") }
let playback = Playback(count: count, still: compare || args.contains("snapshot") || args.contains("still"), glow: !args.contains("no-glow"))
// Offscreen snapshots exercise the actual shaders and the actual Canvas fallback.
if args.contains("snapshot") {
    MainActor.assumeIsolated {
        let scale = CGFloat(Double(env["RTA_BENCH_SCALE"] ?? "2") ?? 2)
        let width = Int(900 * scale), height = Int(300 * scale)
        let output = env["RTA_BENCH_OUTPUT"] ?? "/tmp/dspi-metal-curves"
        func save(_ image: CGImage, _ name: String) {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
            try! png.write(to: URL(fileURLWithPath: output + "/" + name + ".png"))
        }
        let canvas = ImageRenderer(content: Comparison(playback: playback, metal: false))
        canvas.scale = scale
        save(canvas.cgImage!, "canvas")
        let resources = RtaMetalCurveResources.shared!
        let renderer = RtaMetalCurveRenderer(resources: resources)
        renderer.update(playback.panel)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: width, height: height, mipmapped: false)
        d.storageMode = .shared; d.usage = [.renderTarget, .shaderRead]
        let target = resources.device.makeTexture(descriptor: d)!
        let command = resources.queue.makeCommandBuffer()!
        precondition(renderer.encode(command: command, target: target, size: CGSize(width: 900, height: 300),
                                    backingScale: scale, now: Date()))
        command.commit(); command.waitUntilCompleted()
        precondition(command.status == .completed, String(describing: command.error))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { target.getBytes($0.baseAddress!, bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        save(image, "metal")
    }
    exit(0)
}
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: compare ? 640 : 300),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Spectrum curves — \(compare ? "Canvas above, Metal below" : metal ? "Metal" : "Canvas")"
if compare {
    window.contentView = NSHostingView(rootView: VStack(spacing: 10) {
        Text("Canvas"); Comparison(playback: playback, metal: false)
        Text("Metal"); Comparison(playback: playback, metal: true)
    }.padding().environment(\.colorScheme, .dark))
} else {
    window.contentView = NSHostingView(rootView: Comparison(playback: playback, metal: metal))
}
window.center(); window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
print("\(metal ? "Metal" : "Canvas") | \(count) channels | glow \(playback.glow) | warmup 3 s, measure \(duration) s")
fflush(stdout)
Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in
    let startCPU = cpuSeconds(), startTime = CACurrentMediaTime()
    RtaCurveBenchmarkMetrics.measuring = true
    Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { _ in
        RtaCurveBenchmarkMetrics.measuring = false
        print(String(format: "CPU %.2f%% of one core | ", (cpuSeconds() - startCPU) / (CACurrentMediaTime() - startTime) * 100)
              + RtaCurveBenchmarkMetrics.result())
        fflush(stdout)
        app.terminate(nil)
    }
}
app.run()
