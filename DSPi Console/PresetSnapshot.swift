import AppKit

// MARK: - Snapshot Types

/// Filter parameters stripped of UI-only fields (id, active) for comparison.
struct SnapshotFilterParams: Equatable {
    let type: FilterType
    let freq: Float
    let q: Float
    let gain: Float
    let bypass: Bool
    // Linkwitz Transform target Q; captured so an LT qp edit marks the preset
    // dirty.  Normalized to 0 for non-LT bands so two bands that differ only in
    // an ignored qp compare equal.
    let qp: Float

    init(from fp: FilterParams) {
        self.type = fp.type
        self.freq = fp.freq
        self.q = fp.q
        self.gain = fp.gain
        self.bypass = fp.bypass
        self.qp = fp.type == .linkwitzTransform ? fp.qp : 0
    }
}

/// The sound a preset stores, at a point in time.
/// Uses compiler-synthesized Equatable — exact Float equality is safe because
/// values are quantized at the USB protocol level (single-precision, on a fixed
/// grid: 0.001 dB for band gain, 0.1 dB for trims and output gain).
struct PresetSnapshot: Equatable {
    let preampDB: [Float]
    // Captured so the Names diff can compute the per-config default channel
    // names (which depend on platform layout + slot types) and ignore a
    // type-driven default->default rename - see the Names section in diff().
    let platformName: String
    let bypass: Bool
    let loudnessEnabled: Bool
    let loudnessOutputMask: UInt16
    let loudnessRefSPL: Float
    let loudnessIntensity: Float
    let loudnessTreble: Bool
    let toneEnabled: Bool
    let toneMode: ToneMode
    let toneOutputMask: UInt16
    let toneBassDB: Float
    let toneTrebleDB: Float
    let toneTiltDB: Float
    let crossfeedEnabled: Bool
    let crossfeedPreset: Int
    let crossfeedFreq: Float
    let crossfeedFeed: Float
    let crossfeedITD: Bool
    let crossfeedOutputMask: UInt8
    let psybassEnabled: Bool
    let psybassOutputMask: UInt16
    let psybassCutoffHz: Float
    let psybassHarmonicsDB: Float
    let psybassDriveDB: Float
    let psybassCharacterPct: Float
    let psybassOriginalDB: Float
    let subharmEnabled: Bool
    let subharmOutputMask: UInt16
    let subharmLowDB: Float
    let subharmHighDB: Float
    let subharmTopDB: Float
    let subharmBoostDB: Float
    let subharmSelectMode: Int
    let subharmSelectDepthPct: Float
    let subharmSelectHoldMs: Float
    let subharmCeilingDB: Float
    let subharmLinkPairs: Bool
    let tubeEnabled: Bool
    let tubeOutputMask: UInt16
    let tubeType: Int
    let tubeDriveDB: Float
    let tubeBiasPct: Float
    let tubeAsymDB: Float
    let tubeHardnessPct: Float
    let tubeSagPct: Float
    let tubeRectifier: Int
    let tubeXfmrEnabled: Bool
    let tubeXfmrDamping: Float
    let tubeXfmrResHz: Float
    let tubeMixPct: Float
    let tubeTrimDB: Float
    let upmixProfiles: [UpmixProfile]
    let spatial: SpatialConfig
    let levellerEnabled: Bool
    let levellerAmount: Float
    let levellerSpeed: Int
    let levellerMaxGainDB: Float
    let levellerLookahead: Bool
    let levellerGateDB: Float
    let levellerDetectorMask: UInt8
    let levellerApplyMask: UInt8
    let channelDelays: [Int: Float]
    let matrixRouting: [[Bool]]
    let matrixGain: [[Float]]
    let matrixInvert: [[Bool]]
    let outputEnabled: [Bool]
    let outputMuted: [Bool]
    let outputGainDB: [Float]
    let outputDelayMS: [Float]
    let channelFilters: [Int: [SnapshotFilterParams]]
    let crossoverFilters: [Int: [SnapshotFilterParams]]
    let channelNames: [String]
    var channelLinks = ChannelLinkTable()
    /// Only to tell a default channel name from a chosen one.
    let outputSlotTypes: [UInt8]
    let inputSource: Int?  // nil when firmware doesn't support input switching
    var recall: PresetRecall = .usual
    /// The wiring, when it belongs to the preset.
    var ownWiring: PinIOConfig?
}

