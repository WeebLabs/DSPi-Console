import XCTest
@testable import DSPi_Console

/// Which channels each function takes, what survives a change of function, and
/// the title a display page draws on its own.  No device.
final class ControlSurfaceChannelsTests: XCTestCase {

    private let rp2350 = CsChannelLayout(inputCount: 8, outputCount: 8)
    private let rp2040 = CsChannelLayout(inputCount: 2, outputCount: 4)

    private func noun(_ kind: UInt8, _ count: Int) -> CsNounDesc {
        CsNounDesc(actions: 0x0FFF, targetKind: kind, targetCount: UInt8(count))
    }
    private var input: CsNounDesc { noun(CS_TARGET_INPUT_CH, 8) }
    private var output: CsNounDesc { noun(CS_TARGET_OUTPUT_CH, 8) }
    private var dsp: CsNounDesc { noun(CS_TARGET_DSP_CH, 16) }
    private var band: CsNounDesc { noun(CS_TARGET_DSP_BAND, 16) }
    private var aux: CsNounDesc { noun(CS_TARGET_AUX, 16) }
    private let plain = CsNounDesc(actions: 0x0FFF)

    // MARK: Options

    func testChoicesPerFunction() {
        XCTAssertEqual(rp2350.choices(input, noun: CS_NOUN_PREAMP, band: 0), Array(0..<8))
        XCTAssertEqual(rp2350.choices(output, noun: CS_NOUN_OUTPUT_GAIN, band: 0), Array(0..<8))
        XCTAssertEqual(rp2350.choices(dsp, noun: CS_NOUN_LEVEL, band: 0), Array(0..<16))
        XCTAssertEqual(rp2350.choices(plain, noun: CS_NOUN_MASTER_VOLUME, band: 0), [])
        XCTAssertEqual(rp2040.choices(noun(CS_TARGET_OUTPUT_CH, 4), noun: CS_NOUN_OUTPUT_GAIN, band: 0), Array(0..<4))
        XCTAssertEqual(rp2040.choices(noun(CS_TARGET_DSP_CH, 6), noun: CS_NOUN_LEVEL, band: 0), Array(0..<6))
        // The descriptor's own count still limits the list.
        XCTAssertEqual(rp2350.choices(noun(CS_TARGET_OUTPUT_CH, 3), noun: CS_NOUN_OUTPUT_GAIN, band: 0), [0, 1, 2])
    }

    func testChoicesPerBand() {
        XCTAssertEqual(rp2350.choices(band, noun: CS_NOUN_FILTER_FREQ, band: 9), Array(0..<16))
        XCTAssertEqual(rp2350.choices(band, noun: CS_NOUN_FILTER_FREQ, band: 20), Array(8..<16))
        XCTAssertEqual(rp2350.choices(band, noun: CS_NOUN_FILTER_BYPASS, band: 23), Array(8..<16))
        XCTAssertEqual(rp2350.choices(band, noun: CS_NOUN_FILTER_Q, band: 20), [], "only frequency and bypass")
        XCTAssertEqual(rp2350.choices(band, noun: CS_NOUN_FILTER_FREQ, band: 12), [])
        XCTAssertEqual(rp2040.choices(noun(CS_TARGET_DSP_BAND, 6), noun: CS_NOUN_FILTER_FREQ, band: 21), [2, 3, 4, 5])
    }

    func testBandsAreValidOnEverySelectedChannel() {
        let peq = Array(0..<10), all = peq + [20, 21, 22, 23]
        XCTAssertEqual(rp2350.bands(band, noun: CS_NOUN_FILTER_FREQ, targets: 0x0300), all)
        XCTAssertEqual(rp2350.bands(band, noun: CS_NOUN_FILTER_FREQ, targets: 0x0301), peq)
        XCTAssertEqual(rp2350.bands(band, noun: CS_NOUN_FILTER_Q, targets: 0x0300), peq)
        XCTAssertEqual(rp2350.bands(band, noun: CS_NOUN_FILTER_FREQ, targets: 0), all)
        XCTAssertEqual(rp2350.bands(output, noun: CS_NOUN_OUTPUT_GAIN, targets: 1), [])
    }

    func testProblems() {
        XCTAssertNil(rp2350.problem(0, plain, noun: CS_NOUN_MASTER_VOLUME, band: 0))
        XCTAssertNil(rp2350.problem(0xFF, output, noun: CS_NOUN_OUTPUT_GAIN, band: 0))
        XCTAssertNotNil(rp2350.problem(0, output, noun: CS_NOUN_OUTPUT_GAIN, band: 0))
        XCTAssertNotNil(rp2350.problem(0x0100, output, noun: CS_NOUN_OUTPUT_GAIN, band: 0))
        XCTAssertNotNil(rp2350.problem(0x0101, band, noun: CS_NOUN_FILTER_FREQ, band: 20))
        XCTAssertNil(rp2350.problem(0x10, aux, noun: CS_NOUN_AUX, band: 0))
        XCTAssertNotNil(rp2350.problem(0x11, aux, noun: CS_NOUN_AUX, band: 0))
    }

