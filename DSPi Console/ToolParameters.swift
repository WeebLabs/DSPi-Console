import Foundation

// Per-module parameter stores for the tool windows.
//
// These exist for one reason: `DSPViewModel` is a single ObservableObject that
// 37 view declarations across the app observe, so writing any `@Published`
// property on it invalidates every on-screen view, the main window included.
// A slider drag delivers 30 values a second, and the RTA graphs draw on the
// main thread (MTKView), so a drag in a tool window used to stall the main
// window's spectrum until the gesture ended.
//
// Splitting a module's continuous parameters into their own ObservableObject
// stops that: SwiftUI does not propagate a nested observable's changes to its
// parent, so a drag here invalidates only the views that observe this object,
// which is the module's own window.
//
// **The master `<module>Enabled` switch deliberately stays on `DSPViewModel`.**
// The main window's toggle pills read it, and it changes on a click rather than
// during a gesture, so leaving it on the shared object keeps the pills live at
// no cost. Everything a slider or stepper can sweep belongs here.
//
// A view that needs both observes both (`@ObservedObject var vm` plus
// `@ObservedObject var tube`). Non-view code reaches them through the view
// model, e.g. `vm.tube.driveDB`.

/// Tube Modeller parameters (spec §2). `tubeEnabled` stays on the view model;
/// everything the window can sweep lives here. Defaults are the firmware's, so
/// an unconnected app and a fresh device agree before the first bulk read.
final class TubeParameters: ObservableObject {
    @Published var outputMask: UInt16 = TUBE_DEFAULT_OUTPUT_MASK
    /// 0 = Custom, 1..16 = a row of TUBE_TYPE_ROWS. Selecting a row loads the
    /// four character knobs; editing one of them drops the type back to Custom.
    @Published var type: Int = TUBE_DEFAULT_TUBE_TYPE
    @Published var driveDB: Float = TUBE_DEFAULT_DRIVE_DB          // -30..24 dB
    @Published var biasPct: Float = TUBE_DEFAULT_BIAS_PCT          // -100..+100 %
    @Published var asymDB: Float = TUBE_DEFAULT_ASYM_DB            // -12..+12 dB
    @Published var hardnessPct: Float = TUBE_DEFAULT_HARDNESS_PCT  // 0..100 %
    @Published var sagPct: Float = TUBE_DEFAULT_SAG_PCT            // 0..100 %
    @Published var rectifier: Int = TUBE_DEFAULT_RECTIFIER
    @Published var xfmrEnabled: Bool = TUBE_DEFAULT_XFMR_ENABLED
    @Published var xfmrDamping: Float = TUBE_DEFAULT_XFMR_DAMPING  // 1..20
    @Published var xfmrResHz: Float = TUBE_DEFAULT_XFMR_RES_HZ     // 30..150 Hz
    @Published var mixPct: Float = TUBE_DEFAULT_MIX_PCT            // 0..100 %
    @Published var trimDB: Float = TUBE_DEFAULT_TRIM_DB            // -12..+12 dB
}

/// One output's limiter settings (spec §3). Defaults are the firmware's.
struct LimiterOutputSettings: Equatable {
    var enabled = false
    var thresholdDB: Float = LIMITER_DEFAULT_THRESHOLD_DB   // -30..0 dBFS
    var releaseMs: Float = LIMITER_DEFAULT_RELEASE_MS       // 10..1000 ms
    /// 0 = unlinked, 1..4 = link group.
    var linkGroup: Int = 0
}

/// The firmware's link-group ganging (spec §2.2, limiter.c), mirrored because
/// the app never hears its own writes echoed back. Outputs sharing a non-zero
/// group share enable, threshold and release. Each function works on the first
/// `count` entries, the outputs this platform has.
enum LimiterGang {
    /// Lowest-index output other than `out` in group `group`, or nil. The
    /// lowest member leads when stored settings disagree.
    static func peer(of out: Int, group: Int, in outs: [LimiterOutputSettings], count: Int) -> Int? {
        guard group != 0 else { return nil }
        return (0..<min(count, outs.count)).first { $0 != out && outs[$0].linkGroup == group }
    }

