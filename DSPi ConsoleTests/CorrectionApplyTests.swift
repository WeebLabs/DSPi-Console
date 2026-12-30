import XCTest
@testable import DSPi_Console

/// Covers the apply transaction.
///
/// Almost all of the value here is in paths a manual test with real hardware
/// never reaches: a band that reads back wrong, a device swapped between
/// calculation and apply, routing changed underneath. Spec section 5 steps 1-6,
/// and Milestone 4's exit criterion that fault injection proves rollback.
@MainActor
final class CorrectionApplyTests: XCTestCase {

    // MARK: - A device that can be made to misbehave

    private final class FakeDevice: CorrectionApplyTarget {
        var deviceSerial: String? = "DEVICE-A"
        var routingSnapshot: [[Bool]] = [[true, false], [false, true]]

        /// `bands[channel][band]`, and the gains, as the device holds them.
        var bands: [Int: [FilterParams]] = [:]
        var outputGain: [Int: Float] = [:]
        var inputPreamp: [Int: Float] = [:]

        /// Corrupts the next write to this channel and band, once.
        var corruptBand: (channel: Int, band: Int)?
        /// Refuses to read this channel back at all.
        var unreadableChannel: Int?
        /// Corrupts the gain write for this destination.
        var corruptGainFor: Int?

        private(set) var log: [String] = []

        func writeBand(channel: Int, band: Int, params: FilterParams) {
            log.append("write ch\(channel) band\(band)")
            var stored = params
            if let corrupt = corruptBand, corrupt.channel == channel, corrupt.band == band {
                stored.gain += 3          // a plausible wire corruption
                corruptBand = nil
            }
            if bands[channel] == nil {
                bands[channel] = Array(repeating: FilterParams(), count: 10)
            }
            bands[channel]?[band] = stored
        }

        func readBand(channel: Int, band: Int) -> FilterParams? {
            if channel == unreadableChannel { return nil }
            return bands[channel]?[band]
        }

        func writeOutputGain(output: Int, db: Float) {
            log.append("write gain out\(output)")
            outputGain[output] = (corruptGainFor == output) ? db + 1 : db
        }

        func readOutputGain(output: Int) -> Float? { outputGain[output] }

        func writeInputPreamp(channel: Int, db: Float) {
            log.append("write preamp ch\(channel)")
            inputPreamp[channel] = (corruptGainFor == channel) ? db + 1 : db
        }

        func readInputPreamp(channel: Int) -> Float? { inputPreamp[channel] }

        var crossovers: [Int: [FilterParams]] = [:]
        var corruptsCrossover = false

        func writeCrossoverBand(channel: Int, localBand: Int, params: FilterParams) {
            log.append("write xover ch\(channel) band\(localBand)")
            var stored = params
            if corruptsCrossover, params.type != .flat {
                stored.freq *= 2
                corruptsCrossover = false
            }
            crossovers[channel]?[localBand] = stored
        }

        func readCrossoverBand(channel: Int, localBand: Int) -> FilterParams? {
            crossovers[channel]?[localBand]
        }
    }

    private var device: FakeDevice!

    override func setUp() {
        super.setUp()
        device = FakeDevice()
        // Two output banks with the user's own EQ already in them, and a trim.
        for channel in [2, 3] {
            var bank = Array(repeating: FilterParams(), count: 10)
            var existing = FilterParams()
            existing.type = .peaking
            existing.freq = 4000
            existing.gain = 5
            bank[0] = existing
            device.bands[channel] = bank
        }
        device.outputGain = [0: -2, 1: -2]
        device.inputPreamp = [0: 0, 1: 0]
    }

    // MARK: - Plans

    private func peak(_ hz: Float, _ db: Float) -> FilterParams {
        var params = FilterParams()
        params.type = .peaking
        params.freq = hz
        params.q = 2
        params.gain = db
        return params
    }

    private func plan(speaker: Int, channel: Int,
                      trim: Double = 0,
                      match: Double = 0,
                      bypass: Double = 0,
                      crossover: ChannelApplyPlan.Crossover? = nil,
                      combinedPeak: Double = -0.5,
                      preamp: Bool = false,
                      originalGain: Float = -2) -> ChannelApplyPlan {
        var bands = Array(repeating: FilterParams(), count: 10)
        bands[0] = peak(63, -6)
        bands[1] = peak(180, -4)
        return ChannelApplyPlan(speakerIndex: speaker,
                                destinationChannel: channel,
                                destination: preamp
                                    ? .inputPreamp(channel: speaker)
                                    : .outputGain(output: speaker),
                                bands: bands,
                                trimDb: trim,
                                matchDb: match,
                                bypassDb: bypass,
                                levelBandHz: 200...4000,
                                combinedPeakDb: combinedPeak,
                                originalGainDb: originalGain,
                                crossover: crossover)
    }

