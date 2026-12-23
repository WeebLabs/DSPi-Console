import XCTest
@testable import DSPi_Console

/// Pure-logic tests for unsaved-change detection (`PresetSnapshot.diff`). Builds
/// two snapshots that differ in exactly one dimension and asserts the diff
/// reports it (and reports nothing when they are identical). No hardware.
final class PresetSnapshotTests: XCTestCase {

    private let names = ["USB L", "USB R", "Out L", "Out R", "Sub"]

    /// Builds a neutral snapshot; pass only the field(s) under test. Every
    /// `PresetSnapshot` field is `let` with no default, so this factory carries
    /// the defaults once for all tests.
    private func makeSnapshot(
        preampDB: [Float] = [0, 0],
        platformName: String = "RP2350",
        bypass: Bool = false,
        toneOutputMask: UInt16 = TONE_DEFAULT_OUTPUT_MASK,
        toneBassDB: Float = 0,
        toneTiltDB: Float = 0,
        channelFilters: [Int: [SnapshotFilterParams]] = [:],
        crossoverFilters: [Int: [SnapshotFilterParams]] = [:],
        channelNames: [String] = ["USB L", "USB R", "Out L", "Out R", "Sub"],
        outputSlotTypes: [UInt8] = [0, 0, 0, 0],
        inputSource: Int? = nil,
        recall: PresetRecall = .usual,
        ownWiring: PinIOConfig? = nil
    ) -> PresetSnapshot {
        PresetSnapshot(
            preampDB: preampDB,
            platformName: platformName,
            bypass: bypass,
            loudnessEnabled: false,
            loudnessOutputMask: LOUDNESS_DEFAULT_OUTPUT_MASK,
            loudnessRefSPL: 80,
            loudnessIntensity: 0,
            loudnessTreble: true,
            toneEnabled: true,
            toneMode: .standard,
            toneOutputMask: toneOutputMask,
            toneBassDB: toneBassDB,
            toneTrebleDB: 0,
            toneTiltDB: toneTiltDB,
            crossfeedEnabled: false,
            crossfeedPreset: 0,
            crossfeedFreq: 700,
            crossfeedFeed: 0,
            crossfeedITD: false,
            crossfeedOutputMask: CROSSFEED_DEFAULT_OUTPUT_MASK,
            psybassEnabled: false,
            psybassOutputMask: PSYBASS_DEFAULT_OUTPUT_MASK,
            psybassCutoffHz: 80,
            psybassHarmonicsDB: 0,
            psybassDriveDB: 6,
            psybassCharacterPct: 50,
            psybassOriginalDB: 0,
            subharmEnabled: false,
            subharmOutputMask: SUBHARM_DEFAULT_OUTPUT_MASK,
            subharmLowDB: 0,
            subharmHighDB: 0,
            subharmTopDB: SUBHARM_LEVEL_MIN,
            subharmBoostDB: 0,
            subharmSelectMode: SUBHARM_SELECT_ALL,
            subharmSelectDepthPct: 100,
            subharmSelectHoldMs: 150,
            subharmCeilingDB: 0,
            subharmLinkPairs: true,
            tubeEnabled: false,
            tubeOutputMask: TUBE_DEFAULT_OUTPUT_MASK,
            tubeType: TUBE_DEFAULT_TUBE_TYPE,
            tubeDriveDB: TUBE_DEFAULT_DRIVE_DB,
            tubeBiasPct: TUBE_DEFAULT_BIAS_PCT,
            tubeAsymDB: TUBE_DEFAULT_ASYM_DB,
            tubeHardnessPct: TUBE_DEFAULT_HARDNESS_PCT,
            tubeSagPct: TUBE_DEFAULT_SAG_PCT,
            tubeRectifier: TUBE_DEFAULT_RECTIFIER,
            tubeXfmrEnabled: false,
            tubeXfmrDamping: TUBE_DEFAULT_XFMR_DAMPING,
            tubeXfmrResHz: TUBE_DEFAULT_XFMR_RES_HZ,
            tubeMixPct: 100,
            tubeTrimDB: 0,
            upmixProfiles: [UpmixProfile](repeating: UpmixProfile(), count: UPMIX_NUM_PROFILES),
            spatial: SpatialConfig(),
            levellerEnabled: false,
            levellerAmount: 0,
            levellerSpeed: 0,
            levellerMaxGainDB: 0,
            levellerLookahead: false,
            levellerGateDB: -96,
            levellerDetectorMask: 0xFF,
            levellerApplyMask: 0xFF,
            channelDelays: [:],
            matrixRouting: [],
            matrixGain: [],
            matrixInvert: [],
            outputEnabled: [true, true, true, true, true],
            outputMuted: [false, false, false, false, false],
            outputGainDB: [0, 0, 0, 0, 0],
            outputDelayMS: [0, 0, 0, 0, 0],
            channelFilters: channelFilters,
            crossoverFilters: crossoverFilters,
            channelNames: channelNames,
            outputSlotTypes: outputSlotTypes,
            inputSource: inputSource,
            recall: recall,
            ownWiring: ownWiring
        )
    }