// MARK: - Diff

struct PresetDiff {
    struct Change {
        let category: String
        let description: String
    }

    let changes: [Change]
    var hasChanges: Bool { !changes.isEmpty }

    var summary: String {
        let maxLines = 15
        if changes.count <= maxLines {
            return changes.map { "• \($0.description)" }.joined(separator: "\n")
        }
        let shown = changes.prefix(maxLines)
        let remaining = changes.count - maxLines
        return shown.map { "• \($0.description)" }.joined(separator: "\n")
            + "\n...and \(remaining) more change\(remaining == 1 ? "" : "s")"
    }
}

extension PresetSnapshot {
    /// Source labels for callers without a view model (tests); the app passes
    /// DSPViewModel.inputSourceTitle so user names show up.
    static func builtInSourceTitle(_ s: Int) -> String {
        switch s {
        case 0: return "USB"
        case 1: return "S/PDIF 1"
        case 2: return "I2S"
        case 3: return "ADAT"
        case 4: return "S/PDIF 2"
        case 5: return "S/PDIF 3"
        case 6: return "S/PDIF 4"
        default: return "\(s)"
        }
    }

    static func diff(from old: PresetSnapshot, to new: PresetSnapshot, channelNames: [String],
                     sourceTitle: (Int) -> String = PresetSnapshot.builtInSourceTitle) -> PresetDiff {
        var changes = [PresetDiff.Change]()

        if old.channelLinks != new.channelLinks {
            changes.append(.init(category: "Links", description: "Channel links changed"))
        }

        // Global — per-channel preamp (inputs 0/1 are USB L/R; 2-7 are the 7.1
        // surround inputs in RP2350 8-channel mode).
        let preampLabels = ["L", "R", "FC", "LFE", "BL", "BR", "SL", "SR"]
        for ch in 0..<min(old.preampDB.count, new.preampDB.count) {
            if old.preampDB[ch] != new.preampDB[ch] {
                let label = ch < preampLabels.count ? preampLabels[ch] : "In \(ch + 1)"
                changes.append(.init(category: "Global", description: "Preamp \(label): \(formatDB(old.preampDB[ch])) → \(formatDB(new.preampDB[ch]))"))
            }
        }
        if old.bypass != new.bypass {
            changes.append(.init(category: "Global", description: "Master EQ bypass: \(old.bypass ? "on" : "off") → \(new.bypass ? "on" : "off")"))
        }

        // Loudness
        if old.loudnessEnabled != new.loudnessEnabled {
            changes.append(.init(category: "Loudness", description: "Loudness: \(new.loudnessEnabled ? "enabled" : "disabled")"))
        }
        if old.loudnessOutputMask != new.loudnessOutputMask {
            changes.append(.init(category: "Loudness", description: "Loudness outputs: \(String(format: "0x%04X", old.loudnessOutputMask)) → \(String(format: "0x%04X", new.loudnessOutputMask))"))
        }
        if old.loudnessRefSPL != new.loudnessRefSPL {
            changes.append(.init(category: "Loudness", description: "Loudness ref SPL: \(formatVal(old.loudnessRefSPL)) → \(formatVal(new.loudnessRefSPL))"))
        }
        if old.loudnessTreble != new.loudnessTreble {
            changes.append(.init(category: "Loudness", description: "Loudness treble: \(old.loudnessTreble ? "On" : "Off") → \(new.loudnessTreble ? "On" : "Off")"))
        }
        if old.loudnessIntensity != new.loudnessIntensity {
            changes.append(.init(category: "Loudness", description: "Loudness intensity: \(formatVal(old.loudnessIntensity))% → \(formatVal(new.loudnessIntensity))%"))
        }

        // Tone
        if old.toneEnabled != new.toneEnabled {
            changes.append(.init(category: "Tone", description: "Tone: \(new.toneEnabled ? "enabled" : "disabled")"))
        }
        if old.toneMode != new.toneMode {
            changes.append(.init(category: "Tone", description: "Tone mode: \(old.toneMode.name) → \(new.toneMode.name)"))
        }
        if old.toneOutputMask != new.toneOutputMask {
            changes.append(.init(category: "Tone", description: "Tone outputs: \(String(format: "0x%04X", old.toneOutputMask)) → \(String(format: "0x%04X", new.toneOutputMask))"))
        }
        for (label, o, n) in [("bass", old.toneBassDB, new.toneBassDB), ("treble", old.toneTrebleDB, new.toneTrebleDB),
                              ("tilt", old.toneTiltDB, new.toneTiltDB)] where o != n {
            let positions = label == "bass" && old.toneMode == .quad34 && new.toneMode == .quad34
            let show = positions ? ToneMode.bassName : formatDB
            changes.append(.init(category: "Tone", description: "Tone \(label): \(show(o)) → \(show(n))"))
        }

        // Crossfeed
        if old.crossfeedEnabled != new.crossfeedEnabled {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed: \(new.crossfeedEnabled ? "enabled" : "disabled")"))
        }
        if old.crossfeedPreset != new.crossfeedPreset {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed preset: \(old.crossfeedPreset) → \(new.crossfeedPreset)"))
        }
        if old.crossfeedFreq != new.crossfeedFreq {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed frequency: \(formatVal(old.crossfeedFreq)) → \(formatVal(new.crossfeedFreq)) Hz"))
        }
        if old.crossfeedFeed != new.crossfeedFeed {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed feed: \(formatVal(old.crossfeedFeed)) → \(formatVal(new.crossfeedFeed))"))
        }
        if old.crossfeedITD != new.crossfeedITD {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed ITD: \(new.crossfeedITD ? "enabled" : "disabled")"))
        }
        if old.crossfeedOutputMask != new.crossfeedOutputMask {
            changes.append(.init(category: "Crossfeed", description: "Crossfeed output pairs: \(String(format: "0x%02X", old.crossfeedOutputMask)) → \(String(format: "0x%02X", new.crossfeedOutputMask))"))
        }

        // Psychoacoustic Bass
        if old.psybassEnabled != new.psybassEnabled {
            changes.append(.init(category: "Psybass", description: "Psychoacoustic Bass: \(new.psybassEnabled ? "enabled" : "disabled")"))
        }
        if old.psybassOutputMask != new.psybassOutputMask {
            changes.append(.init(category: "Psybass", description: "Psybass outputs: \(String(format: "0x%04X", old.psybassOutputMask)) → \(String(format: "0x%04X", new.psybassOutputMask))"))
        }
        if old.psybassCutoffHz != new.psybassCutoffHz {
            changes.append(.init(category: "Psybass", description: "Psybass cutoff: \(formatVal(old.psybassCutoffHz)) → \(formatVal(new.psybassCutoffHz)) Hz"))
        }
        if old.psybassHarmonicsDB != new.psybassHarmonicsDB {
            changes.append(.init(category: "Psybass", description: "Psybass harmonics: \(formatVal(old.psybassHarmonicsDB)) dB → \(formatVal(new.psybassHarmonicsDB)) dB"))
        }
        if old.psybassDriveDB != new.psybassDriveDB {
            changes.append(.init(category: "Psybass", description: "Psybass drive: \(formatVal(old.psybassDriveDB)) dB → \(formatVal(new.psybassDriveDB)) dB"))
        }
        if old.psybassCharacterPct != new.psybassCharacterPct {
            changes.append(.init(category: "Psybass", description: "Psybass character: \(formatVal(old.psybassCharacterPct))% → \(formatVal(new.psybassCharacterPct))%"))
        }
        if old.psybassOriginalDB != new.psybassOriginalDB {
            changes.append(.init(category: "Psybass", description: "Psybass original bass: \(formatVal(old.psybassOriginalDB)) dB → \(formatVal(new.psybassOriginalDB)) dB"))
        }

        if old.subharmEnabled != new.subharmEnabled {
            changes.append(.init(category: "Subharm", description: "Subharmonic Synthesizer: \(new.subharmEnabled ? "enabled" : "disabled")"))
        }
        if old.subharmOutputMask != new.subharmOutputMask {
            changes.append(.init(category: "Subharm", description: "Subharm outputs: \(String(format: "0x%04X", old.subharmOutputMask)) → \(String(format: "0x%04X", new.subharmOutputMask))"))
        }
        // The floor is "band off", not a level, so it is worth naming as such.
        func subharmLevel(_ db: Float) -> String {
            db <= SUBHARM_LEVEL_MIN ? "off" : "\(formatVal(db)) dB"
        }
        if old.subharmLowDB != new.subharmLowDB {
            changes.append(.init(category: "Subharm", description: "Subharm 24-36 Hz: \(subharmLevel(old.subharmLowDB)) → \(subharmLevel(new.subharmLowDB))"))
        }
        if old.subharmHighDB != new.subharmHighDB {
            changes.append(.init(category: "Subharm", description: "Subharm 36-56 Hz: \(subharmLevel(old.subharmHighDB)) → \(subharmLevel(new.subharmHighDB))"))
        }
        if old.subharmTopDB != new.subharmTopDB {
            changes.append(.init(category: "Subharm", description: "Subharm 56-80 Hz: \(subharmLevel(old.subharmTopDB)) → \(subharmLevel(new.subharmTopDB))"))
        }
        if old.subharmSelectMode != new.subharmSelectMode {
            func selectName(_ mode: Int) -> String {
                switch mode {
                case SUBHARM_SELECT_PERCUSSIVE: return "percussive"
                case SUBHARM_SELECT_SUSTAINED:  return "sustained"
                default:                        return "all material"
                }
            }
            changes.append(.init(category: "Subharm", description: "Subharm selectivity: \(selectName(old.subharmSelectMode)) → \(selectName(new.subharmSelectMode))"))
        }
        if old.subharmSelectDepthPct != new.subharmSelectDepthPct {
            changes.append(.init(category: "Subharm", description: "Subharm selectivity depth: \(formatVal(old.subharmSelectDepthPct))% → \(formatVal(new.subharmSelectDepthPct))%"))
        }
        if old.subharmSelectHoldMs != new.subharmSelectHoldMs {
            changes.append(.init(category: "Subharm", description: "Subharm selectivity hold: \(formatVal(old.subharmSelectHoldMs)) ms → \(formatVal(new.subharmSelectHoldMs)) ms"))
        }
        if old.subharmCeilingDB != new.subharmCeilingDB {
            // 0 dBFS is not a ceiling at full scale, it is the stage switched off.
            func ceilingText(_ db: Float) -> String {
                db >= SUBHARM_CEILING_MAX ? "off" : "\(formatVal(db)) dBFS"
            }
            changes.append(.init(category: "Subharm", description: "Subharm sub ceiling: \(ceilingText(old.subharmCeilingDB)) → \(ceilingText(new.subharmCeilingDB))"))
        }
        if old.subharmLinkPairs != new.subharmLinkPairs {
            changes.append(.init(category: "Subharm", description: "Subharm pair link: \(new.subharmLinkPairs ? "linked" : "independent")"))
        }
        if old.subharmBoostDB != new.subharmBoostDB {
            changes.append(.init(category: "Subharm", description: "Subharm LF boost: \(formatVal(old.subharmBoostDB)) dB → \(formatVal(new.subharmBoostDB)) dB"))
        }

        // Tube Modeller.  A type change also moves the four character knobs, so
        // those lines are expected alongside it rather than being noise.
        if old.tubeEnabled != new.tubeEnabled {
            changes.append(.init(category: "Tube", description: "Tube Modeller: \(new.tubeEnabled ? "enabled" : "disabled")"))
        }
        if old.tubeOutputMask != new.tubeOutputMask {
            changes.append(.init(category: "Tube", description: "Tube outputs: \(String(format: "0x%04X", old.tubeOutputMask)) → \(String(format: "0x%04X", new.tubeOutputMask))"))
        }
        if old.tubeType != new.tubeType {
            changes.append(.init(category: "Tube", description: "Tube type: \(tubeTypeName(old.tubeType)) → \(tubeTypeName(new.tubeType))"))
        }
        if old.tubeDriveDB != new.tubeDriveDB {
            changes.append(.init(category: "Tube", description: "Tube drive: \(formatVal(old.tubeDriveDB)) dB → \(formatVal(new.tubeDriveDB)) dB"))
        }
        if old.tubeBiasPct != new.tubeBiasPct {
            changes.append(.init(category: "Tube", description: "Tube bias: \(formatVal(old.tubeBiasPct))% → \(formatVal(new.tubeBiasPct))%"))
        }
        if old.tubeAsymDB != new.tubeAsymDB {
            changes.append(.init(category: "Tube", description: "Tube asymmetry: \(formatVal(old.tubeAsymDB)) dB → \(formatVal(new.tubeAsymDB)) dB"))
        }
        if old.tubeHardnessPct != new.tubeHardnessPct {
            changes.append(.init(category: "Tube", description: "Tube knee hardness: \(formatVal(old.tubeHardnessPct))% → \(formatVal(new.tubeHardnessPct))%"))
        }
        if old.tubeSagPct != new.tubeSagPct {
            changes.append(.init(category: "Tube", description: "Tube sag: \(formatVal(old.tubeSagPct))% → \(formatVal(new.tubeSagPct))%"))
        }
        if old.tubeRectifier != new.tubeRectifier {
            changes.append(.init(category: "Tube", description: "Tube rectifier: \(tubeRectifierName(old.tubeRectifier)) → \(tubeRectifierName(new.tubeRectifier))"))
        }
        if old.tubeXfmrEnabled != new.tubeXfmrEnabled {
            changes.append(.init(category: "Tube", description: "Tube output stage: \(new.tubeXfmrEnabled ? "enabled" : "disabled")"))
        }
        if old.tubeXfmrDamping != new.tubeXfmrDamping {
            changes.append(.init(category: "Tube", description: "Tube damping factor: \(formatVal(old.tubeXfmrDamping)) → \(formatVal(new.tubeXfmrDamping))"))
        }
        if old.tubeXfmrResHz != new.tubeXfmrResHz {
            changes.append(.init(category: "Tube", description: "Tube speaker resonance: \(formatVal(old.tubeXfmrResHz)) → \(formatVal(new.tubeXfmrResHz)) Hz"))
        }
        if old.tubeMixPct != new.tubeMixPct {
            changes.append(.init(category: "Tube", description: "Tube mix: \(formatVal(old.tubeMixPct))% → \(formatVal(new.tubeMixPct))%"))
        }
        if old.tubeTrimDB != new.tubeTrimDB {
            changes.append(.init(category: "Tube", description: "Tube output trim: \(formatVal(old.tubeTrimDB)) dB → \(formatVal(new.tubeTrimDB)) dB"))
        }

        // Stereo Upmixer
        for p in 0..<min(old.upmixProfiles.count, new.upmixProfiles.count) {
            for d in upmixProfileChanges(old.upmixProfiles[p], new.upmixProfiles[p]) {
                changes.append(.init(category: "Upmix", description: "Upmixer profile \(p + 1): \(d)"))
            }
        }

        // Stereo Spatializer
        for d in spatialChanges(old.spatial, new.spatial) {
            changes.append(.init(category: "Spatializer", description: d))
        }

        // Volume Leveller
        if old.levellerEnabled != new.levellerEnabled {
            changes.append(.init(category: "Leveller", description: "Volume Leveller: \(new.levellerEnabled ? "enabled" : "disabled")"))
        }
        if old.levellerAmount != new.levellerAmount {
            changes.append(.init(category: "Leveller", description: "Leveller amount: \(formatVal(old.levellerAmount))% → \(formatVal(new.levellerAmount))%"))
        }
        if old.levellerSpeed != new.levellerSpeed {
            let names = ["Slow", "Medium", "Fast"]
            let oldName = old.levellerSpeed < names.count ? names[old.levellerSpeed] : "\(old.levellerSpeed)"
            let newName = new.levellerSpeed < names.count ? names[new.levellerSpeed] : "\(new.levellerSpeed)"
            changes.append(.init(category: "Leveller", description: "Leveller speed: \(oldName) → \(newName)"))
        }
        if old.levellerMaxGainDB != new.levellerMaxGainDB {
            changes.append(.init(category: "Leveller", description: "Leveller max gain: \(formatVal(old.levellerMaxGainDB)) dB → \(formatVal(new.levellerMaxGainDB)) dB"))
        }
        if old.levellerLookahead != new.levellerLookahead {
            changes.append(.init(category: "Leveller", description: "Leveller lookahead: \(new.levellerLookahead ? "enabled" : "disabled")"))
        }
        if old.levellerGateDB != new.levellerGateDB {
            changes.append(.init(category: "Leveller", description: "Leveller gate: \(formatVal(old.levellerGateDB)) dB → \(formatVal(new.levellerGateDB)) dB"))
        }
        if old.levellerDetectorMask != new.levellerDetectorMask {
            changes.append(.init(category: "Leveller", description: "Leveller detector channels changed"))
        }
        if old.levellerApplyMask != new.levellerApplyMask {
            changes.append(.init(category: "Leveller", description: "Leveller apply channels changed"))
        }

        // Channel Delays
        let allDelayKeys = Set(old.channelDelays.keys).union(new.channelDelays.keys)
        let firstOutput = new.platformName == "RP2040" ? BASE_MATRIX_INPUTS : MAX_MATRIX_INPUTS
        for ch in allDelayKeys.sorted() {
            // An output's delay is listed with its other changes below.
            let output = ch - firstOutput
            if old.outputDelayMS.indices.contains(output), new.outputDelayMS.indices.contains(output),
               old.outputDelayMS[output] != new.outputDelayMS[output] { continue }
            let oldVal = old.channelDelays[ch] ?? 0
            let newVal = new.channelDelays[ch] ?? 0
            if oldVal != newVal {
                let name = ch < channelNames.count ? channelNames[ch] : "Ch \(ch)"
                changes.append(.init(category: "Delays", description: "\(name) delay: \(formatVal(oldVal)) ms → \(formatVal(newVal)) ms"))
            }
        }

        // Matrix crosspoints
        var matrixCount = 0
        for input in 0..<min(old.matrixRouting.count, new.matrixRouting.count) {
            for output in 0..<min(old.matrixRouting[input].count, new.matrixRouting[input].count) {
                if old.matrixRouting[input][output] != new.matrixRouting[input][output]
                    || old.matrixGain[input][output] != new.matrixGain[input][output]
                    || old.matrixInvert[input][output] != new.matrixInvert[input][output] {
                    matrixCount += 1
                }
            }
        }
        if matrixCount > 0 {
            changes.append(.init(category: "Matrix", description: "\(matrixCount) crosspoint\(matrixCount == 1 ? "" : "s") changed"))
        }

        // Per-output settings.  Output i's unified EQ/channel index is i + chOut1
        // (chOut1 = device input count: 8 on RP2350, 2 on RP2040).
        let chOut1 = new.platformName == "RP2040" ? BASE_MATRIX_INPUTS : MAX_MATRIX_INPUTS
        for i in 0..<min(old.outputEnabled.count, new.outputEnabled.count) {
            let name = (i + chOut1) < channelNames.count ? channelNames[i + chOut1] : "Output \(i)"
            var outputChanges = [String]()
            if old.outputEnabled[i] != new.outputEnabled[i] { outputChanges.append(new.outputEnabled[i] ? "enabled" : "disabled") }
            if old.outputMuted[i] != new.outputMuted[i] { outputChanges.append(new.outputMuted[i] ? "muted" : "unmuted") }
            if old.outputGainDB[i] != new.outputGainDB[i] { outputChanges.append("gain: \(formatDB(old.outputGainDB[i])) → \(formatDB(new.outputGainDB[i]))") }
            if old.outputDelayMS[i] != new.outputDelayMS[i] { outputChanges.append("delay: \(formatVal(old.outputDelayMS[i])) ms → \(formatVal(new.outputDelayMS[i])) ms") }
            for change in outputChanges {
                changes.append(.init(category: name, description: "\(name) \(change)"))
            }
        }

        // EQ bands
        let allEQKeys = Set(old.channelFilters.keys).union(new.channelFilters.keys)
        for ch in allEQKeys.sorted() {
            let oldBands = old.channelFilters[ch] ?? []
            let newBands = new.channelFilters[ch] ?? []
            let maxBands = max(oldBands.count, newBands.count)
            var changedCount = 0
            for b in 0..<maxBands {
                let oldB = b < oldBands.count ? oldBands[b] : nil
                let newB = b < newBands.count ? newBands[b] : nil
                if oldB != newB { changedCount += 1 }
            }
            if changedCount > 0 {
                let name = ch < channelNames.count ? channelNames[ch] : "Ch \(ch)"
                changes.append(.init(category: "\(name) EQ", description: "\(changedCount) band\(changedCount == 1 ? "" : "s") changed on \(name)"))
            }
        }

        // Crossover bands (per output channel; outputs are ch >= chOut1)
        let allXoverKeys = Set(old.crossoverFilters.keys).union(new.crossoverFilters.keys)
        for ch in allXoverKeys.sorted() where ch >= chOut1 {
            let oldBands = old.crossoverFilters[ch] ?? []
            let newBands = new.crossoverFilters[ch] ?? []
            let maxBands = max(oldBands.count, newBands.count)
            var changedCount = 0
            for b in 0..<maxBands {
                let oldB = b < oldBands.count ? oldBands[b] : nil
                let newB = b < newBands.count ? newBands[b] : nil
                if oldB != newB { changedCount += 1 }
            }
            if changedCount > 0 {
                let name = ch < channelNames.count ? channelNames[ch] : "Ch \(ch)"
                changes.append(.init(category: "\(name) Crossover",
                                     description: "\(changedCount) crossover band\(changedCount == 1 ? "" : "s") changed on \(name)"))
            }
        }

        // Channel names.  Output-channel default names are derived from the slot
        // type (e.g. "SPDIF 1 L" vs "I2S 1 L"), so flipping an output type makes
        // the firmware auto-rename any channel still at its default and notify us.
        // That default->default rename is a consequence of the output-config
        // change, not a user edit, so it must not dirty the preset (especially in
        // INDEPENDENT mode, where the type change itself is intentionally ignored).
        // The firmware only auto-renames channels that are at their default, so
        // skipping default->default transitions never suppresses a real rename.
        let oldDefaultNames = DSPViewModel.defaultChannelNames(for: old.platformName, slotTypes: old.outputSlotTypes)
        let newDefaultNames = DSPViewModel.defaultChannelNames(for: new.platformName, slotTypes: new.outputSlotTypes)
        for i in 0..<min(old.channelNames.count, new.channelNames.count) {
            guard old.channelNames[i] != new.channelNames[i],
                  !(old.channelNames[i].isEmpty && new.channelNames[i].isEmpty) else { continue }
            let wasDefault = i < oldDefaultNames.count && old.channelNames[i] == oldDefaultNames[i]
            let isDefault = i < newDefaultNames.count && new.channelNames[i] == newDefaultNames[i]
            if wasDefault && isDefault { continue }
            changes.append(.init(category: "Names", description: "'\(old.channelNames[i])' → '\(new.channelNames[i])'"))
        }

        if old.recall != new.recall {
            changes.append(.init(category: "Options", description: "Preset options changed"))
        }
        if let before = old.ownWiring, let after = new.ownWiring, before != after {
            changes.append(.init(category: "Wiring", description: "Inputs, outputs and pins of this preset changed"))
        }

        // The input, which only a preset that recalls it stores.
        if new.recall.contains(.input), let oldSrc = old.inputSource, let newSrc = new.inputSource, oldSrc != newSrc {
            changes.append(.init(category: "Input", description: "Input source: \(sourceTitle(oldSrc)) → \(sourceTitle(newSrc))"))
        }

        return PresetDiff(changes: changes)
    }