    private func applier(serial: String? = "DEVICE-A",
                         routing: [[Bool]]? = nil) -> CorrectionApplier {
        CorrectionApplier(target: device,
                          expectedSerial: serial,
                          expectedRouting: routing ?? device.routingSnapshot)
    }

    // MARK: - The happy path

    func testApplyWritesEveryBandAndTheCompensation() async {
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2)])

        XCTAssertEqual(applier.state, .applied)
        // All ten bands, not just the two carrying filters: the correction
        // owns the bank, and a leftover band would sit under it unannounced.
        for band in 0..<10 {
            XCTAssertEqual(device.log.filter { $0 == "write ch2 band\(band)" }.count, 1,
                           "band \(band) should have been written exactly once")
        }
        XCTAssertEqual(device.bands[2]?[0].freq, 63)
        // The user's old 4 kHz band is gone rather than surviving underneath.
        XCTAssertEqual(device.bands[2]?[2].type, .flat)
    }

    func testTheGainIsTheTrimPlusTheMatch() async {
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2,
                                  trim: -8, match: -3, originalGain: -2)])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertEqual(device.outputGain[0] ?? 999, -13, accuracy: 0.001)
    }

    func testAnAdjustmentMovesBothSidesOfTheComparison() {
        let one = plan(speaker: 0, channel: 2, trim: -8, match: -3, bypass: -5)
        let nudged = one.nudged(by: -0.5)
        XCTAssertEqual(nudged.compensatedGainDb, one.compensatedGainDb - 0.5, accuracy: 1e-5)
        XCTAssertEqual(nudged.bypassedGainDb, one.bypassedGainDb - 0.5, accuracy: 1e-5)
        XCTAssertEqual(nudged.matchDb, one.matchDb,
                       "the match is what was designed, and stays so")
    }

    // MARK: - The crossover

    private var highPass: FilterParams {
        var band = FilterParams()
        band.type = .lr4_hp
        band.freq = 80
        return band
    }

    private func crossover(_ band: FilterParams) -> ChannelApplyPlan.Crossover {
        .init(channel: 2, bands: [band] + Array(repeating: FilterParams(), count: 3))
    }

    func testTheCrossoverIsWrittenBeforeTheFilters() async {
        device.crossovers[2] = Array(repeating: FilterParams(), count: 4)
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2, crossover: crossover(highPass))])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertEqual(device.crossovers[2]?[0].type, .lr4_hp)
        XCTAssertLessThan(device.log.firstIndex(of: "write xover ch2 band0") ?? .max,
                          device.log.firstIndex(of: "write ch2 band0") ?? .min)
    }

    func testACrossoverThatReadsBackWrongPutsEverythingBack() async {
        var old = FilterParams()
        old.type = .bw2_hp
        old.freq = 60
        device.crossovers[2] = [old] + Array(repeating: FilterParams(), count: 3)
        device.corruptsCrossover = true
        let before = device.bands[2]

        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2, crossover: crossover(highPass))])

        guard case .rolledBack(let reason) = applier.state else {
            return XCTFail("expected a rollback, got \(applier.state)")
        }
        XCTAssertTrue(reason.contains("crossover"), reason)
        XCTAssertEqual(device.crossovers[2]?[0], old)
        XCTAssertEqual(device.bands[2], before)
        XCTAssertEqual(device.outputGain[0], -2)
    }

    func testAnUnreadableCrossoverIsRefusedBeforeAnythingIsWritten() async {
        // The fake holds no crossover bank for this channel.
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2, crossover: crossover(highPass))])
        guard case .refused = applier.state else {
            return XCTFail("expected a refusal, got \(applier.state)")
        }
        XCTAssertTrue(device.log.isEmpty, "\(device.log)")
    }

    func testTheTrimReachesTheDevice() async {
        // The bands carry the untrimmed cascade. Without the trim the device
        // runs that much hotter than anything the fit gated or the user saw.
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2,
                                  trim: -12, originalGain: 0)])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertEqual(device.outputGain[0] ?? 999, -12, accuracy: 0.001)
    }

    func testTheAttenuatingStepIsWrittenFirst() async {
        // The bands carry the untrimmed cascade, so writing them before the
        // gain comes down puts the whole boost on the output in between.
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2,
                                  trim: -18, originalGain: 0)])

        XCTAssertEqual(applier.state, .applied)
        let gain = device.log.firstIndex(of: "write gain out0")
        let firstBand = device.log.firstIndex(of: "write ch2 band0")
        XCTAssertNotNil(gain)
        XCTAssertNotNil(firstBand)
        XCTAssertLessThan(gain ?? .max, firstBand ?? .min,
                          "gain must land before the bands: \(device.log)")
    }

    func testAnInputDestinationWritesThePreamp() async {
        // An input bank to snapshot; setUp only seeds the output banks.
        device.bands[0] = Array(repeating: FilterParams(), count: 10)
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 0,
                                  trim: -6,
                                  preamp: true, originalGain: 0)])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertEqual(device.inputPreamp[0] ?? 999, -6, accuracy: 0.001)
        XCTAssertFalse(device.log.contains { $0.hasPrefix("write gain") },
                       "no output gain should have been touched: \(device.log)")
    }

    func testTheFilterBlockRunsHotOnlyWhenTheGainIsDownstream() {
        // An output's gain sits after its EQ, so the block sees the untrimmed
        // cascade. An input's preamp is upstream, so it never does.
        let output = plan(speaker: 0, channel: 2, trim: -18, combinedPeak: -0.5)
        let input = plan(speaker: 0, channel: 0, trim: -18, combinedPeak: -0.5,
                         preamp: true)
        XCTAssertEqual(output.internalPeakDb, 17.5, accuracy: 0.001)
        XCTAssertTrue(output.runsHot)
        XCTAssertFalse(input.runsHot)
    }

    func testApplyingASubsetLeavesTheOthersAlone() async {
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2)])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertFalse(device.log.contains { $0.contains("ch3") },
                       "an unselected channel must not be touched: \(device.log)")
        XCTAssertEqual(device.bands[3]?[0].freq, 4000, "its existing EQ is intact")
    }

    func testTheLevelMatchAndTheCompensationAreWrittenAsOneValue() async {
        // Two writes could each be right and still leave the device wrong if
        // only one landed, so they are summed into the gain that gets written.
        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2,
                                  trim: -5, match: -1.5,
                                  originalGain: -2)])

        XCTAssertEqual(applier.state, .applied)
        // -2 baseline, -5 of trim, -1.5 of match.
        XCTAssertEqual(device.outputGain[0] ?? 999, -8.5, accuracy: 0.001)
        XCTAssertEqual(device.log.filter { $0 == "write gain out0" }.count, 1,
                       "one write, not two: \(device.log)")
    }

    // MARK: - Comparison

    private func comparison(_ plans: [ChannelApplyPlan],
                            serial: String? = "DEVICE-A") -> CorrectionComparison {
        CorrectionComparison(target: device, expectedSerial: serial, plans: plans)
    }

    func testBypassingClearsTheBandsAndDropsTheLevel() async {
        let one = plan(speaker: 0, channel: 2, trim: -5,
                       originalGain: -2)
        let applier = applier()
        await applier.apply([one])
        XCTAssertEqual(applier.state, .applied)

        let comparing = comparison([one])
        await comparing.setBypassed(true)

        XCTAssertTrue(comparing.isBypassed)
        XCTAssertNil(comparing.failure)
        for band in 0..<10 {
            XCTAssertEqual(device.bands[2]?[band].type, .flat,
                           "band \(band) should be off while bypassed")
        }
        XCTAssertEqual(device.outputGain[0] ?? 999, one.bypassedGainDb, accuracy: 0.001)
    }

    func testEngagingPutsTheCorrectionBack() async {
        let one = plan(speaker: 0, channel: 2, trim: -5,
                       originalGain: -2)
        let applier = applier()
        await applier.apply([one])

        let comparing = comparison([one])
        await comparing.setBypassed(true)
        await comparing.setBypassed(false)

        XCTAssertFalse(comparing.isBypassed)
        XCTAssertEqual(device.bands[2]?[0].freq, 63)
        XCTAssertEqual(device.bands[2]?[1].freq, 180)
        XCTAssertEqual(device.outputGain[0] ?? 999, one.compensatedGainDb,
                       accuracy: 0.001)
    }

    func testComparingRefusesADifferentDevice() async {
        let one = plan(speaker: 0, channel: 2)
        let applier = applier()
        await applier.apply([one])

        device.deviceSerial = "DEVICE-B"
        let comparing = comparison([one], serial: "DEVICE-A")
        await comparing.setBypassed(true)

        XCTAssertFalse(comparing.isBypassed)
        XCTAssertNotNil(comparing.failure)
        XCTAssertEqual(device.bands[2]?[0].freq, 63, "nothing should have moved")
    }

    func testAGainThatDoesNotReadBackIsReported() async {
        let one = plan(speaker: 0, channel: 2)
        let applier = applier()
        await applier.apply([one])

        device.corruptGainFor = 0
        let comparing = comparison([one])
        await comparing.setBypassed(true)

        // Reported rather than silently accepted: an unmatched comparison is
        // worse than none, because it reads as a verdict on the correction.
        XCTAssertNotNil(comparing.failure)
    }

    // MARK: - Refusals, before anything is written

    func testADifferentDeviceIsRefused() async {
        device.deviceSerial = "DEVICE-B"
        let applier = applier(serial: "DEVICE-A")

        await applier.apply([plan(speaker: 0, channel: 2)])

        guard case .refused(let reason) = applier.state else {
            return XCTFail("expected a refusal, got \(applier.state)")
        }
        XCTAssertTrue(reason.contains("not the device"), reason)
        XCTAssertTrue(device.log.isEmpty, "nothing may be written: \(device.log)")
    }

    func testChangedRoutingIsRefused() async {
        // A routing change invalidates an input-destination result even though
        // every band would write successfully.
        let applier = applier(routing: [[true, false], [false, true]])
        device.routingSnapshot = [[true, true], [false, true]]

        await applier.apply([plan(speaker: 0, channel: 2)])

        guard case .refused(let reason) = applier.state else {
            return XCTFail("expected a refusal, got \(applier.state)")
        }
        XCTAssertTrue(reason.contains("routing"), reason)
        XCTAssertTrue(device.log.isEmpty, "nothing may be written: \(device.log)")
    }

    func testADeviceThatCannotBeReadIsRefusedRatherThanRisked() async {
        // Without a snapshot there is no way back, so the write must not start.
        device.unreadableChannel = 2
        let applier = applier()

        await applier.apply([plan(speaker: 0, channel: 2)])

        guard case .refused(let reason) = applier.state else {
            return XCTFail("expected a refusal, got \(applier.state)")
        }
        XCTAssertTrue(reason.contains("no way back"), reason)
        XCTAssertTrue(device.log.isEmpty, "nothing may be written: \(device.log)")
    }

    func testAnEmptySelectionIsRefused() async {
        let applier = applier()
        await applier.apply([])
        guard case .refused = applier.state else {
            return XCTFail("expected a refusal, got \(applier.state)")
        }
    }

    // MARK: - Rollback

    func testABandThatReadsBackWrongRollsEverythingBack() async {
        device.corruptBand = (channel: 2, band: 1)
        let applier = applier()

        await applier.apply([plan(speaker: 0, channel: 2)])

        guard case .rolledBack(let reason) = applier.state else {
            return XCTFail("expected a rollback, got \(applier.state)")
        }
        XCTAssertTrue(reason.contains("Band 2"), reason)
        // The user's original bank is back, including the band that wrote fine.
        XCTAssertEqual(device.bands[2]?[0].freq, 4000)
        XCTAssertEqual(device.bands[2]?[0].gain, 5)
        XCTAssertEqual(device.outputGain[0] ?? 999, -2, accuracy: 0.001)
        XCTAssertTrue(applier.appliedPlans.isEmpty)
    }

    func testAFailureOnTheSecondChannelRestoresTheFirstToo() async {
        // Step 5 says restore all affected banks, not only the one that failed.
        device.corruptBand = (channel: 3, band: 0)
        let applier = applier()

        await applier.apply([plan(speaker: 0, channel: 2),
                             plan(speaker: 1, channel: 3)])

        guard case .rolledBack = applier.state else {
            return XCTFail("expected a rollback, got \(applier.state)")
        }
        XCTAssertEqual(device.bands[2]?[0].freq, 4000,
                       "the channel that succeeded must be rolled back as well")
        XCTAssertEqual(device.outputGain[0] ?? 999, -2, accuracy: 0.001)
        XCTAssertEqual(device.outputGain[1] ?? 999, -2, accuracy: 0.001)
    }

    func testACompensationThatReadsBackWrongAlsoRollsBack() async {
        // The compensation is part of the correction, not a decoration on it.
        device.corruptGainFor = 0
        let applier = applier()

        await applier.apply([plan(speaker: 0, channel: 2)])

        guard case .rolledBack(let reason) = applier.state else {
            return XCTFail("expected a rollback, got \(applier.state)")
        }
        XCTAssertTrue(reason.lowercased().contains("compensation"), reason)
        XCTAssertEqual(device.bands[2]?[0].freq, 4000)
    }

    // MARK: - Comparison rules

    func testAClearedBandOnlyHasToBeOff() async {
        // The firmware need not preserve a disabled band's leftover frequency
        // and Q, and demanding it would fail every apply for no reason.
        var stale = FilterParams()
        stale.type = .flat
        stale.freq = 12345
        stale.q = 9
        device.bands[2]?[5] = stale

        let applier = applier()
        await applier.apply([plan(speaker: 0, channel: 2)])

        XCTAssertEqual(applier.state, .applied)
    }
}