    // MARK: Changing the function

    func testFunctionChangeKeepsWhatFits() {
        func change(_ t: UInt16, _ b: Int = 0, _ old: CsNounDesc?, _ new: CsNounDesc, _ n: Int)
            -> (targets: UInt16, band: Int, dropped: [Int]) {
            rp2350.retarget(t, band: b, from: old, to: new, noun: n)
        }
        // Same space, and output numbering against combined numbering both ways.
        XCTAssertEqual(change(0b1010, 0, output, output, CS_NOUN_OUTPUT_MUTE).targets, 0b1010)
        XCTAssertEqual(change(0b11, 0, output, dsp, CS_NOUN_LEVEL).targets, 0x0300)
        XCTAssertEqual(change(0b11, 0, input, dsp, CS_NOUN_LEVEL).targets, 0b11)
        let toOutput = change(0x0303, 0, dsp, output, CS_NOUN_OUTPUT_GAIN)
        XCTAssertEqual(toOutput.targets, 0b11)
        XCTAssertEqual(toOutput.dropped, [0, 1], "In 1 and In 2")
        let toInput = change(0x0303, 0, dsp, input, CS_NOUN_PREAMP)
        XCTAssertEqual(toInput.targets, 0b11)
        XCTAssertEqual(toInput.dropped, [8, 9])
        // Input 1 is not output 1: nothing carries over, and nothing is guessed.
        let none = change(0b1, 0, input, output, CS_NOUN_OUTPUT_GAIN)
        XCTAssertEqual(none.targets, 0)
        XCTAssertEqual(none.dropped, [0])
        // From a function with no channels, start on the first.
        XCTAssertEqual(change(0, 0, plain, output, CS_NOUN_OUTPUT_GAIN).targets, 1)
        XCTAssertEqual(change(0b111, 0, output, plain, CS_NOUN_MASTER_VOLUME).targets, 0)
        // An aux slot number is never a channel number.
        XCTAssertEqual(change(0b100, 0, aux, output, CS_NOUN_OUTPUT_GAIN).targets, 0)
        XCTAssertEqual(change(0b100, 0, aux, aux, CS_NOUN_AUX_LEVEL).targets, 0b100)
    }

    func testFunctionChangeMovesABandThatNoLongerFits() {
        let kept = rp2350.retarget(0x0300, band: 21, from: band, to: band, noun: CS_NOUN_FILTER_BYPASS)
        XCTAssertEqual(kept.band, 21)
        let moved = rp2350.retarget(0x0300, band: 21, from: band, to: band, noun: CS_NOUN_FILTER_Q)
        XCTAssertEqual(moved.targets, 0x0300)
        XCTAssertEqual(moved.band, 0)
        XCTAssertEqual(moved.dropped, [])
    }

    // MARK: Text

    func testSummary() {
        func name(_ i: Int) -> String { "C\(i)" }
        XCTAssertEqual(rp2350.summary(0, output, name: name), "No Channels")
        XCTAssertEqual(rp2350.summary(0b100, output, name: name), "C2")
        XCTAssertEqual(rp2350.summary(0b111, output, name: name), "C0, C1, C2")
        XCTAssertEqual(rp2350.summary(0b1111, output, name: name), "4 Channels")
        XCTAssertEqual(rp2350.summary(0xFF, output, name: name), "All Outputs")
        XCTAssertEqual(rp2350.summary(0xFF, dsp, name: name), "All Inputs")
        XCTAssertEqual(rp2350.summary(0xFF00, dsp, name: name), "All Outputs")
        XCTAssertEqual(rp2350.summary(0xFFFF, dsp, name: name), "All Channels")
    }

    /// A count stands in for a list too long to read, and the names stay available.
    func testLongNamesCollapseToACount() {
        func long(_ i: Int) -> String { "Subwoofer Front \(i)" }
        XCTAssertEqual(rp2350.summary(0b1, output, name: long), "Subwoofer Front 0")
        XCTAssertEqual(rp2350.summary(0b11, output, name: long), "2 Channels")
        XCTAssertEqual(rp2350.collapsedNames(0b11, output, name: long), "Subwoofer Front 0, Subwoofer Front 1")
        XCTAssertNil(rp2350.collapsedNames(0b1, output, name: long))
        XCTAssertNil(rp2350.collapsedNames(0xFF, output, name: long), "All Outputs says it already")
        XCTAssertNil(rp2350.collapsedNames(0, output, name: long))
    }