    /// An enable, threshold or release edit on `out` reaches every member of
    /// its group.
    static func edit(_ out: Int, in outs: inout [LimiterOutputSettings], count: Int,
                     _ change: (inout LimiterOutputSettings) -> Void) {
        let group = outs[out].linkGroup
        for k in 0..<min(count, outs.count) where k == out || (group != 0 && outs[k].linkGroup == group) {
            change(&outs[k])
        }
    }

    /// Joining a group adopts its settings; the first member keeps its own and
    /// leaving (group 0) keeps the current ones.
    static func setGroup(_ out: Int, _ group: Int, in outs: inout [LimiterOutputSettings], count: Int) {
        outs[out].linkGroup = group
        if let p = peer(of: out, group: group, in: outs, count: count) {
            outs[out].enabled = outs[p].enabled
            outs[out].thresholdDB = outs[p].thresholdDB
            outs[out].releaseMs = outs[p].releaseMs
        }
    }

    /// What the firmware does to a raw bulk or preset restore: every member
    /// copies its group's lowest-numbered member.
    static func gangAll(_ outs: inout [LimiterOutputSettings], count: Int) {
        for k in 0..<min(count, outs.count) {
            guard let lead = peer(of: k, group: outs[k].linkGroup, in: outs, count: count), lead < k else { continue }
            outs[k].enabled = outs[lead].enabled
            outs[k].thresholdDB = outs[lead].thresholdDB
            outs[k].releaseMs = outs[lead].releaseMs
        }
    }

    /// A stored group above the maximum falls back to unlinked (a SET clamps
    /// instead; see `DSPViewModel.clampLimiterLinkGroup`).
    static func storedGroup(_ raw: UInt8) -> Int {
        Int(raw) > LIMITER_LINK_GROUP_MAX ? 0 : Int(raw)
    }
}

/// Output Limiter (V32). There is no master switch: every output has its own,
/// so all of it lives here. Always one entry per wire slot, so an index from
/// the bulk image or a preset file is valid whatever the platform; only
/// `numOutputChannels` of them are ever shown.
final class LimiterParameters: ObservableObject {
    @Published var outputs = [LimiterOutputSettings](repeating: LimiterOutputSettings(),
                                                     count: WIRE_MAX_OUTPUT_CHANNELS) {
        didSet { anyEnabled = outputs.contains { $0.enabled } }
    }
    /// Stored rather than computed so the poll timer can read it off the main
    /// thread without walking an array the main thread may be replacing.
    private(set) var anyEnabled = false
    /// Views on screen that show live readings (the output page's limiter
    /// cell, the settings popover). The shared poll timer reads the meter only
    /// while this is above zero. Main thread only writes it.
    var watchers = 0
    /// Gain reduction per output, polled while `watchers` is above zero. Its
    /// own object so a reading re-renders the limiter cell alone.
    let meter = LimiterMeter()
}

/// Gain reduction applied in the last packet, per output, in dB (0 = none).
/// Empty when never read. Observed only by the output page's limiter cell,
/// inside its own `LiveGraphHost`.
final class LimiterMeter: ObservableObject {
    @Published var reductionDB: [Float] = []
}

/// Loudness compensation parameters. `loudnessEnabled` stays on the view model.
final class LoudnessParameters: ObservableObject {
    @Published var refSPL: Float = 83.0
    @Published var intensity: Float = 100.0
    /// Per-output loudness mask (V19+): bit k enables compensation on output
    /// channel k. Default 0xFFFF = every output compensated.
    @Published var outputMask: UInt16 = LOUDNESS_DEFAULT_OUTPUT_MASK
    /// DYN.LOUDNESS_TREBLE: false leaves the bass shelf only.
    @Published var trebleEnabled: Bool = true
}

/// Tone parameters. `toneEnabled` stays on the view model.
final class ToneParameters: ObservableObject {
    @Published var mode: ToneMode = .standard
    @Published var bassDB: Float = 0
    @Published var trebleDB: Float = 0
    /// Positive leans the balance toward treble, negative toward bass.
    @Published var tiltDB: Float = 0
    /// Bit k runs the tone filters on output channel k.
    @Published var outputMask: UInt16 = TONE_DEFAULT_OUTPUT_MASK
}