    private static func formatDB(_ val: Float) -> String {
        String(format: "%.1f dB", val)
    }

    private static func formatVal(_ val: Float) -> String {
        if val == val.rounded() && abs(val) < 100000 {
            return String(format: "%.0f", val)
        }
        return String(format: "%.1f", val)
    }
}

// MARK: - Alert Helper

enum UnsavedChangesAction {
    case save, discard, cancel
}

enum PresetAlerts {
    static func showUnsavedChangesAlert(_ changes: UnsavedChanges) -> UnsavedChangesAction {
        let alert = NSAlert()
        alert.messageText = "Unsaved Changes"
        alert.informativeText = changes.text
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .cancel
        }
    }
}

// MARK: - Upmixer and spatializer diffs

extension PresetSnapshot {
    /// Human-readable differences between two upmixer profiles.
    static func upmixProfileChanges(_ o: UpmixProfile, _ n: UpmixProfile) -> [String] {
        guard o != n else { return [] }
        var out: [String] = []
        let centreNames = ["Sinner", "Logician", "Off"]   // Off is wire value 2
        let surNames = ["Off", "Sinner", "Logician"]
        func name(_ names: [String], _ v: Int) -> String { v >= 0 && v < names.count ? names[v] : "\(v)" }
        if o.enabled != n.enabled { out.append(n.enabled ? "enabled" : "disabled") }
        if o.centerMode != n.centerMode {
            out.append("centre mode \(name(centreNames, o.centerMode)) → \(name(centreNames, n.centerMode))")
        }
        if o.surroundMode != n.surroundMode {
            out.append("surround mode \(name(surNames, o.surroundMode)) → \(name(surNames, n.surroundMode))")
        }
        let floats: [(String, KeyPath<UpmixProfile, Float>, String)] = [
            ("centre strength", \.strengthPct, "%"), ("centre width", \.centerWidthPct, "%"),
            ("correlation threshold", \.thresholdPct, "%"), ("centre attack", \.attackMs, " ms"),
            ("centre release", \.releaseMs, " ms"), ("detector HPF", \.detectorHpfHz, " Hz"),
            ("surround delay", \.surroundDelayMs, " ms"), ("surround HPF", \.surroundHpfHz, " Hz"),
            ("surround LPF", \.surroundLpfHz, " Hz"), ("decorrelation", \.decorrPct, "%"),
            ("centre presence", \.presenceDB, " dB"), ("back offset", \.backOffsetMs, " ms"),
        ]
        for (label, kp, unit) in floats where o[keyPath: kp] != n[keyPath: kp] {
            out.append("\(label) \(formatVal(o[keyPath: kp]))\(unit) → \(formatVal(n[keyPath: kp]))\(unit)")
        }
        if o.srcA != n.srcA || o.srcB != n.srcB {
            out.append("sources \(o.srcA + 1)/\(o.srcB + 1) → \(n.srcA + 1)/\(n.srcB + 1)")
        }
        if o.activeCounts != n.activeCounts {
            out.append("input counts \(upmixCountsText(o.activeCounts)) → \(upmixCountsText(n.activeCounts))")
        }
        for g in 0..<min(o.routes.count, n.routes.count) where o.routes[g] != n.routes[g] {
            out.append("\(UPMIX_GEN_NAMES[g]) routing changed")
        }
        return out
    }

