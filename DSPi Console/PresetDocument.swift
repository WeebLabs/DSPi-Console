import Foundation

/// A complete DSP configuration saved to (or loaded from) a `.dspipreset` file.
/// The document covers what a firmware preset slot covers (bulk_params.h), so it
/// round-trips a device rather than just its EQ.
///
/// The layout is deliberately identical to the Windows console's schema 1, so a
/// file written on either platform opens on the other.  Two consequences of that
/// shape are worth knowing before editing this file:
///
///  - **Values are stored raw, as the firmware sees them.**  Filter types, masks
///    and pin numbers are wire values, not Swift enum names: the wire values are
///    the firmware's own and stay stable across app releases, whereas a renamed
///    Swift case would silently break every existing file.
///
///  - **Channels carry two identities.**  `channelId` is the Windows console's
///    channel numbering; `eqChannel` / `inputIndex` / `outputIndex` are this
///    app's V16 unified numbering.  This app reads its own fields when they are
///    present and falls back to `channelId`, which is what a Windows-written
///    file carries.  See `PresetChannelRef`.
///
/// Fields this app adds on top of the shared schema are additive and optional:
/// a JSON reader ignores keys it doesn't know, so adding them keeps the file
/// readable on Windows.  They are marked "additive" below.
struct PresetDocument: Codable {

    /// Bumped only when the layout changes in a way an older reader would get
    /// wrong.  Readers reject a document from the future rather than guessing at
    /// blocks they can't see - the same rule the Windows reader applies.
    static let currentSchemaVersion = 1

    static let fileExtension = "dspipreset"