    func testCrossoverNoteNeedsAnInputAndABandFunction() {
        XCTAssertTrue(rp2350.inputsHideCrossover(0x0101, band, noun: CS_NOUN_FILTER_FREQ))
        XCTAssertFalse(rp2350.inputsHideCrossover(0x0100, band, noun: CS_NOUN_FILTER_FREQ))
        XCTAssertFalse(rp2350.inputsHideCrossover(0x0001, band, noun: CS_NOUN_FILTER_Q))
        XCTAssertFalse(rp2350.inputsHideCrossover(0x0001, dsp, noun: CS_NOUN_LEVEL))
    }

    /// An RP2040's six channels while the platform name is still unknown, which
    /// makes the app assume eight inputs.
    func testMoreInputsThanChannelsIsHarmless() {
        let six = noun(CS_TARGET_DSP_BAND, 6)
        XCTAssertEqual(rp2350.summary(0b11, six) { "C\($0)" }, "C0, C1")
        XCTAssertEqual(rp2350.choices(six, noun: CS_NOUN_FILTER_FREQ, band: 20), [])
        XCTAssertEqual(rp2350.retarget(0b11, band: 0, from: six, to: output, noun: CS_NOUN_OUTPUT_GAIN).dropped, [0, 1])
    }

    private func title(_ n: Int, _ targets: UInt16, _ nd: CsNounDesc, index: UInt8 = 0, columns: Int = 21,
                       aux: String = "") -> String {
        CsPageLabel.automatic(CsDisplayPage(noun: UInt8(n), index: index, targets: targets, flags: CS_DPAGE_ACTIVE),
                              nd: nd, layout: rp2350, columns: columns) { _ in aux }
    }

    func testAutomaticLabels() {
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0b100, output), "Out3 Gain")
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0b1111, output), "Out1-4 Gain")
        XCTAssertEqual(title(CS_NOUN_OUTPUT_MUTE, 0b11, output), "Out1,2 Mute")
        XCTAssertEqual(title(CS_NOUN_PREAMP, 0b101, input), "In1,3 Preamp")
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0xFF, output), "All Out Gain")
        XCTAssertEqual(title(CS_NOUN_LEVEL, 0xFFFF, dsp), "All Ch Level")
        XCTAssertEqual(title(CS_NOUN_FILTER_FREQ, 0x0300, band, index: 3), "Out1,2 B4 Freq")
        XCTAssertEqual(title(CS_NOUN_FILTER_FREQ, 0x3F00, band, index: 20), "Out1-6 X1 Freq")
        XCTAssertEqual(title(CS_NOUN_FILTER_FREQ, 0b100, band, index: 3), "In3 B4 Freq")
        XCTAssertEqual(title(CS_NOUN_LEVEL, 0x00FF, dsp), "All In Level")
        XCTAssertEqual(title(CS_NOUN_LEVEL, 0xFF00, dsp), "All Out Level")
        XCTAssertEqual(title(CS_NOUN_LEVEL, 0x0101, dsp), "2 ch Level")
        XCTAssertEqual(title(CS_NOUN_MASTER_VOLUME, 0, plain), "Max Volume")
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0, output), "Gain")
    }

    /// A list too long for the panel's row becomes a count.
    func testAutomaticLabelFallsBackToACount() {
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0b0101_0111, output), "Out1,2,3,5,7 Gain")
        XCTAssertEqual(title(CS_NOUN_OUTPUT_GAIN, 0b0101_0111, output, columns: 16), "5 ch Gain")
        XCTAssertEqual(title(CS_NOUN_FILTER_FREQ, 0x5700, band, index: 3, columns: 16), "5 ch B4 Freq")
        XCTAssertEqual(csDisplayColumns(CS_DISP_MODEL_LCD1602), 16)
        XCTAssertEqual(csDisplayColumns(CS_DISP_MODEL_LCD2004), 20)
        XCTAssertEqual(csDisplayColumns(CS_DISP_MODEL_SSD1306_128X64), 21)
    }

    func testAuxLabels() {
        XCTAssertEqual(title(CS_NOUN_AUX, 0b1000, aux), "Aux 4")
        XCTAssertEqual(title(CS_NOUN_AUX_LEVEL, 0b1000, aux), "Aux 4 Level")
        XCTAssertEqual(title(CS_NOUN_AUX_LEVEL, 0b1000, aux, aux: "Lamp"), "Lamp Level")
    }

    func testTextPagesDrawNoTitle() {
        for n in [CS_NOUN_BT_NOW_PLAYING, CS_NOUN_BT_TRACK, CS_NOUN_WIFI_STATUS] {
            XCTAssertFalse(CsPageLabel.drawsTitle(n))
        }
        XCTAssertTrue(CsPageLabel.drawsTitle(CS_NOUN_OUTPUT_GAIN))
        XCTAssertEqual(CsPageLabel.nounLabels.count, 116)
    }
}