/// Crossfeed parameters. `crossfeedEnabled` stays on the view model.
final class CrossfeedParameters: ObservableObject {
    @Published var preset: Int = 0
    @Published var freq: Float = 700.0
    @Published var feed: Float = 4.5
    @Published var itd: Bool = true
    /// Crossfeed output-pair mask (V20+): bit p runs crossfeed on output pair p
    /// (outputs 2p / 2p+1). Default 0x01 = pair 1 only (outputs 0/1). Filter
    /// settings stay global; the mask only selects which pairs are crossfed.
    @Published var outputMask: UInt8 = CROSSFEED_DEFAULT_OUTPUT_MASK
}

/// Psychoacoustic Bass (V23): one global parameter set applied per output
/// channel selected by `outputMask`, exactly like loudness. The firmware clamps
/// each value to the range shown; the app enforces the same ranges so its state
/// stays identical without a read-back. `psybassEnabled` stays on the view model.
final class PsybassParameters: ObservableObject {
    @Published var cutoffHz: Float = 80.0      // 30..300 Hz
    @Published var harmonicsDB: Float = 0.0    // -24..+12 dB
    @Published var driveDB: Float = 6.0        // 0..18 dB
    @Published var characterPct: Float = 50.0  // 0..100 % (warm..aggressive)
    @Published var originalDB: Float = 0.0     // -60..0 dB (speaker protection)
    /// Per-output psybass mask: bit k processes output channel k. Default 0xFFFF = every output.
    @Published var outputMask: UInt16 = PSYBASS_DEFAULT_OUTPUT_MASK
}

/// Subharmonic Synthesizer (V29, extended V30): a dbx-style octave divider that
/// adds a real fundamental an octave below the program bass, per output channel
/// selected by `outputMask`. `subharmEnabled` stays on the view model.
final class SubharmParameters: ObservableObject {
    @Published var lowDB: Float = 0.0      // -30..+12 dB (24-36 Hz sub; -30 = band off)
    @Published var highDB: Float = 0.0     // -30..+12 dB (36-56 Hz sub; -30 = band off)
    @Published var topDB: Float = -30.0    // -30..+12 dB (56-80 Hz sub; ships off)
    @Published var boostDB: Float = 0.0    // 0..+6 dB (70 Hz LF boost bell)
    /// Per-output subharm mask: bit k processes output channel k. Default 0xFFFF = every output.
    @Published var outputMask: UInt16 = SUBHARM_DEFAULT_OUTPUT_MASK
    /// Selectivity: which kind of bass material gets a sub, how hard the rest is
    /// gated down, and the span the decision is made over. Depth and hold do
    /// nothing while the mode is `all`.
    @Published var selectMode: Int = SUBHARM_SELECT_ALL
    @Published var selectDepthPct: Float = 100.0   // 0..100 %
    @Published var selectHoldMs: Float = 150.0     // 50..400 ms
    /// Soft limit on the synthesized sub before it is mixed in (dBFS); 0 = off.
    @Published var ceilingDB: Float = 0.0
    /// Synthesize one sub per output pair from its mono sum rather than one per
    /// channel, so a panned event cannot leave the two dividers in opposite
    /// polarity. On by default, as on the dbx.
    @Published var linkPairs: Bool = true
    /// Runtime-only monitor: masked outputs carry the sub with the program signal
    /// removed. Never persisted, absent from the bulk image, so it has to be read
    /// with 0x2D rather than coming back with `fetchAllParams`.
    @Published var solo: Bool = false
    /// Worst-case gain of the live configuration (dB), read back with 0x1A after
    /// every change. Not carried on the wire and not part of the preset: it is
    /// derived from enable, the band levels, the boost and the ceiling, and
    /// nothing else - not the mask, the pair link or the sample rate.
    @Published var headroomDB: Float = 0.0
    /// The live sub meter, polled at 10 Hz while the window is open. Its own
    /// object so a reading re-renders the output chips alone: on this object
    /// it re-laid out the whole window, 33 ms a time.
    let meter = SubharmMeter()
}

