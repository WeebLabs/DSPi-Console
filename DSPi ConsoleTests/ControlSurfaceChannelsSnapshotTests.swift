import XCTest
import SwiftUI
@testable import DSPi_Console

/// Renders the channel picker, its popover content and the page label field, dark.
@MainActor
final class ControlSurfaceChannelsSnapshotTests: XCTestCase {

    private let layout = CsChannelLayout(inputCount: 8, outputCount: 8)

    private func name(_ dsp: Int) -> String {
        switch dsp {
        case 0: return "USB L"
        case 1: return "USB R"
        case 8: return "Front L"
        case 9: return "Front R"
        case 14: return "Subwoofer Front Left"
        case 15: return "Subwoofer Front Right"
        default: return dsp < 8 ? "Input \(dsp + 1)" : "Output \(dsp - 7)"
        }
    }

    private func checklist(_ kind: UInt8, _ count: UInt8, noun: Int, band: Int = 0, targets: UInt16) -> some View {
        CsChannelChecklist(nd: CsNounDesc(actions: 0x0FFF, targetKind: kind, targetCount: count), noun: noun, band: band,
                           layout: layout, name: { self.name(kind == CS_TARGET_OUTPUT_CH ? $0 + 8 : $0) },
                           targets: targets, onChange: { _ in })
    }

    func testChecklist() {
        let view = HStack(alignment: .top, spacing: 24) {
            checklist(CS_TARGET_OUTPUT_CH, 8, noun: CS_NOUN_OUTPUT_GAIN, targets: 0b1100_0011)
            checklist(CS_TARGET_DSP_CH, 16, noun: CS_NOUN_LEVEL, targets: 0x0301)
            checklist(CS_TARGET_DSP_BAND, 16, noun: CS_NOUN_FILTER_FREQ, band: 20, targets: 0x0300)
        }
        DarkSnapshot.write(view, name: "cs-channel-checklist", size: CGSize(width: 1100, height: 420))
    }

    func testPickerAndLabelField() {
        let out = CsNounDesc(actions: 0x0FFF, targetKind: CS_TARGET_OUTPUT_CH, targetCount: 8)
        let view = VStack(alignment: .leading, spacing: 10) {
            ForEach([0, 0b1, 0b11, 0b1100_0001, 0b0011_1111, 0xFF] as [UInt16], id: \.self) { t in
                HStack {
                    CsChannelPicker(nd: out, noun: CS_NOUN_OUTPUT_GAIN, band: 0, layout: self.layout,
                                    name: { self.name($0 + 8) }, targets: t, onChange: { _ in })
                    Picker("", selection: .constant(0)) { Text("Output Gain").tag(0) }.labelsHidden().fixedSize()
                }
            }
            CsPageLabelField(label: "", automatic: "Out1-4 Gain", onCommit: { _ in }).frame(width: 150)
            CsPageLabelField(label: "Movie Trim", automatic: "Out1-4 Gain", onCommit: { _ in }).frame(width: 150)
        }
        .padding(16)
        DarkSnapshot.write(view, name: "cs-channel-picker", size: CGSize(width: 460, height: 320))
    }
}