    var schemaVersion: Int = currentSchemaVersion
    var meta = Meta()
    var global = GlobalBlock()
    var loudness = LoudnessBlock()
    /// Absent when the source device had no tone controls (pre-V40).  Additive.
    var tone: ToneBlock?
    var crossfeed = CrossfeedBlock()
    var leveller = LevellerBlock()
    /// Absent when the source device had no psychoacoustic bass (pre-V23).
    var psybass: PsybassBlock?
    /// Absent when the source device had no upmixer (pre-V25 / RP2040).
    var upmix: UpmixBlock?
    /// Absent when the source device had no subharmonic synthesizer (pre-V29).
    var subharm: SubharmBlock?
    /// Absent when the source device had no tube modeller (pre-V31).  Additive.
    var tube: TubeBlock?
    /// Absent when the source device had no spatializer (pre-V36).  Additive.
    var spatial: SpatialBlock?
    /// AC-3 / DTS decode settings; absent before V37.  Additive.  They follow
    /// output_config_mode on the device, so they apply with the hardware IO.
    var decode: DecodeBlock?
    var channels: [ChannelBlock] = []
    var matrix: [CrosspointBlock] = []
    /// Physical wiring.  Applied only when the user opts in on import, since
    /// GPIO assignments belong to a board rather than to a listening setup.
    var io = IoBlock()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.value(.schemaVersion, 0)
        meta = c.value(.meta, Meta())
        global = c.value(.global, GlobalBlock())
        loudness = c.value(.loudness, LoudnessBlock())
        tone = c.value(.tone, nil)
        crossfeed = c.value(.crossfeed, CrossfeedBlock())
        leveller = c.value(.leveller, LevellerBlock())
        psybass = c.value(.psybass, nil)
        upmix = c.value(.upmix, nil)
        subharm = c.value(.subharm, nil)
        tube = c.value(.tube, nil)
        spatial = c.value(.spatial, nil)
        decode = c.value(.decode, nil)
        channels = c.value(.channels, [])
        matrix = c.value(.matrix, [])
        io = c.value(.io, IoBlock())
    }

    // MARK: - Meta

    /// Provenance.  Informational only - nothing here gates an import, but a
    /// mismatch is worth telling the user about.
    struct Meta: Codable {
        var name: String?
        /// ISO-8601 UTC timestamp.  Held as a string rather than a `Date` so the
        /// encoding does not depend on a coding strategy: the Windows writer
        /// emits a `DateTimeOffset` with fractional seconds, which the strict
        /// ISO-8601 date decoders reject.
        var savedUtc: String = ""
        var appVersion: String?
        var platform: String?            // "RP2040" / "RP2350"
        var firmwareVersion: String?
        var wireFormatVersion: Int = 0
        var inputChannelCount: Int = 0
        var outputChannelCount: Int = 0
        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.value(.name, nil)
            savedUtc = c.value(.savedUtc, "")
            appVersion = c.value(.appVersion, nil)
            platform = c.value(.platform, nil)
            firmwareVersion = c.value(.firmwareVersion, nil)
            wireFormatVersion = c.value(.wireFormatVersion, 0)
            inputChannelCount = c.value(.inputChannelCount, 0)
            outputChannelCount = c.value(.outputChannelCount, 0)
        }
    }

    // MARK: - Global

    struct GlobalBlock: Codable {
        /// Per-input preamp trim, indexed by wire input 0..7.
        var inputPreampsDb: [Float] = Array(repeating: 0, count: MAX_MATRIX_INPUTS)
        var bypass = false
        /// A device setting: kept for the record, never applied from a document.
        var masterVolumeDb: Float = 0
        /// The user/listening volume the firmware restores with a preset.
        var userVolumeDb: Float = 0
        /// Wire InputSource value (0=USB, 1=S/PDIF, 2=I2S, 3=ADAT, 4-6=S/PDIF 2-4).
        /// A listening choice rather than wiring, so it travels with the audio
        /// settings and not with the IO block.
        var inputSource: Int = INPUT_SOURCE_USB
        var lgSoundSyncEnabled = false
        /// Which adjacent input pairs share EQ (pairs 0..3).  All a file from before
        /// `links` can say, and still written for apps that read only this.
        var inputPairLinked: [Bool] = Array(repeating: false, count: Self.inputPairCount)
        static let inputPairCount = MAX_MATRIX_INPUTS / 2
        /// additive: the preset's channel links.  nil in files older than linking.
        var links: [LinkBlock]?
        /// additive: PresetRecall bits.  Only a restore of a whole device uses them.
        var recall: Int?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            inputPreampsDb = c.value(.inputPreampsDb, Array(repeating: 0, count: MAX_MATRIX_INPUTS))
            bypass = c.value(.bypass, false)
            masterVolumeDb = c.value(.masterVolumeDb, 0)
            userVolumeDb = c.value(.userVolumeDb, 0)
            inputSource = c.value(.inputSource, INPUT_SOURCE_USB)
            lgSoundSyncEnabled = c.value(.lgSoundSyncEnabled, false)
            inputPairLinked = c.value(.inputPairLinked, Array(repeating: false, count: Self.inputPairCount))
            links = c.value(.links, nil)
            recall = c.value(.recall, nil)
        }
    }

    /// One channel link.  Exactly one of `inputs` and `outputs` is filled.
    struct LinkBlock: Codable, Equatable {
        var name = ""
        var inputs: [Int] = []
        var outputs: [Int] = []
        var eq = false
        /// Linked EQ bands, 0-based; empty without `eq`.
        var eqBands: [Int] = []
        var crossover = false
        var gain = false
        var mute = false
        var delay = false
        var keepGainDifferences = false
        var keepDelayDifferences = false

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.value(.name, "")
            inputs = c.value(.inputs, [])
            outputs = c.value(.outputs, [])
            eq = c.value(.eq, false)
            eqBands = c.value(.eqBands, [])
            crossover = c.value(.crossover, false)
            gain = c.value(.gain, false)
            mute = c.value(.mute, false)
            delay = c.value(.delay, false)
            keepGainDifferences = c.value(.keepGainDifferences, false)
            keepDelayDifferences = c.value(.keepDelayDifferences, false)
        }

        init(_ link: ChannelLink, inputCount: Int) {
            name = link.name
            inputs = link.list.filter { $0 < inputCount }
            outputs = link.list.filter { $0 >= inputCount }.map { $0 - inputCount }
            eq = link.settings.contains(.eq)
            eqBands = csTargetList(link.eqBands)
            crossover = link.settings.contains(.crossover)
            gain = link.settings.contains(.gain)
            mute = link.settings.contains(.mute)
            delay = link.settings.contains(.delay)
            keepGainDifferences = link.keep.contains(.gain)
            keepDelayDifferences = link.keep.contains(.delay)
        }

        /// The link on a device with these channels.  Inactive when fewer than two remain.
        func link(inputCount: Int, outputCount: Int) -> ChannelLink {
            var link = ChannelLink()
            link.name = csTruncated(name, bytes: ChannelLink.nameSize - 1)
            let ins = inputs.filter { (0..<inputCount).contains($0) }
            let outs = outputs.filter { (0..<outputCount).contains($0) }.map { $0 + inputCount }
            link.channels = csTargetMask(ins.isEmpty ? outs : ins)
            if eq { link.settings.insert(.eq); link.eqBands = csTargetMask(eqBands) & ChannelLink.allBands }
            if crossover { link.settings.insert(.crossover) }
            if gain { link.settings.insert(.gain) }
            if mute { link.settings.insert(.mute) }
            if delay { link.settings.insert(.delay) }
            if keepGainDifferences { link.keep.insert(.gain) }
            if keepDelayDifferences { link.keep.insert(.delay) }
            if !ins.isEmpty { link.settings.formIntersection(.inputs) }
            link.tidy()
            return link
        }
    }

    /// The links this document describes, for a device with these channels.
    /// A file from before `links` knows only input pairs, so the output links of
    /// `current` stay.  Without `current` there are none.
    func linkTable(inputCount: Int, outputCount: Int, keeping current: ChannelLinkTable? = nil) -> ChannelLinkTable {
        var table = ChannelLinkTable()
        guard let blocks = global.links else {
            if let current {
                let inputs = csTargetMask(Array(0..<inputCount))
                for i in current.active where current[i].channels & inputs == 0 { table[i] = current[i] }
            }
            for (pair, linked) in global.inputPairLinked.enumerated() where linked && 2 * pair + 1 < inputCount {
                guard let i = table.freeIndex else { break }
                table[i] = table.starting(csTargetMask([2 * pair, 2 * pair + 1]), input: true)
            }
            return table
        }
        for block in blocks {
            let link = block.link(inputCount: inputCount, outputCount: outputCount)
            guard link.isActive, let i = table.freeIndex, table.conflicts(link, at: i).links.isEmpty else { continue }
            table[i] = link
        }
        return table
    }

    // MARK: - Feature blocks

    struct LoudnessBlock: Codable {
        var enabled = false
        var refSpl: Float = 83
        var intensityPct: Float = 100
        var outputMask: Int = Int(LOUDNESS_DEFAULT_OUTPUT_MASK)
        var trebleEnabled = true

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            refSpl = c.value(.refSpl, 83)
            intensityPct = c.value(.intensityPct, 100)
            outputMask = c.value(.outputMask, Int(LOUDNESS_DEFAULT_OUTPUT_MASK))
            trebleEnabled = c.value(.trebleEnabled, true)
        }
    }

    struct ToneBlock: Codable, Equatable {
        var enabled = true
        var mode: Int = 0
        var bassDb: Float = 0
        var trebleDb: Float = 0
        var tiltDb: Float = 0
        var outputMask: Int = Int(TONE_DEFAULT_OUTPUT_MASK)

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, true)
            mode = c.value(.mode, 0)
            bassDb = c.value(.bassDb, 0)
            trebleDb = c.value(.trebleDb, 0)
            tiltDb = c.value(.tiltDb, 0)
            outputMask = c.value(.outputMask, Int(TONE_DEFAULT_OUTPUT_MASK))
        }
    }

    struct CrossfeedBlock: Codable {
        var enabled = false
        var preset: Int = 0
        var freqHz: Float = 700
        var feedDb: Float = 4.5
        var itd = true
        var outputPairMask: Int = Int(CROSSFEED_DEFAULT_OUTPUT_MASK)

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            preset = c.value(.preset, 0)
            freqHz = c.value(.freqHz, 700)
            feedDb = c.value(.feedDb, 4.5)
            itd = c.value(.itd, true)
            outputPairMask = c.value(.outputPairMask, Int(CROSSFEED_DEFAULT_OUTPUT_MASK))
        }
    }

    struct LevellerBlock: Codable {
        var enabled = false
        var speed: Int = 0              // 0=Slow, 1=Medium, 2=Fast
        var lookahead = true
        var amountPct: Float = 50
        var maxGainDb: Float = 15
        var gateDb: Float = -96
        var detectorMask: Int = 0xFF
        var applyMask: Int = 0xFF

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            speed = c.value(.speed, 0)
            lookahead = c.value(.lookahead, true)
            amountPct = c.value(.amountPct, 50)
            maxGainDb = c.value(.maxGainDb, 15)
            gateDb = c.value(.gateDb, -96)
            detectorMask = c.value(.detectorMask, 0xFF)
            applyMask = c.value(.applyMask, 0xFF)
        }
    }

    struct PsybassBlock: Codable {
        var enabled = false
        var cutoffHz: Float = 80
        var harmonicsDb: Float = 0
        var driveDb: Float = 6
        var characterPct: Float = 50
        var originalDb: Float = 0
        var outputMask: Int = Int(PSYBASS_DEFAULT_OUTPUT_MASK)

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            cutoffHz = c.value(.cutoffHz, 80)
            harmonicsDb = c.value(.harmonicsDb, 0)
            driveDb = c.value(.driveDb, 6)
            characterPct = c.value(.characterPct, 50)
            originalDb = c.value(.originalDb, 0)
            outputMask = c.value(.outputMask, Int(PSYBASS_DEFAULT_OUTPUT_MASK))
        }
    }

    /// The V30 fields default to the firmware's own V36-slot defaults, so a
    /// document written by a V29 console (or by the Windows console) restores a
    /// two-band setup rather than an arbitrary one.  `solo` is absent by design:
    /// it is runtime-only and no saved configuration may switch program off.
    struct SubharmBlock: Codable {
        var enabled = false
        var lowDb: Float = 0
        var highDb: Float = 0
        var topDb: Float = SUBHARM_LEVEL_MIN
        var boostDb: Float = 0
        var outputMask: Int = Int(SUBHARM_DEFAULT_OUTPUT_MASK)
        var selectMode: Int = SUBHARM_SELECT_ALL
        var selectDepthPct: Float = 100
        var selectHoldMs: Float = 150
        var ceilingDb: Float = 0
        var linkPairs = true

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            lowDb = c.value(.lowDb, 0)
            highDb = c.value(.highDb, 0)
            topDb = c.value(.topDb, SUBHARM_LEVEL_MIN)
            boostDb = c.value(.boostDb, 0)
            outputMask = c.value(.outputMask, Int(SUBHARM_DEFAULT_OUTPUT_MASK))
            selectMode = c.value(.selectMode, SUBHARM_SELECT_ALL)
            selectDepthPct = c.value(.selectDepthPct, 100)
            selectHoldMs = c.value(.selectHoldMs, 150)
            ceilingDb = c.value(.ceilingDb, 0)
            linkPairs = c.value(.linkPairs, true)
        }
    }

    /// Every value is stored as the firmware holds it, the four character knobs
    /// included, so a file saved on a tube type restores that exact sound even if
    /// a later firmware retunes the row.  Defaults are the firmware's factory
    /// values (the 12AX7 row).
    struct TubeBlock: Codable {
        var enabled = false
        var outputMask: Int = Int(TUBE_DEFAULT_OUTPUT_MASK)
        var tubeType: Int = TUBE_DEFAULT_TUBE_TYPE
        var driveDb: Float = TUBE_DEFAULT_DRIVE_DB
        var biasPct: Float = TUBE_DEFAULT_BIAS_PCT
        var asymDb: Float = TUBE_DEFAULT_ASYM_DB
        var hardnessPct: Float = TUBE_DEFAULT_HARDNESS_PCT
        var sagPct: Float = TUBE_DEFAULT_SAG_PCT
        var rectifier: Int = TUBE_DEFAULT_RECTIFIER
        var xfmrEnabled = TUBE_DEFAULT_XFMR_ENABLED
        var xfmrDamping: Float = TUBE_DEFAULT_XFMR_DAMPING
        var xfmrResHz: Float = TUBE_DEFAULT_XFMR_RES_HZ
        var mixPct: Float = TUBE_DEFAULT_MIX_PCT
        var trimDb: Float = TUBE_DEFAULT_TRIM_DB

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            outputMask = c.value(.outputMask, Int(TUBE_DEFAULT_OUTPUT_MASK))
            tubeType = c.value(.tubeType, TUBE_DEFAULT_TUBE_TYPE)
            driveDb = c.value(.driveDb, TUBE_DEFAULT_DRIVE_DB)
            biasPct = c.value(.biasPct, TUBE_DEFAULT_BIAS_PCT)
            asymDb = c.value(.asymDb, TUBE_DEFAULT_ASYM_DB)
            hardnessPct = c.value(.hardnessPct, TUBE_DEFAULT_HARDNESS_PCT)
            sagPct = c.value(.sagPct, TUBE_DEFAULT_SAG_PCT)
            rectifier = c.value(.rectifier, TUBE_DEFAULT_RECTIFIER)
            xfmrEnabled = c.value(.xfmrEnabled, TUBE_DEFAULT_XFMR_ENABLED)
            xfmrDamping = c.value(.xfmrDamping, TUBE_DEFAULT_XFMR_DAMPING)
            xfmrResHz = c.value(.xfmrResHz, TUBE_DEFAULT_XFMR_RES_HZ)
            mixPct = c.value(.mixPct, TUBE_DEFAULT_MIX_PCT)
            trimDb = c.value(.trimDb, TUBE_DEFAULT_TRIM_DB)
        }
    }

    /// The upmixer.  The top level is profile 0 and keeps the shared schema's
    /// keys; the v2 fields (sources, counts, back offset, routes) and profile 1
    /// are additive.  A document without `routes` comes from a v1 device and is
    /// migrated from its matrix on apply, as the firmware migrates old slots.
    struct UpmixBlock: Codable {
        var enabled = false
        var centerMode: Int = UPMIX_CENTER_MODE_ADAPTIVE
        var surroundMode: Int = UPMIX_SURROUND_MODE_ADAPTIVE
        var strengthPct: Float = 100
        var centerWidthPct: Float = 25
        var thresholdPct: Float = 30
        var attackMs: Float = 10
        var releaseMs: Float = 100
        var detectorHpfHz: Float = 200
        var surroundDelayMs: Float = 12
        var surroundHpfHz: Float = 300
        var surroundLpfHz: Float = 7000
        var decorrPct: Float = 90
        var presenceDb: Float = 0
        /// Additive (v2).
        var sourceA: Int?
        var sourceB: Int?
        var activeCounts: Int?
        var backOffsetMs: Float?
        var routes: [UpmixRouteBlock]?
        /// Additive (v2): profiles after the first, each without its own
        /// `additionalProfiles`.
        var additionalProfiles: [UpmixBlock]?

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            centerMode = c.value(.centerMode, UPMIX_CENTER_MODE_ADAPTIVE)
            surroundMode = c.value(.surroundMode, UPMIX_SURROUND_MODE_ADAPTIVE)
            strengthPct = c.value(.strengthPct, 100)
            centerWidthPct = c.value(.centerWidthPct, 25)
            thresholdPct = c.value(.thresholdPct, 30)
            attackMs = c.value(.attackMs, 10)
            releaseMs = c.value(.releaseMs, 100)
            detectorHpfHz = c.value(.detectorHpfHz, 200)
            surroundDelayMs = c.value(.surroundDelayMs, 12)
            surroundHpfHz = c.value(.surroundHpfHz, 300)
            surroundLpfHz = c.value(.surroundLpfHz, 7000)
            decorrPct = c.value(.decorrPct, 90)
            presenceDb = c.value(.presenceDb, 0)
            sourceA = c.value(.sourceA, nil)
            sourceB = c.value(.sourceB, nil)
            activeCounts = c.value(.activeCounts, nil)
            backOffsetMs = c.value(.backOffsetMs, nil)
            routes = c.value(.routes, nil)
            additionalProfiles = c.value(.additionalProfiles, nil)
        }

        init(_ p: UpmixProfile) {
            enabled = p.enabled
            centerMode = p.centerMode
            surroundMode = p.surroundMode
            strengthPct = p.strengthPct
            centerWidthPct = p.centerWidthPct
            thresholdPct = p.thresholdPct
            attackMs = p.attackMs
            releaseMs = p.releaseMs
            detectorHpfHz = p.detectorHpfHz
            surroundDelayMs = p.surroundDelayMs
            surroundHpfHz = p.surroundHpfHz
            surroundLpfHz = p.surroundLpfHz
            decorrPct = p.decorrPct
            presenceDb = p.presenceDB
            sourceA = p.srcA
            sourceB = p.srcB
            activeCounts = Int(p.activeCounts)
            backOffsetMs = p.backOffsetMs
            routes = p.routes.map(UpmixRouteBlock.init)
        }

        /// The profile this block describes.  v1 fields left out keep their
        /// defaults; routes left out come back empty (see `isV1`).
        var profile: UpmixProfile {
            var p = UpmixProfile()
            p.enabled = enabled
            p.centerMode = centerMode
            p.surroundMode = surroundMode
            p.strengthPct = strengthPct
            p.centerWidthPct = centerWidthPct
            p.thresholdPct = thresholdPct
            p.attackMs = attackMs
            p.releaseMs = releaseMs
            p.detectorHpfHz = detectorHpfHz
            p.surroundDelayMs = surroundDelayMs
            p.surroundHpfHz = surroundHpfHz
            p.surroundLpfHz = surroundLpfHz
            p.decorrPct = decorrPct
            p.presenceDB = presenceDb
            if let a = sourceA { p.srcA = min(max(a, 0), MAX_MATRIX_INPUTS - 1) }
            if let b = sourceB { p.srcB = min(max(b, 0), MAX_MATRIX_INPUTS - 1) }
            if let m = activeCounts { p.activeCounts = UInt8(truncatingIfNeeded: m) & UPMIX_COUNTS_MASK }
            if let o = backOffsetMs { p.backOffsetMs = o }
            for (g, r) in (routes ?? []).prefix(UPMIX_NUM_GEN).enumerated() { p.routes[g] = r.route }
            return p
        }

        /// Written by a v1 device, which routed through the matrix.
        var isV1: Bool { routes == nil }
    }

    struct UpmixRouteBlock: Codable {
        var outputMask: Int = 0
        var trimDb: Float = 0
        var invert = false

        init(_ r: UpmixRoute) {
            outputMask = Int(r.outMask)
            trimDb = r.trimDB
            invert = r.invert
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            outputMask = c.value(.outputMask, 0)
            trimDb = c.value(.trimDb, 0)
            invert = c.value(.invert, false)
        }

        var route: UpmixRoute {
            UpmixRoute(outMask: UInt16(truncatingIfNeeded: outputMask), trimQ1: UpmixRoute.q1(fromDB: trimDb), invert: invert)
        }
    }

    /// AC-3 / DTS decode settings.  Additive.
    struct DecodeBlock: Codable, Equatable {
        var enabled = true
        /// 0 off, 1 full, 2 half (AC-3 only).
        var drcMode: Int = Int(DECODE_DRC_FULL)
        /// 0 ignore, 1 apply.
        var dialnormMode: Int = Int(DECODE_DIALNORM_APPLY)

        init(_ c: DecodeConfig) {
            enabled = c.enabled; drcMode = Int(c.drcMode); dialnormMode = Int(c.dialnormMode)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, true)
            drcMode = c.value(.drcMode, Int(DECODE_DRC_FULL))
            dialnormMode = c.value(.dialnormMode, Int(DECODE_DIALNORM_APPLY))
        }

        /// Out-of-range values take the defaults, as the firmware does.
        var config: DecodeConfig {
            var c = DecodeConfig()
            c.enabled = enabled
            if (0...Int(DECODE_DRC_HALF)).contains(drcMode) { c.drcMode = UInt8(drcMode) }
            if (0...Int(DECODE_DIALNORM_APPLY)).contains(dialnormMode) { c.dialnormMode = UInt8(dialnormMode) }
            return c
        }
    }

    /// The stereo spatializer.  Additive.
    struct SpatialBlock: Codable {
        var enabled = false
        var mode: Int = SPATIAL_MODE_WIDTH
        var pairMask: Int = Int(SPATIAL_DEFAULT_PAIRS)
        var widthPct: Float = SPATIAL_DEFAULT_WIDTH
        var bassWidthPct: Float = SPATIAL_DEFAULT_BASS_WIDTH
        var shelfHz: Float = SPATIAL_DEFAULT_SHELF
        var spanDeg: Float = SPATIAL_DEFAULT_SPAN
        var attenDb: Float = SPATIAL_DEFAULT_ATTEN
        var midPct: Float = SPATIAL_DEFAULT_MID
        var trimDb: Float = SPATIAL_DEFAULT_TRIM

        init(_ c: SpatialConfig) {
            enabled = c.enabled; mode = c.mode; pairMask = Int(c.pairMask)
            widthPct = c.widthPct; bassWidthPct = c.bassWidthPct; shelfHz = c.shelfHz
            spanDeg = c.spanDeg; attenDb = c.attenDB; midPct = c.midPct; trimDb = c.trimDB
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            mode = c.value(.mode, SPATIAL_MODE_WIDTH)
            pairMask = c.value(.pairMask, Int(SPATIAL_DEFAULT_PAIRS))
            widthPct = c.value(.widthPct, SPATIAL_DEFAULT_WIDTH)
            bassWidthPct = c.value(.bassWidthPct, SPATIAL_DEFAULT_BASS_WIDTH)
            shelfHz = c.value(.shelfHz, SPATIAL_DEFAULT_SHELF)
            spanDeg = c.value(.spanDeg, SPATIAL_DEFAULT_SPAN)
            attenDb = c.value(.attenDb, SPATIAL_DEFAULT_ATTEN)
            midPct = c.value(.midPct, SPATIAL_DEFAULT_MID)
            trimDb = c.value(.trimDb, SPATIAL_DEFAULT_TRIM)
        }

        /// Values out of range are clamped as the firmware clamps them; an
        /// unknown mode loads as width with the stage off.
        var config: SpatialConfig {
            var c = SpatialConfig()
            let known = mode == SPATIAL_MODE_WIDTH || mode == SPATIAL_MODE_XTC
            c.enabled = enabled && known
            c.mode = known ? mode : SPATIAL_MODE_WIDTH
            c.pairMask = UInt8(truncatingIfNeeded: pairMask)
            c.widthPct = widthPct.clamped(to: SPATIAL_WIDTH_RANGE)
            c.bassWidthPct = bassWidthPct.clamped(to: SPATIAL_WIDTH_RANGE)
            c.shelfHz = shelfHz.clamped(to: SPATIAL_SHELF_RANGE)
            c.spanDeg = spanDeg.clamped(to: SPATIAL_SPAN_RANGE)
            c.attenDB = attenDb.clamped(to: SPATIAL_ATTEN_RANGE)
            c.midPct = midPct.clamped(to: SPATIAL_MID_RANGE)
            c.trimDB = trimDb.clamped(to: SPATIAL_TRIM_RANGE)
            return c
        }
    }

    // MARK: - Channels

    /// One channel's full state.
    struct ChannelBlock: Codable {
        /// The Windows console's channel id, written for cross-platform reading.
        /// `eqChannel` is this app's own numbering and wins when present.
        var channelId: Int = 0
        var name: String = ""
        var isOutput = false

        /// additive: this app's V16 unified EQ channel, and the input/output
        /// index behind it.  Written so a document survives a future channel-id
        /// change on either side, and read in preference to `channelId`.
        var eqChannel: Int?
        var inputIndex: Int?
        var outputIndex: Int?

        /// Pre-matrix channel delay (ROUTE.CHANNEL_DELAY).
        var delayMs: Float = 0

        /// Output channels only.
        var gainDb: Float = 0
        var muted = false
        var enabled = true
        /// additive: post-matrix output delay (ROUTE.OUTPUT_DELAY), which is a
        /// separate value from `delayMs` and which the Windows document omits.
        var outputDelayMs: Float?
        /// additive: this output's limiter (V32+).  Absent on inputs and when
        /// the source device had no limiter, which leaves the device's alone.
        /// Applied with the hardware I/O option, as the firmware keeps it with
        /// the output configuration.
        var limiter: LimiterBlock?

        var eq: [BandBlock] = []
        /// Crossover bands 0..3.  Empty for inputs and for pre-V11 sources.
        var crossover: [BandBlock] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            channelId = c.value(.channelId, 0)
            name = c.value(.name, "")
            isOutput = c.value(.isOutput, false)
            eqChannel = c.value(.eqChannel, nil)
            inputIndex = c.value(.inputIndex, nil)
            outputIndex = c.value(.outputIndex, nil)
            delayMs = c.value(.delayMs, 0)
            gainDb = c.value(.gainDb, 0)
            muted = c.value(.muted, false)
            enabled = c.value(.enabled, true)
            outputDelayMs = c.value(.outputDelayMs, nil)
            limiter = c.value(.limiter, nil)
            eq = c.value(.eq, [])
            crossover = c.value(.crossover, [])
        }
    }

    /// One output's limiter, as the firmware holds it.  Defaults are the
    /// firmware's factory values.
    struct LimiterBlock: Codable, Equatable {
        var enabled = false
        var thresholdDb: Float = LIMITER_DEFAULT_THRESHOLD_DB
        var releaseMs: Float = LIMITER_DEFAULT_RELEASE_MS
        /// 0 = unlinked, 1..4.
        var linkGroup: Int = 0

        init() {}

        init(_ s: LimiterOutputSettings) {
            enabled = s.enabled
            thresholdDb = s.thresholdDB
            releaseMs = s.releaseMs
            linkGroup = s.linkGroup
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            thresholdDb = c.value(.thresholdDb, LIMITER_DEFAULT_THRESHOLD_DB)
            releaseMs = c.value(.releaseMs, LIMITER_DEFAULT_RELEASE_MS)
            linkGroup = c.value(.linkGroup, 0)
        }
    }

    /// One filter band.  Field meanings follow the wire encoding, including the
    /// Linkwitz Transform's reuse of them (`freqHz` = f0, `q` = Q0, `gain` = fp
    /// in Hz, `qp` = target pole Q).
    struct BandBlock: Codable {
        var type: Int = 0               // wire FilterType value
        var freqHz: Float = 1000
        var q: Float = 0.707
        var gain: Float = 0
        var qp: Float = FilterParams.defaultQp
        var bypass = false

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = c.value(.type, 0)
            freqHz = c.value(.freqHz, 1000)
            q = c.value(.q, 0.707)
            gain = c.value(.gain, 0)
            qp = c.value(.qp, FilterParams.defaultQp)
            bypass = c.value(.bypass, false)
        }

        init(_ p: FilterParams) {
            type = p.type.rawValue
            freqHz = p.freq
            q = p.q
            gain = p.gain
            qp = p.qp
            bypass = p.bypass
        }

        /// Back to app parameters.  An unknown wire type (a band from newer
        /// firmware) becomes flat rather than an arbitrary shape.
        var filterParams: FilterParams {
            var p = FilterParams(type: FilterType(rawValue: type) ?? .flat)
            p.freq = freqHz
            p.q = q
            p.gain = gain
            p.qp = qp
            p.bypass = bypass
            return p
        }
    }

    struct CrosspointBlock: Codable {
        var input: Int = 0
        var output: Int = 0
        var enabled = false
        var invert = false
        var gainDb: Float = 0

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            input = c.value(.input, 0)
            output = c.value(.output, 0)
            enabled = c.value(.enabled, false)
            invert = c.value(.invert, false)
            gainDb = c.value(.gainDb, 0)
        }
    }

    // MARK: - Physical IO

    /// GPIO assignments, clocking, and the optical/serial input wiring.  Kept in
    /// its own block because it describes a board, not a listening setup - the
    /// same split the firmware makes with output_config_mode.
    struct IoBlock: Codable, Equatable {
        /// Without the DAC mute, which is the board's and never a preset's.
        var sharedWiring: IoBlock { var io = self; io.dacHwMute = nil; return io }

        /// By slot.  Documents from before PWM carry a fifth entry, the removed
        /// PDM pin (third on RP2040, after its two slots); readers take one per slot.
        var outputPins: [UInt8] = OUTPUT_PIN_DEFAULTS
        var outputSlotTypes: [UInt8] = [0, 0, 0, 0]     // 0=S/PDIF, 1=I2S, 2=PWM
        /// additive: PWM right pins and levels by slot.  When absent, the device's are kept.
        var outputPinsR: [UInt8]?
        var pwmLevels: [UInt8]?
        /// additive: the main output switch (RP2350 only) and the number of slots
        /// in use (firmware 1.1.7).  When absent, the device's are kept.
        var outputsEnabled: Bool?
        var outputSlotCount: Int?

        var i2sBckPin: UInt8 = 14
        var mckEnabled = false
        var mckPin: UInt8 = 13
        var mckMultiplier: Int = 128
        var i2sClockMode: UInt8 = 0                     // 0=master, 1=slave
        var i2sClockPinMode: UInt8 = 0                  // 0=unified, 1=split
        var i2sBckPinSlave: UInt8 = 26

        /// S/PDIF RX GPIOs for inputs 1..3 (index 0 is the primary).  Three
        /// entries, matching the shared schema; the fourth input's pin lives in
        /// `spdifRxPin4` so a reader that indexes this array by its own fixed
        /// length can't walk off the end.
        var spdifRxPins: [UInt8] = Array(SPDIF_RX_PIN_DEFAULTS.prefix(3))
        /// additive: GPIO for the fourth S/PDIF input, which the shared schema
        /// predates.
        var spdifRxPin4: UInt8?
        /// Enable mask for the optional S/PDIF inputs: bit 0 = input 2, bit 1 =
        /// input 3, bit 2 = input 4.  Bit 2 is additive - a reader that only
        /// knows two optional inputs simply ignores it.
        var spdifEnabledExt: UInt8 = 0
        /// additive: the S/PDIF input block switch and count (firmware 1.1.7).
        /// When absent, the block is on and the count is the highest input
        /// `spdifEnabledExt` enables, the same migration the firmware applies.
        var spdifInputEnabled: Bool?
        var spdifInputCount: Int?

        /// I2S RX data GPIOs for pairs 0..3.
        var i2sRxPins: [UInt8] = I2S_RX_PIN_DEFAULTS
        var i2sInputChannels: Int = 2
        var i2sInputRateHz: UInt32 = 48000
        /// additive: the I2S input block switch (firmware 1.1.7).  When absent,
        /// it is on only if the document selects I2S as the input source.
        var i2sInputEnabled: Bool?

        var adatEnabled = false
        var adatPin: UInt8 = ADAT_PIN_DEFAULT
        var adatInputEnabled = false
        var adatInputPin: UInt8 = ADAT_INPUT_PIN_UNSET
        var adatInputClockMode: UInt8 = 0

        var dacHwMute: DacHwMuteBlock?

        /// The S/PDIF block switch, from the additive field or its migration.
        var resolvedSpdifEnabled: Bool { spdifInputEnabled ?? true }

        /// The S/PDIF block count, 1..4, from the additive field or, for an
        /// older document, the highest input the enable mask names.  A sparse
        /// mask (only input 3) becomes count 3: inputs are never renumbered.
        var resolvedSpdifCount: Int {
            if let n = spdifInputCount { return max(1, min(n, SPDIF_RX_NUM_INPUTS)) }
            let mask = spdifEnabledExt & 0x07
            return mask == 0 ? 1 : 1 + (8 - mask.leadingZeroBitCount)
        }

        /// The I2S block switch, from the additive field or its migration.
        func resolvedI2sEnabled(inputSource: Int) -> Bool {
            i2sInputEnabled ?? (inputSource == INPUT_SOURCE_I2S)
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            outputPins = c.value(.outputPins, OUTPUT_PIN_DEFAULTS)
            outputSlotTypes = c.value(.outputSlotTypes, [0, 0, 0, 0])
            outputPinsR = c.value(.outputPinsR, nil)
            pwmLevels = c.value(.pwmLevels, nil)
            outputsEnabled = c.value(.outputsEnabled, nil)
            outputSlotCount = c.value(.outputSlotCount, nil)
            i2sBckPin = c.value(.i2sBckPin, 14)
            mckEnabled = c.value(.mckEnabled, false)
            mckPin = c.value(.mckPin, 13)
            mckMultiplier = c.value(.mckMultiplier, 128)
            i2sClockMode = c.value(.i2sClockMode, 0)
            i2sClockPinMode = c.value(.i2sClockPinMode, 0)
            i2sBckPinSlave = c.value(.i2sBckPinSlave, 26)
            spdifRxPins = c.value(.spdifRxPins, Array(SPDIF_RX_PIN_DEFAULTS.prefix(3)))
            spdifRxPin4 = c.value(.spdifRxPin4, nil)
            spdifEnabledExt = c.value(.spdifEnabledExt, 0)
            spdifInputEnabled = c.value(.spdifInputEnabled, nil)
            spdifInputCount = c.value(.spdifInputCount, nil)
            i2sRxPins = c.value(.i2sRxPins, I2S_RX_PIN_DEFAULTS)
            i2sInputChannels = c.value(.i2sInputChannels, 2)
            i2sInputRateHz = c.value(.i2sInputRateHz, 48000)
            i2sInputEnabled = c.value(.i2sInputEnabled, nil)
            adatEnabled = c.value(.adatEnabled, false)
            adatPin = c.value(.adatPin, ADAT_PIN_DEFAULT)
            adatInputEnabled = c.value(.adatInputEnabled, false)
            adatInputPin = c.value(.adatInputPin, ADAT_INPUT_PIN_UNSET)
            adatInputClockMode = c.value(.adatInputClockMode, 0)
            dacHwMute = c.value(.dacHwMute, nil)
        }
    }

    struct DacHwMuteBlock: Codable, Equatable {
        var enabled = false
        var activeLow = true
        var pin: UInt8 = DAC_HW_MUTE_PIN_NONE
        var holdMs: UInt16 = 0
        var releaseMs: UInt16 = 0

        init() {}

        init(_ config: DacHwMuteConfig) {
            enabled = config.enabled
            activeLow = config.activeLow
            pin = config.pin
            holdMs = config.holdMs
            releaseMs = config.releaseMs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.value(.enabled, false)
            activeLow = c.value(.activeLow, true)
            pin = c.value(.pin, DAC_HW_MUTE_PIN_NONE)
            holdMs = c.value(.holdMs, 0)
            releaseMs = c.value(.releaseMs, 0)
        }

        var config: DacHwMuteConfig {
            DacHwMuteConfig(enabled: enabled, activeLow: activeLow, pin: pin,
                            holdMs: holdMs, releaseMs: releaseMs)
        }
    }
}

