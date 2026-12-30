import XCTest
@testable import DSPi_Console

/// Level matching as arithmetic: known curves in, known gains out.
final class ChannelLevelsTests: XCTestCase {

    private let frequencies = (0..<960).map { 20 * pow(2, Double($0) / 96) }

    private func flat(_ db: Double) -> [Double] {
        [Double](repeating: db, count: frequencies.count)
    }

    private func speaker(_ index: Int, _ db: Double, correction: Double = 0,
                         usable: ClosedRange<Double> = 45...20000, gain: Double = 0,
                         feeds: Set<Int>? = nil) -> LevelledChannel {
        LevelledChannel(speakerIndex: index, isSubwoofer: false, measuredDb: flat(db),
                        correctionDb: flat(correction), usableHz: usable,
                        playbackGainDb: gain, feeds: feeds ?? [index])
    }

    private func sub(_ index: Int, _ db: Double, usable: ClosedRange<Double> = 25...150,
                     gain: Double = 0, feeds: Set<Int> = [0, 1]) -> LevelledChannel {
        LevelledChannel(speakerIndex: index, isSubwoofer: true, measuredDb: flat(db),
                        correctionDb: flat(0), usableHz: usable,
                        playbackGainDb: gain, feeds: feeds)
    }

    private func levels(_ channels: [LevelledChannel], shape: [Double]? = nil,
                        offset: Double = 0, matching: Bool = true) -> ChannelLevels {
        ChannelLevels(channels: channels, shapeDb: shape ?? flat(0), frequencies: frequencies,
                      subwooferOffsetDb: offset, matching: matching)
    }

    private func match(_ levels: ChannelLevels, _ index: Int) throws -> Double {
        try XCTUnwrap(levels.setting(for: index)).matchDb
    }

    func testSpeakersComeDownToTheQuietest() throws {
        let result = levels([speaker(0, 80), speaker(1, 78)])
        XCTAssertEqual(try match(result, 0), -2, accuracy: 1e-9)
        XCTAssertEqual(try match(result, 1), 0, accuracy: 1e-9)
        XCTAssertEqual(result.outputLostDb, 2, accuracy: 1e-9)
    }

    func testWhatTheFiltersTakeAwayCountsTowardsTheLevel() throws {
        // Equal speakers, one of which needed deeper cuts.
        let result = levels([speaker(0, 80, correction: -3), speaker(1, 80, correction: -7)])
        XCTAssertEqual(try match(result, 0), -4, accuracy: 1e-9)
        // Bypassed, both drop to where the correction puts them.
        XCTAssertEqual(try XCTUnwrap(result.setting(for: 0)).bypassDb, -7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(result.setting(for: 1)).bypassDb, -7, accuracy: 1e-9)
    }

    func testExistingGainCountsTowardsTheLevel() throws {
        let result = levels([speaker(0, 80, gain: -5), speaker(1, 80)])
        XCTAssertEqual(try match(result, 0), 0, accuracy: 1e-9)
        XCTAssertEqual(try match(result, 1), -5, accuracy: 1e-9)
    }

    func testASubwooferIsComparedWhereItOverlapsTheSpeakers() throws {
        // A microphone reading 6 dB low below 200 Hz affects both alike there,
        // so it must not reach the subwoofer's level.
        func deaf(_ c: LevelledChannel) -> LevelledChannel {
            LevelledChannel(speakerIndex: c.speakerIndex, isSubwoofer: c.isSubwoofer,
                            measuredDb: zip(c.measuredDb, frequencies).map { $1 < 200 ? $0 - 6 : $0 },
                            correctionDb: c.correctionDb, usableHz: c.usableHz,
                            playbackGainDb: c.playbackGainDb, feeds: c.feeds)
        }
        let result = levels([speaker(0, 80), speaker(1, 80), sub(8, 89)].map(deaf))
        XCTAssertEqual(try match(result, 8), -9, accuracy: 1e-6)
        XCTAssertEqual(result.setting(for: 8)?.basis, .overlap(45...150))
    }

    func testASubwooferFollowsASpeakerThatWasTurnedDown() throws {
        let result = levels([speaker(0, 84), speaker(1, 80), sub(8, 90)])
        XCTAssertEqual(try match(result, 8), -10, accuracy: 1e-6)
    }

    func testSpeakersComeDownToAWeakSubwoofer() throws {
        let result = levels([speaker(0, 82), speaker(1, 80, correction: -1), sub(8, 75)])
        XCTAssertEqual(try match(result, 0), -7, accuracy: 1e-6)
        XCTAssertEqual(try match(result, 1), -4, accuracy: 1e-6)
        XCTAssertEqual(try match(result, 8), 0, accuracy: 1e-6)
        // Bypass follows, or it would be louder than the correction.
        XCTAssertEqual(try XCTUnwrap(result.setting(for: 1)).bypassDb, -5, accuracy: 1e-6)
        XCTAssertEqual(result.outputLostDb, 7, accuracy: 1e-6)
        XCTAssertEqual(result.quiet.map(\.speakerIndex), [8])
        XCTAssertEqual(result.quiet[0].deficitDb, 4, accuracy: 1e-6)
    }

    func testASlightlyWeakSubwooferIsMatchedWithoutAWarning() throws {
        let result = levels([speaker(0, 80), speaker(1, 80), sub(8, 78)])
        XCTAssertEqual(try match(result, 0), -2, accuracy: 1e-6)
        XCTAssertTrue(result.quiet.isEmpty)
    }