/// Decaying peak of the synthesized sub per output channel (0x1F), normalized
/// to 0..1 like `SystemStatus.peaks` so one meter widget drives either. Empty
/// when never read. Observed only by the chips inside their `LiveGraphHost`.
final class SubharmMeter: ObservableObject {
    @Published var levels: [Float] = []
}

/// Volume Leveller parameters (firmware factory defaults, overwritten on
/// connect). `levellerEnabled` stays on the view model.
final class LevellerParameters: ObservableObject {
    @Published var amount: Float = 50.0
    @Published var speed: Int = 0        // 0=Slow, 1=Medium, 2=Fast
    @Published var maxGainDB: Float = 15.0
    @Published var lookahead: Bool = true
    @Published var gateDB: Float = -96.0
    // V18 channel masks: bit k = input channel k. Default all-on = classic stereo link.
    @Published var detectorMask: UInt8 = 0xFF
    @Published var applyMask: UInt8 = 0xFF
}

/// One generated channel's routing (v2 spec §6.1): the outputs it replaces the
/// source rows on, a trim in 0.5 dB steps and a polarity flag.
struct UpmixRoute: Equatable, Codable {
    var outMask: UInt16 = 0
    var trimQ1: Int = 0          // dB x 2, UPMIX_TRIM_MIN_Q1...UPMIX_TRIM_MAX_Q1
    var invert = false

    var trimDB: Float { Float(trimQ1) / 2 }
    static func q1(fromDB db: Float) -> Int {
        min(max(Int((db * 2).rounded()), UPMIX_TRIM_MIN_Q1), UPMIX_TRIM_MAX_Q1)
    }
}

/// One complete upmixer profile: the v1 parameters plus the v2 sources,
/// activation counts, back-pair offset and routes. Defaults are the firmware's.
struct UpmixProfile: Equatable {
    var enabled = false
    var centerMode: Int = UPMIX_CENTER_MODE_ADAPTIVE       // 0/1/2
    var surroundMode: Int = UPMIX_SURROUND_MODE_ADAPTIVE   // 0/1/2
    var strengthPct: Float = 100.0        // 0..100 %
    var centerWidthPct: Float = 25.0      // 0..100 %
    var thresholdPct: Float = 30.0        // 0..95 %
    var attackMs: Float = 10.0            // 1..500 ms
    var releaseMs: Float = 100.0          // 5..2000 ms
    var detectorHpfHz: Float = 200.0      // 20..1000 Hz
    var surroundDelayMs: Float = 12.0     // 0..20 ms
    var surroundHpfHz: Float = 300.0      // 20..2000 Hz
    var surroundLpfHz: Float = 7000.0     // 1000..20000 Hz
    var decorrPct: Float = 90.0           // 0..100 %
    /// Presence bell gain; the device stores it in 0.5 dB steps.
    var presenceDB: Float = 0.0           // -12..+12 dB
    /// Source pair: input channels playing the roles of L (A) and R (B).
    var srcA: Int = 0
    var srcB: Int = 1
    /// Bit k = this profile serves 2(k+1) active input channels.
    var activeCounts: UInt8 = UPMIX_DEFAULT_ACTIVE_COUNTS
    var backOffsetMs: Float = UPMIX_DEFAULT_BACK_OFFSET
    var routes = [UpmixRoute](repeating: UpmixRoute(), count: UPMIX_NUM_GEN)

    /// Outputs any generated channel is routed to.
    var routedMask: UInt16 { routes.reduce(0) { $0 | $1.outMask } }

    /// Whether this profile serves `inputCount` active input channels.
    func serves(inputCount: Int) -> Bool {
        guard inputCount >= 2, inputCount <= 8, inputCount % 2 == 0 else { return false }
        return activeCounts & (UInt8(1) << ((inputCount / 2) - 1)) != 0
    }

    // MARK: Wire (UpmixConfigPacket, spec §7.3)