// MARK: - Lenient decoding

private extension KeyedDecodingContainer {
    /// Decode a key, falling back to `fallback` when it is missing, null, or of
    /// the wrong type.  Every field in the document uses this: a hand-edited
    /// file, or one from a build that didn't have a given block yet, should load
    /// with sensible values rather than failing outright.  The one thing a
    /// reader must not be lenient about is the schema version, which is checked
    /// separately in `PresetDocumentFile`.
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }
}

// MARK: - Channel identity

/// Which channel a document block refers to, in this app's terms.
enum PresetChannelRef: Hashable {
    case input(Int)     // wire input index 0..7
    case output(Int)    // matrix output index 0..7
}

/// Translation between this app's V16 unified channel numbering and the Windows
/// console's channel ids.
///
/// The two schemes disagree because they grew differently: this app numbers
/// inputs 0..7 and puts outputs above them at `chOut1`, while the Windows ids
/// were laid down when there were two inputs and grew outputs in the middle
/// (inputs 0/1 and 11..16, outputs 2..9).  Id 10 belonged to the removed PDM
/// output and now resolves to nothing; the platform still bounds the outputs.
enum PresetChannelID {

    /// Windows ids for the extra unified-model inputs 3..8.
    private static let extraInputBase = 11
    /// Windows id of the first output (output 1 L).
    private static let outputBase = 2