    static func upmixCountsText(_ m: UInt8) -> String {
        let s = (0..<4).filter { m & (1 << $0) != 0 }.map { "\(2 * ($0 + 1))" }
        return s.isEmpty ? "none" : s.joined(separator: "/") + " ch"
    }

    static func spatialChanges(_ o: SpatialConfig, _ n: SpatialConfig) -> [String] {
        guard o != n else { return [] }
        var out: [String] = []
        let modes = ["Width", "Crosstalk Cancellation"]
        if o.enabled != n.enabled { out.append("Stereo Spatializer: \(n.enabled ? "enabled" : "disabled")") }
        if o.mode != n.mode { out.append("Spatializer mode: \(modes[min(o.mode, 1)]) → \(modes[min(n.mode, 1)])") }
        if o.pairMask != n.pairMask { out.append("Spatializer output pairs changed") }
        let floats: [(String, KeyPath<SpatialConfig, Float>, String)] = [
            ("width", \.widthPct, "%"), ("bass width", \.bassWidthPct, "%"), ("shelf", \.shelfHz, " Hz"),
            ("speaker span", \.spanDeg, "°"), ("attenuation", \.attenDB, " dB"),
            ("mid amount", \.midPct, "%"), ("trim", \.trimDB, " dB"),
        ]
        for (label, kp, unit) in floats where o[keyPath: kp] != n[keyPath: kp] {
            out.append("Spatializer \(label): \(formatVal(o[keyPath: kp]))\(unit) → \(formatVal(n[keyPath: kp]))\(unit)")
        }
        return out
    }
}
