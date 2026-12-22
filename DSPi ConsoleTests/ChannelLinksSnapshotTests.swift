import SwiftUI
import XCTest
@testable import DSPi_Console

/// Renders the link control, its popover and linked rows in the channel list, dark.
@MainActor
final class ChannelLinksSnapshotTests: XCTestCase {

    private func makeVM() -> DSPViewModel {
        let vm = DSPViewModel(transport: LinksFakeTransport())
        for ch in 0..<vm.numChannels {
            vm.channelData[ch] = [FilterParams](repeating: FilterParams(), count: 10)
            vm.xoverData[ch] = [FilterParams](repeating: FilterParams(), count: WIRE_MAX_XOVER_BANDS)
        }
        vm.firmwareWireFormatVersion = WIRE_FORMAT_VERSION
        let a = vm.chOut1
        vm.outputEnabled = vm.outputEnabled.map { _ in true }
        vm.channelNames[a] = "Woofer L"
        vm.channelNames[a + 1] = "Woofer R"
        vm.channelNames[a + 2] = "Tweeter L"
        vm.channelNames[a + 3] = "Tweeter R"
        vm.outputGainDB[1] = -1.5
        var woofers = vm.channelLinks.starting(csTargetMask([a, a + 1]), input: false)
        woofers.name = "Woofers"
        woofers.setBand(6, false)
        var tweeters = vm.channelLinks.starting(csTargetMask([a + 2, a + 3]), input: false)
        tweeters.keep = []
        var both = ChannelLink()
        both.channels = csTargetMask([a + 1, a + 4])
        both.settings = .delay
        vm.channelLinks[0] = woofers
        vm.channelLinks[1] = tweeters
        vm.channelLinks[2] = both
        vm.outputGainDB[2] = -4
        return vm
    }

    func testPopover() {
        let vm = makeVM(), a = vm.chOut1
        let view = HStack(alignment: .top, spacing: 16) {
            ForEach([a, a + 1, a + 2, a + 4, a + 6, 0], id: \.self) { ch in
                VStack(alignment: .leading) {
                    ChannelLinkControl(vm: vm, channel: ch)
                    ChannelLinkPanel(vm: vm, channel: ch, close: {})
                        .background(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
                }
            }
        }.padding(16)
        DarkSnapshot.write(view, name: "channel-link-popover", size: CGSize(width: 1690, height: 560))
    }

    func testChannelListRows() {
        let vm = makeVM()
        let out = CsNounDesc(actions: 0x0FFF, targetKind: CS_TARGET_OUTPUT_CH, targetCount: 8)
        let layout = vm.csChannelLayout
        let view = HStack(alignment: .top, spacing: 24) {
            ForEach([CS_NOUN_OUTPUT_GAIN, CS_NOUN_OUTPUT_DELAY, CS_NOUN_OUTPUT_ENABLE], id: \.self) { noun in
                VStack(alignment: .leading) {
                    CsChannelPicker(nd: out, noun: noun, band: 0, layout: layout, name: { vm.linkChannelName($0 + vm.chOut1) },
                                    targets: 0b10011, onChange: { _ in })
                    CsChannelChecklist(nd: out, noun: noun, band: 0, layout: layout, name: { vm.linkChannelName($0 + vm.chOut1) },
                                       targets: 0b10011, onChange: { _ in })
                }
            }
        }.padding(16)
        DarkSnapshot.write(view, name: "cs-linked-rows", size: CGSize(width: 1150, height: 330))
    }
}