    static func isRp2040(_ platform: String) -> Bool { platform == "RP2040" }

    /// Number of outputs on a platform, without needing a live view model.
    static func outputCount(platform: String) -> Int { isRp2040(platform) ? 4 : WIRE_MAX_OUTPUT_CHANNELS }

    /// Windows channel id for a wire input index.
    static func id(forInput input: Int) -> Int {
        input < BASE_MATRIX_INPUTS ? input : extraInputBase + (input - BASE_MATRIX_INPUTS)
    }

    /// Windows channel id for a matrix output index.
    static func id(forOutput output: Int, platform: String) -> Int {
        outputBase + output
    }

    /// Resolve a Windows channel id against a platform.  Returns nil for an id
    /// that platform has no channel for.
    static func ref(forID id: Int, platform: String) -> PresetChannelRef? {
        if id >= 0 && id < BASE_MATRIX_INPUTS { return .input(id) }
        if id >= extraInputBase && id < extraInputBase + (MAX_MATRIX_INPUTS - BASE_MATRIX_INPUTS) {
            return .input(BASE_MATRIX_INPUTS + (id - extraInputBase))
        }
        let outputs = outputCount(platform: platform)
        let output = id - outputBase
        return (output >= 0 && output < outputs) ? .output(output) : nil
    }
}