    /// Bytes 0..43 (FX.UPMIX_CONFIG and the bulk base section).
    var basePacket: Data {
        var d = Data(count: UPMIX_CONFIG_PACKET_SIZE)
        d[0] = enabled ? 1 : 0
        d[1] = UInt8(clamping: centerMode)
        d[2] = UInt8(clamping: surroundMode)
        d[3] = UInt8(bitPattern: Int8(clamping: Int((presenceDB * 2).rounded())))
        let floats = [strengthPct, centerWidthPct, thresholdPct, attackMs, releaseMs,
                      detectorHpfHz, surroundDelayMs, surroundHpfHz, surroundLpfHz, decorrPct]
        for (i, f) in floats.enumerated() { d.putFloat(f, at: 4 + 4 * i) }
        return d
    }

    /// Bytes 44..79 (FX.UPMIX_CONFIG_EXT and the bulk v2 section).
    var extPacket: Data {
        var d = Data(count: UPMIX_CONFIG_EXT_SIZE)
        d[0] = UInt8(clamping: srcA)
        d[1] = UInt8(clamping: srcB)
        d[2] = activeCounts & UPMIX_COUNTS_MASK
        d.putFloat(backOffsetMs, at: 4)
        for (g, r) in routes.prefix(UPMIX_NUM_GEN).enumerated() {
            let o = 8 + 4 * g
            d[o] = UInt8(r.outMask & 0xFF)
            d[o + 1] = UInt8(r.outMask >> 8)
            d[o + 2] = UInt8(bitPattern: Int8(clamping: r.trimQ1))
            d[o + 3] = r.invert ? UPMIX_ROUTE_INVERT : 0
        }
        return d
    }

    /// Decodes bytes 0..43 starting at `offset` of `d`.
    mutating func decodeBase(_ d: Data, at offset: Int = 0) {
        guard d.count >= offset + UPMIX_CONFIG_PACKET_SIZE else { return }
        let b = d.startIndex + offset
        enabled = d[b] != 0
        centerMode = Int(d[b + 1])
        surroundMode = Int(d[b + 2])
        presenceDB = Float(Int8(bitPattern: d[b + 3])) / 2
        func f(_ i: Int) -> Float { d.getFloat(at: offset + 4 + 4 * i) }
        strengthPct = f(0); centerWidthPct = f(1); thresholdPct = f(2); attackMs = f(3); releaseMs = f(4)
        detectorHpfHz = f(5); surroundDelayMs = f(6); surroundHpfHz = f(7); surroundLpfHz = f(8); decorrPct = f(9)
    }

    /// Decodes bytes 44..79 starting at `offset` of `d`.
    mutating func decodeExt(_ d: Data, at offset: Int = 0) {
        guard d.count >= offset + UPMIX_CONFIG_EXT_SIZE else { return }
        let b = d.startIndex + offset
        srcA = Int(d[b])
        srcB = Int(d[b + 1])
        activeCounts = d[b + 2] & UPMIX_COUNTS_MASK
        backOffsetMs = d.getFloat(at: offset + 4)
        for g in 0..<UPMIX_NUM_GEN {
            let o = b + 8 + 4 * g
            routes[g] = UpmixRoute(outMask: UInt16(d[o]) | (UInt16(d[o + 1]) << 8),
                                   trimQ1: Int(Int8(bitPattern: d[o + 2])),
                                   invert: d[o + 3] & UPMIX_ROUTE_INVERT != 0)
        }
    }

    /// One crosspoint as the v1 migration sees it.
    struct MigrationCrosspoint {
        var input: Int, output: Int, enabled: Bool, gainDB: Float, invert: Bool
    }

    /// Routes for a profile that came from a v1 configuration, derived from its
    /// matrix as the firmware derives them for an old slot (v2 spec §8.1): an
    /// output fed by exactly one of rows 0-4 gets that row's generated channel,
    /// with the crosspoint's gain as trim and its phase as polarity. Outputs fed
    /// by several of those rows stay on the matrix. The largest gain wins when a
    /// row feeds several outputs.
    static func migratedRoutes(from matrix: [MigrationCrosspoint], outputs: Int) -> [UpmixRoute] {
        var routes = [UpmixRoute](repeating: UpmixRoute(), count: UPMIX_NUM_GEN)
        var bestGain = [Float](repeating: -.infinity, count: UPMIX_NUM_GEN)
        for out in 0..<min(outputs, 16) {
            let feeds = matrix.filter { $0.output == out && $0.input < 5 && $0.enabled && $0.gainDB > -120 }
            guard feeds.count == 1, let cp = feeds.first else { continue }
            let g = cp.input
            routes[g].outMask |= UInt16(1) << out
            if cp.gainDB > bestGain[g] {
                bestGain[g] = cp.gainDB
                routes[g].trimQ1 = UpmixRoute.q1(fromDB: cp.gainDB)
                routes[g].invert = cp.invert
            }
        }
        return routes
    }

