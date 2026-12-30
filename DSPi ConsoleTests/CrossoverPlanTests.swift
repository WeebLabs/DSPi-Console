import XCTest
@testable import DSPi_Console

final class CrossoverPlanTests: XCTestCase {

    private let frequencies = (0..<960).map { 20 * pow(2, Double($0) / 96) }

    private func band(_ type: FilterType, _ hz: Float, bypass: Bool = false) -> FilterParams {
        var band = FilterParams()
        band.type = type
        band.freq = hz
        band.bypass = bypass
        return band
    }

    private func bank(_ bands: FilterParams...) -> [FilterParams] {
        bands + Array(repeating: FilterParams(), count: 4 - bands.count)
    }

    /// A response that rolls off through real filters.
    private func response(_ bands: FilterParams..., level: Double = 80) -> [Double] {
        frequencies.map { level + Double(DSPMath.responseAt(freq: Float($0), filters: bands)) }
    }

    func testAChannelIsCorrectedALittlePastItsCrossover() {
        let high = CrossoverPlan.correctedRange(bank(band(.lr4_hp, 80)))
        XCTAssertEqual(high.lowerBound, 80 / 2.0.squareRoot(), accuracy: 1.5)
        XCTAssertEqual(high.upperBound, 24000, accuracy: 400)
        let low = CrossoverPlan.correctedRange(bank(band(.lr4_lp, 80)))
        XCTAssertEqual(low.upperBound, 80 * 2.0.squareRoot(), accuracy: 2)
    }

    func testABypassedCrossoverLimitsNothing() {
        XCTAssertEqual(CrossoverPlan.correctedRange(bank(band(.lr4_hp, 80, bypass: true))),
                       10...24000)
    }

    func testAnInvertedBandPassDoesNotTrap() {
        XCTAssertEqual(CrossoverPlan.correctedRange(bank(band(.lr4_hp, 2000),
                                                         band(.lr4_lp, 80))), 10...24000)
    }

    func testABandHiddenFromTheGraphStillCounts() {
        var hidden = band(.lr4_hp, 80)
        hidden.active = false
        let response = CrossoverPlan.responseDb(bank(hidden), frequencies: [80, 1000])
        XCTAssertEqual(response[0], -6, accuracy: 0.1)
        XCTAssertEqual(response[1], 0, accuracy: 0.1)
    }

    func testReplacingKeepsTheOtherSideAndIsStable() throws {
        let sub = bank(band(.bw2_hp, 20), band(.lr2_lp, 120))
        let once = try XCTUnwrap(CrossoverPlan.replacing(sub, lowPass: true, hz: 80))
        XCTAssertEqual(once[0], sub[0], "the subsonic filter stays")
        XCTAssertEqual(once[1].type, .lr4_lp)
        XCTAssertEqual(CrossoverPlan.replacing(once, lowPass: true, hz: 80), once)
    }

    func testAFullBankHasNoRoom() {
        let full = [band(.lr4_lp, 80), band(.lr4_lp, 90), band(.lr4_lp, 100), band(.lr4_lp, 110)]
        XCTAssertNil(CrossoverPlan.replacing(full, lowPass: false, hz: 80))
    }

    private var subwoofer: [Double] { response(band(.bw4_hp, 25), band(.bw4_lp, 200)) }

    func testLargeSpeakersGetEightyHertz() throws {
        let result = try XCTUnwrap(CrossoverPlan.suggest(
            speakers: [(response(band(.bw2_hp, 40)), 10)], subwoofers: [subwoofer],
            frequencies: frequencies))
        XCTAssertEqual(result.hz, 80)
        XCTAssertFalse(result.leavesAGap)
    }

    func testSmallSpeakersGetAHigherOneFromTheWeakest() throws {
        let result = try XCTUnwrap(CrossoverPlan.suggest(
            speakers: [(response(band(.bw2_hp, 40)), 10), (response(band(.bw2_hp, 110)), 10)],
            subwoofers: [subwoofer], frequencies: frequencies))
        XCTAssertGreaterThan(result.hz, 100)
        XCTAssertLessThanOrEqual(result.hz, 150)
    }

    func testAGapIsReported() throws {
        let result = try XCTUnwrap(CrossoverPlan.suggest(
            speakers: [(response(band(.bw4_hp, 160)), 10)],
            subwoofers: [response(band(.bw4_lp, 80))], frequencies: frequencies))
        XCTAssertTrue(result.leavesAGap)
    }

    func testARoomDipIsNotTheEndOfASpeaker() throws {
        var dip = band(.peaking, 90)
        dip.q = 6
        dip.gain = -18
        let low = try XCTUnwrap(CrossoverPlan.lowLimit(
            response(band(.bw2_hp, 40), dip), frequencies: frequencies, sweptFromHz: 10))
        XCTAssertLessThan(low, 50)
    }

    func testASubwoofersRangeIsItsOwn() throws {
        let range = try XCTUnwrap(CrossoverPlan.subwooferRange(subwoofer,
                                                               frequencies: frequencies))
        XCTAssertEqual(range.lowerBound, 23, accuracy: 4)
        XCTAssertEqual(range.upperBound, 220, accuracy: 30)
    }
}