extension PresetDocument.ChannelBlock {
    /// The channel this block refers to, read against the *target* platform.
    /// This app's own `inputIndex` / `outputIndex` win when present; otherwise
    /// the shared `channelId` is translated, which is what a Windows-written
    /// document carries.
    func ref(platform: String) -> PresetChannelRef? {
        if isOutput, let output = outputIndex { return .output(output) }
        if !isOutput, let input = inputIndex { return .input(input) }
        return PresetChannelID.ref(forID: channelId, platform: platform)
    }
}

// MARK: - File I/O

enum PresetDocumentError: LocalizedError {
    case notAPreset(String)
    case newerSchema(Int)

    var errorDescription: String? {
        switch self {
        case .notAPreset(let detail):
            return "Not a valid configuration file: \(detail)"
        case .newerSchema(let version):
            return "This configuration was written by a newer version of DSPi Console "
                 + "(format \(version), this build reads \(PresetDocument.currentSchemaVersion))."
        }
    }
}

enum PresetDocumentFile {

    static func encode(_ doc: PresetDocument) throws -> Data {
        let encoder = JSONEncoder()
        // Sorted keys so two exports of the same state diff cleanly; pretty
        // printed because these files are meant to be readable and hand-editable.
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(doc)
    }

    static func decode(_ data: Data) throws -> PresetDocument {
        let doc: PresetDocument
        do {
            doc = try JSONDecoder().decode(PresetDocument.self, from: data)
        } catch {
            throw PresetDocumentError.notAPreset(error.localizedDescription)
        }

        // Checked after decoding rather than before: a document from the future
        // may well parse, and we want to name its version in the message.
        guard doc.schemaVersion > 0, !doc.channels.isEmpty else {
            throw PresetDocumentError.notAPreset("no channel data found.")
        }
        guard doc.schemaVersion <= PresetDocument.currentSchemaVersion else {
            throw PresetDocumentError.newerSchema(doc.schemaVersion)
        }
        return doc
    }
}
