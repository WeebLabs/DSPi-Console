import XCTest
@testable import DSPi_Console

/// Pins how precisely gains reach the DSPi (automated_room_correction_spec.md
/// section 7.4).
///
/// Bands carry float32, so the 0.1 dB grid `setFilter` once had cost corrections
/// up to 0.363 dB of avoidable error, worst on shelves. A thousandth of a dB is
/// far below that. The app's own gain controls do step by 0.1 dB, which would
/// make Apply fail its read-back, so room correction writes its gains itself.
@MainActor
final class FilterGainPrecisionTests: XCTestCase {

    /// A view model on an inert USB device: the default one opens a DSPi that is
    /// plugged in, and these would write to it.
    private func makeViewModel() -> DSPViewModel {
        DSPViewModel(transport: USBDevice(startMonitoring: false))
    }

    private func band(_ type: FilterType, gain: Float) -> FilterParams {
        var band = FilterParams()
        band.type = type
        band.freq = 63
        band.q = 4.2
        band.gain = gain
        return band
    }

    func testBandGainsAreNotPulledToATenthOfADb() throws {
        let vm = makeViewModel()
        for (index, gain) in [Float(-3.14159), 2.05, 0.0333333, -11.987654].enumerated() {
            vm.setFilter(ch: 0, band: index, p: band(index == 1 ? .lowShelf : .peaking, gain: gain))
            let stored = try XCTUnwrap(vm.channelData[0]?[index].gain)
            XCTAssertEqual(stored, gain, accuracy: 0.0006)
        }
    }

    func testABandSurvivesTheWire() throws {
        for original in [band(.peaking, gain: -3.142), band(.lr4_hp, gain: 0),
                         band(.linkwitzTransform, gain: 28)] {
            let decoded = try XCTUnwrap(FilterParams(
                bandRecord: DSPViewModel.filterBandRecord(original)))
            XCTAssertEqual(decoded.type, original.type)
            XCTAssertEqual(decoded.freq, original.freq)
            XCTAssertEqual(decoded.q, original.q)
            XCTAssertEqual(decoded.gain, original.gain)
            XCTAssertEqual(decoded.bypass, original.bypass)
            XCTAssertEqual(decoded.qp, original.qp, accuracy: 0.002)
        }
        XCTAssertNil(FilterParams(bandRecord: Data(count: 15)))
    }

    func testRoomCorrectionWritesItsGainsExactly() async {
        let vm = makeViewModel()
        await vm.writeOutputGain(output: 1, db: -2.0712)
        await vm.writeInputPreamp(channel: 0, db: -3.4648)
        XCTAssertEqual(vm.outputGainDB[1], -2.0712)
        XCTAssertEqual(vm.preampDB[0], -3.4648)
    }

    /// `-0.0 == 0.0`, but it reads "-0.0" on screen.
    func testNegativeZeroIsNormalized() async {
        let vm = makeViewModel()
        vm.setFilter(ch: 0, band: 2, p: band(.peaking, gain: -0.0))
        await vm.writeOutputGain(output: 3, db: -0.0)
        await vm.writeInputPreamp(channel: 1, db: -0.0)
        XCTAssertEqual(vm.channelData[0]?[2].gain.sign, .plus)
        XCTAssertEqual(vm.outputGainDB[3].sign, .plus)
        XCTAssertEqual(vm.preampDB[1].sign, .plus)
    }

    /// Apply verifies against the device, not against what this app just wrote
    /// into its own cache, which would verify nothing.
    func testApplyReadBackDoesNotConsultTheCache() async {
        let vm = makeViewModel()
        vm.setFilter(ch: 0, band: 0, p: band(.peaking, gain: -6))
        await vm.writeOutputGain(output: 0, db: -4.25)

        // With no device attached the transfers fail, so an honest read is nil.
        let band = await vm.readBand(channel: 0, band: 0)
        let gain = await vm.readOutputGain(output: 0)
        let preamp = await vm.readInputPreamp(channel: 0)
        XCTAssertNil(band)
        XCTAssertNil(gain)
        XCTAssertNil(preamp)
    }
}