    private func band(_ type: FilterType, _ freq: Float, _ q: Float = 0.707, _ gain: Float = 0) -> SnapshotFilterParams {
        SnapshotFilterParams(from: FilterParams(type: type, freq: freq, q: q, gain: gain))
    }

    func testIdenticalSnapshotsAreClean() {
        let s = makeSnapshot(channelFilters: [0: [band(.peaking, 1000, 1, 3)]])
        let diff = PresetSnapshot.diff(from: s, to: s, channelNames: names)
        XCTAssertFalse(diff.hasChanges, "identical snapshots must produce no changes")
    }

    private func categories(_ old: PresetSnapshot, _ new: PresetSnapshot) -> [String] {
        PresetSnapshot.diff(from: old, to: new, channelNames: names).changes.map(\.category)
    }

    func testInputCountsOnlyWhereThePresetRecallsIt() {
        XCTAssertEqual(categories(makeSnapshot(inputSource: 0), makeSnapshot(inputSource: 1)).count, 1)
        XCTAssertEqual(categories(makeSnapshot(inputSource: 0, recall: []), makeSnapshot(inputSource: 1, recall: [])), [])
    }

    func testOptionsAndOwnWiringAreListed() {
        XCTAssertEqual(categories(makeSnapshot(), makeSnapshot(recall: .all, ownWiring: PinIOConfig())), ["Options"],
                       "wiring that was just copied has not changed")
        var pins = PinIOConfig()
        pins.outputPins = [6, 7]
        XCTAssertEqual(categories(makeSnapshot(recall: .all, ownWiring: PinIOConfig()), makeSnapshot(recall: .all, ownWiring: pins)),
                       ["Wiring"])
    }

    func testEQBandChangeIsDetected() {
        let old = makeSnapshot(channelFilters: [0: [band(.peaking, 1000, 1, 0)]])
        let new = makeSnapshot(channelFilters: [0: [band(.peaking, 1000, 1, 6)]])
        let diff = PresetSnapshot.diff(from: old, to: new, channelNames: names)
        XCTAssertTrue(diff.hasChanges, "a changed EQ gain must be detected")
        XCTAssertTrue(diff.changes.contains { $0.category.contains("EQ") },
                      "the change should be categorized under EQ: \(diff.changes.map(\.category))")
    }

    func testCrossoverBandChangeIsDetected() {
        // V16/RP2350: crossover is output-only; outputs start at channel 8 (chOut1).
        let old = makeSnapshot(crossoverFilters: [8: [band(.lr4_lp, 1000)]])
        let new = makeSnapshot(crossoverFilters: [8: [band(.lr4_lp, 1200)]])
        let diff = PresetSnapshot.diff(from: old, to: new, channelNames: names)
        XCTAssertTrue(diff.hasChanges, "a changed crossover frequency must be detected")
        XCTAssertTrue(diff.changes.contains { $0.category.contains("Crossover") },
                      "the change should be categorized under Crossover: \(diff.changes.map(\.category))")
    }

    func testUserRenameIsDetected() {
        let old = makeSnapshot(channelNames: ["USB L", "USB R", "Out L", "Out R", "Sub"])
        let new = makeSnapshot(channelNames: ["USB L", "USB R", "Living Room Mains", "Out R", "Sub"])
        let diff = PresetSnapshot.diff(from: old, to: new, channelNames: names)
        XCTAssertTrue(diff.hasChanges, "renaming a channel to a custom value must be detected")
    }
}