    func testTurningUpEverythingNamedAtOnceIsEnough() {
        // The subwoofer is only 1 dB below the quiet speaker, but that speaker
        // is about to be turned up.
        let result = levels([speaker(0, 80), speaker(1, 75), sub(8, 74)])
        XCTAssertEqual(result.quiet.map(\.speakerIndex), [8, 1])
        XCTAssertEqual(result.quiet[0].deficitDb, 6, accuracy: 1e-6)
        XCTAssertEqual(result.quiet[1].deficitDb, 5, accuracy: 1e-6)
        XCTAssertTrue(levels([speaker(0, 80), speaker(1, 80), sub(8, 80)]).quiet.isEmpty)
    }

    func testRaisingTheSubwooferLevelIsNotCalledAQuietSubwoofer() throws {
        let result = levels([speaker(0, 80), sub(8, 80)], offset: 6)
        XCTAssertEqual(try match(result, 0), -6, accuracy: 1e-6)
        XCTAssertEqual(try match(result, 8), 0, accuracy: 1e-6)
        XCTAssertEqual(result.outputLostDb, 6, accuracy: 1e-6)
        XCTAssertTrue(result.quiet.isEmpty)
    }

    func testTheTargetsBassRiseIsNotMatchedAway() throws {
        let shape = frequencies.map { $0 < 150 ? 6.0 : 0 }
        let shaped = LevelledChannel(
            speakerIndex: 8, isSubwoofer: true, measuredDb: flat(90), correctionDb: flat(0),
            usableHz: 25...140, playbackGainDb: 0, feeds: [0])
        let main = LevelledChannel(
            speakerIndex: 0, isSubwoofer: false, measuredDb: zip(flat(80), shape).map(+),
            correctionDb: flat(0), usableHz: 45...20000, playbackGainDb: 0, feeds: [0])
        XCTAssertEqual(try match(levels([main, shaped], shape: shape), 8), -4, accuracy: 1e-6)
    }

    func testTwoSubwoofersOnOneSignalAreTurnedDownForAddingUp() throws {
        let result = levels([speaker(0, 80), speaker(1, 80), sub(7, 92), sub(8, 90)])
        XCTAssertEqual(try match(result, 7), -18.02, accuracy: 0.01)
        XCTAssertEqual(try match(result, 8), -16.02, accuracy: 0.01)
    }

    func testStereoSubwoofersAreNot() throws {
        let result = levels([speaker(0, 80), speaker(1, 80),
                             sub(7, 90, feeds: [0]), sub(8, 90, feeds: [1])])
        XCTAssertEqual(try match(result, 7), -10, accuracy: 1e-6)
    }

    func testTheSubwooferLevelControlMovesOnlyTheSubwoofer() throws {
        let result = levels([speaker(0, 80), sub(8, 90)], offset: 4)
        XCTAssertEqual(try match(result, 0), 0, accuracy: 1e-9)
        XCTAssertEqual(try match(result, 8), -6, accuracy: 1e-6)
    }

    func testNoSharedFrequenciesIsSaidRatherThanHidden() {
        let result = levels([speaker(0, 80, usable: 120...20000),
                             sub(8, 90, usable: 25...100)])
        XCTAssertEqual(result.setting(for: 8)?.basis, .acrossBands)
    }

    func testSwitchedOffTheUsersBalanceIsKept() throws {
        let result = levels([speaker(0, 80, correction: -3), speaker(1, 74, correction: -7)],
                            matching: false)
        // Each ends 7 dB below where it was.
        XCTAssertEqual(try match(result, 0), -4, accuracy: 1e-9)
        XCTAssertEqual(try match(result, 1), 0, accuracy: 1e-9)
    }

    func testNothingIsEverTurnedUp() {
        for seed in 0..<40 {
            let v = { (k: Int) in Double((seed * 37 + k * 53) % 19) - 9 }
            let result = levels([speaker(0, 80 + v(1), correction: -abs(v(2))),
                                 speaker(1, 80 + v(3), correction: -abs(v(4)), gain: v(5)),
                                 sub(7, 85 + v(6)), sub(8, 85 + v(7), gain: v(8))],
                                offset: v(9), matching: seed % 2 == 0)
            for setting in result.settings {
                XCTAssertLessThanOrEqual(setting.matchDb, 1e-9, "seed \(seed)")
            }
        }
    }

    func testTheCostOfFlatteningIsEstimatedFromTheWeakestPart() {
        // Loud above 60 Hz, 8 dB weaker below it, with a narrow null.
        let measured = frequencies.map { hz -> Double in
            abs(log2(hz / 90)) < 0.02 ? 60 : hz < 60 ? 72 : 80
        }
        let sub = LevelledChannel(speakerIndex: 8, isSubwoofer: true, measuredDb: measured,
                                  correctionDb: flat(0), usableHz: 25...150,
                                  playbackGainDb: 0, feeds: [0])
        let flattened = sub.flattened(to: flat(0), frequencies: frequencies)
        let left = zip(flattened.measuredDb, flattened.correctionDb).map(+)
        XCTAssertEqual(ChannelLevels.level(left, frequencies: frequencies, band: 100...140), 72,
                       accuracy: 0.1)
        XCTAssertTrue(flattened.correctionDb.allSatisfy { $0 <= 0 })
    }

    func testOnlyASpeakerWellBelowTheRestIsCalledQuiet() {
        XCTAssertTrue(ChannelLevels.quietSpeakers([0: 80, 1: 78]).isEmpty)
        XCTAssertEqual(ChannelLevels.quietSpeakers([0: 80, 1: 75]).map(\.speakerIndex), [1])
        // One loud speaker does not make the others quiet.
        XCTAssertTrue(ChannelLevels.quietSpeakers([0: 90, 1: 80, 2: 80]).isEmpty)
    }
}