    /// The route payload for FX.UPMIX_ROUTE.
    static func routePacket(_ r: UpmixRoute) -> Data {
        Data([UInt8(r.outMask & 0xFF), UInt8(r.outMask >> 8),
              UInt8(bitPattern: Int8(clamping: r.trimQ1)), r.invert ? UPMIX_ROUTE_INVERT : 0])
    }
}

/// Stereo Upmixer v2 (wire V35): two profiles sharing one engine. Everything
/// lives here, enables included: the main window has no upmixer pill, and the
/// telemetry below is written by the shared poll timer at roughly 16 Hz while
/// the window is open, which on the view model re-rendered the whole app.
final class UpmixParameters: ObservableObject {
    @Published var profiles = [UpmixProfile](repeating: UpmixProfile(), count: UPMIX_NUM_PROFILES)

    /// The profile that runs for `inputCount` active inputs (spec §3.2): the
    /// lowest enabled one that serves the count, has a route and whose sources
    /// exist. Nil when the engine parks.
    func runningProfile(inputCount: Int) -> Int? {
        guard let p = profiles.indices.first(where: {
            profiles[$0].enabled && profiles[$0].serves(inputCount: inputCount)
        }) else { return nil }
        let pr = profiles[p]
        guard pr.routedMask != 0, pr.srcA < inputCount, pr.srcB < inputCount else { return nil }
        return p
    }

    /// True when both profiles are enabled and claim a common input count, so
    /// profile 1 never runs for that count.
    var countsOverlap: Bool {
        profiles[0].enabled && profiles[1].enabled
            && profiles[0].activeCounts & profiles[1].activeCounts != 0
    }

    var anyEnabled: Bool { profiles.contains { $0.enabled } }

    /// Live telemetry, its own object so a reading re-renders the status
    /// gauges alone (11 ms of whole-window layout a time otherwise).
    let telemetry = UpmixTelemetry()
    /// Set by the upmixer window while visible so the shared poll timer fetches
    /// UpmixStatus (~16 Hz); left false everywhere else to avoid the extra I/O.
    @Published var statusPolling: Bool = false
}

/// FX.UPMIX_STATUS (v2 spec §7.4), polled only while the upmixer window is
/// open. Observed only by the status pane inside its `LiveGraphHost`.
final class UpmixTelemetry: ObservableObject {
    @Published var active: Bool = false
    @Published var parkedReason: UInt8 = UPMIX_PARKED_DISABLED
    @Published var corr: Float = 0.0          // smoothed L/R correlation, -1..+1
    @Published var balance: Float = 0.0       // level balance, 0 (centred)..1
    @Published var centerGain: Float = 0.0    // live centre extraction gain, 0..1
    @Published var lsGain: Float = 0.0        // live Ls steering gain, 0..1
    @Published var rsGain: Float = 0.0        // live Rs steering gain, 0..1
    /// Profile running, fading or about to run; nil for none.
    @Published var activeProfile: Int? = nil
    /// Bit g: generated channel g passed 0 dBFS before its trim in the last second.
    @Published var genClip: UInt8 = 0
    /// Peak per generated channel, 0..1 (1 = 0 dBFS; can exceed 1 slightly).
    @Published var genPeak = [Float](repeating: 0, count: UPMIX_NUM_GEN)
}

/// Stereo Spatializer configuration (wire V36, SpatialConfigPacket). A value
/// type so the bulk parse, the preset file and the tests share one codec.
struct SpatialConfig: Equatable {
    var enabled = false
    var mode: Int = SPATIAL_MODE_WIDTH
    var pairMask: UInt8 = SPATIAL_DEFAULT_PAIRS
    var widthPct: Float = SPATIAL_DEFAULT_WIDTH
    var bassWidthPct: Float = SPATIAL_DEFAULT_BASS_WIDTH
    var shelfHz: Float = SPATIAL_DEFAULT_SHELF
    var spanDeg: Float = SPATIAL_DEFAULT_SPAN
    var attenDB: Float = SPATIAL_DEFAULT_ATTEN
    var midPct: Float = SPATIAL_DEFAULT_MID
    var trimDB: Float = SPATIAL_DEFAULT_TRIM

    var packet: Data {
        var d = Data(count: SPATIAL_CONFIG_SIZE)
        d[0] = enabled ? 1 : 0
        d[1] = UInt8(clamping: mode)
        d[2] = pairMask
        let floats = [widthPct, bassWidthPct, shelfHz, spanDeg, attenDB, midPct, trimDB]
        for (i, f) in floats.enumerated() { d.putFloat(f, at: 4 + 4 * i) }
        return d
    }

    /// Decodes a 32-byte packet at `offset`; an unknown mode from newer
    /// firmware reads as width with the stage off (spec §4).
    init(packet d: Data, at offset: Int = 0) {
        guard d.count >= offset + SPATIAL_CONFIG_SIZE else { return }
        let b = d.startIndex + offset
        let rawMode = Int(d[b + 1])
        enabled = d[b] != 0 && rawMode <= SPATIAL_MODE_XTC
        mode = rawMode <= SPATIAL_MODE_XTC ? rawMode : SPATIAL_MODE_WIDTH
        pairMask = d[b + 2]
        func f(_ i: Int) -> Float { d.getFloat(at: offset + 4 + 4 * i) }
        widthPct = f(0); bassWidthPct = f(1); shelfHz = f(2); spanDeg = f(3)
        attenDB = f(4); midPct = f(5); trimDB = f(6)
    }

    init() {}
}

/// Stereo Spatializer parameters. `spatialEnabled` stays on the view model.
final class SpatialParameters: ObservableObject {
    @Published var mode: Int = SPATIAL_MODE_WIDTH
    /// Bit p runs the stage on output pair p (outputs 2p / 2p+1).
    @Published var pairMask: UInt8 = SPATIAL_DEFAULT_PAIRS
    @Published var widthPct: Float = SPATIAL_DEFAULT_WIDTH
    @Published var bassWidthPct: Float = SPATIAL_DEFAULT_BASS_WIDTH
    @Published var shelfHz: Float = SPATIAL_DEFAULT_SHELF
    @Published var spanDeg: Float = SPATIAL_DEFAULT_SPAN
    @Published var attenDB: Float = SPATIAL_DEFAULT_ATTEN
    @Published var midPct: Float = SPATIAL_DEFAULT_MID
    @Published var trimDB: Float = SPATIAL_DEFAULT_TRIM

    func config(enabled: Bool) -> SpatialConfig {
        var c = SpatialConfig()
        c.enabled = enabled; c.mode = mode; c.pairMask = pairMask
        c.widthPct = widthPct; c.bassWidthPct = bassWidthPct; c.shelfHz = shelfHz
        c.spanDeg = spanDeg; c.attenDB = attenDB; c.midPct = midPct; c.trimDB = trimDB
        return c
    }

    func load(_ c: SpatialConfig) {
        mode = c.mode; pairMask = c.pairMask
        widthPct = c.widthPct; bassWidthPct = c.bassWidthPct; shelfHz = c.shelfHz
        spanDeg = c.spanDeg; attenDB = c.attenDB; midPct = c.midPct; trimDB = c.trimDB
    }
}

extension Data {
    /// Little-endian f32 at a byte offset from the start of the data.
    func getFloat(at offset: Int) -> Float {
        let b = startIndex + offset
        let bits = UInt32(self[b]) | UInt32(self[b + 1]) << 8 | UInt32(self[b + 2]) << 16 | UInt32(self[b + 3]) << 24
        return Float(bitPattern: bits)
    }

    mutating func putFloat(_ v: Float, at offset: Int) {
        let bits = v.bitPattern
        let b = startIndex + offset
        for i in 0..<4 { self[b + i] = UInt8((bits >> (8 * UInt32(i))) & 0xFF) }
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}
