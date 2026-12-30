import XCTest
@testable import DSPi_Console

/// Room correction against a board that behaves as firmware 1.1.7 does where it
/// matters here: linked channels follow each other's writes, and one band waits
/// in a single slot, unread, while any other is refused.
@MainActor
final class RoomCorrectionDeviceTests: XCTestCase {

    private final class Board: LinksFakeTransport {
        private let state = NSLock()
        private var bands: [UInt16: Data] = [:]
        private var gains: [Int: Float] = [:]
        private var links = ChannelLinkTable()
        private var isSlotTaken = false
        private var history: [(what: String, value: Float)] = []
        /// Refuses this band for good, as a board that is losing writes would.
        var lostBand: UInt16?

        let firstOutput = MAX_MATRIX_INPUTS

        func gain(_ channel: Int) -> Float { state.withLock { gains[channel] ?? 0 } }
        func band(_ channel: Int, _ band: Int) -> FilterParams? {
            state.withLock { bands[UInt16(channel << 8 | band)] }.flatMap(FilterParams.init(bandRecord:))
        }
        var storedLinks: ChannelLinkTable { state.withLock { links } }
        var writes: [(what: String, value: Float)] { state.withLock { history } }
        func forget() { state.withLock { history = [] } }

        override func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
            _ = take(VendorCommand((index & 0xFF00) | UInt16(request)), value, data)
        }

        override func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                                        completion: @escaping (LinkStatus) -> Void) {
            completion(take(VendorCommand((index & 0xFF00) | UInt16(request)), value, data))
        }

        private func take(_ command: VendorCommand, _ value: UInt16, _ data: Data) -> LinkStatus {
            state.lock(); defer { state.unlock() }
            let channel = Int(value >> 8), band = Int(value & 0xFF)
            func members(_ setting: LinkSettings, of channel: Int, band: Int = 0) -> [Int] {
                csTargetList(links.members(channel, setting, band: band))
            }
            func set(_ channel: Int, _ db: Float) {
                history.append(("gain \(channel)", db))
                let change = db - (gains[channel] ?? 0)
                let keeps = links.link(for: .gain, channel: channel)?.keep.contains(.gain) ?? false
                for member in members(.gain, of: channel) {
                    gains[member] = keeps ? (gains[member] ?? 0) + change : db
                }
            }
            switch command {
            case VC.FILTER.BAND, VC.FILTER.BAND_BYPASS:
                guard !isSlotTaken else { return .vcBusy }
                if value == lostBand { return .ok }
                isSlotTaken = true
                history.append(("band \(channel)", Float(band)))
                let isCrossover = band >= DSPViewModel.crossoverWireBand(0)
                let targets = members(isCrossover ? .crossover : .eq, of: channel, band: band)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.002) {
                    self.state.withLock {
                        for member in targets {
                            let address = UInt16(member << 8 | band)
                            if command == VC.FILTER.BAND {
                                self.bands[address] = data
                            } else {
                                self.bands[address]?[1] = data.first ?? 0
                            }
                        }
                        self.isSlotTaken = false
                    }
                }
            case VC.ROUTE.OUTPUT_GAIN:
                set(Int(value) + firstOutput, data.getFloat(at: 0))
            case VC.ROUTE.PREAMP:
                set(Int(value), data.getFloat(at: 0))
            case VC.LINK.CHANNEL_GAIN:
                let link = links.link(for: .gain, channel: Int(value))
                if let link, !link.keep.contains(.gain) { return .vcState }
                history.append(("gain \(value)", data.getFloat(at: 0)))
                gains[Int(value)] = data.getFloat(at: 0)
            case VC.LINK.ENTRY:
                guard let link = ChannelLink(data) else { return .vcLength }
                if link.isActive, !links.conflicts(link, at: Int(value)).links.isEmpty { return .vcValue }
                links[Int(value)] = link
            default:
                break
            }
            return .ok
        }

        override func getControlResult(request: UInt8, value: UInt16, index: UInt16,
                                       length: UInt16) -> Result<Data, LinkStatus> {
            state.lock(); defer { state.unlock() }
            func bytes(_ value: Float) -> Data { withUnsafeBytes(of: value.bitPattern) { Data($0) } }
            switch VendorCommand((index & 0xFF00) | UInt16(request)) {
            case VC.FILTER.BAND: return bands[value].map { .success($0) } ?? .failure(.error)
            case VC.ROUTE.OUTPUT_GAIN: return .success(bytes(gains[Int(value) + firstOutput] ?? 0))
            case VC.ROUTE.PREAMP: return .success(bytes(gains[Int(value)] ?? 0))
            case VC.ROUTE.MASTER_VOLUME: return .success(bytes(0))
            default: return .failure(.error)
            }
        }
    }

    private var board: Board!
    private var vm: DSPViewModel!
    private var journal: URL!

    /// Two outputs at different gains, linked in everything but their mute.
    override func setUp() async throws {
        continueAfterFailure = false
        board = Board()
        vm = DSPViewModel(transport: board)
        // The view model clears this once, on its first turn of the run loop.
        try await Task.sleep(nanoseconds: 100_000_000)
        vm.selectedDevice = DSPiDevice(serial: "TESTDEVICE000000", locationID: 0x1D10_0000)
        journal = FileManager.default.temporaryDirectory
            .appendingPathComponent("rc-device-\(UUID().uuidString).json")
        for channel in 0..<vm.numChannels {
            vm.channelData[channel] = Array(repeating: FilterParams(), count: 10)
            vm.xoverData[channel] = Array(repeating: FilterParams(), count: WIRE_MAX_XOVER_BANDS)
        }
        for output in 0..<2 {
            for band in 0..<10 {
                vm.setFilter(ch: channel(output), band: band, p: band == 0 ? peak(4000, 5) : FilterParams())
            }
            for band in 0..<WIRE_MAX_XOVER_BANDS {
                vm.setCrossoverBand(ch: channel(output), localBand: band, p: FilterParams())
            }
            await vm.writeOutputGain(output: output, db: Float(-2 * output))
        }
        var link = ChannelLink()
        link.channels = csTargetMask([channel(0), channel(1)])
        link.settings = [.eq, .crossover, .gain]
        link.eqBands = ChannelLink.allBands
        link.keep = .gain
        link.name = "Mains"
        await vm.setLinks(ChannelLinkTable([link]))
        XCTAssertEqual(board.storedLinks, vm.channelLinks)
        board.forget()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: journal)
    }

    private func channel(_ output: Int) -> Int { vm.eqChannel(forOutput: output) }

    private func peak(_ hz: Float, _ db: Float) -> FilterParams {
        var band = FilterParams()
        band.type = .peaking
        band.freq = hz
        band.q = 3
        band.gain = db
        return band
    }

    private func plan(_ output: Int, _ db: Float, trim: Double,
                      crossover: FilterParams? = nil) -> ChannelApplyPlan {
        ChannelApplyPlan(
            speakerIndex: output, destinationChannel: channel(output),
            destination: .outputGain(output: output),
            bands: [peak(63, db)] + Array(repeating: FilterParams(), count: 9),
            trimDb: trim, matchDb: 0, bypassDb: 0, levelBandHz: 200...4000,
            combinedPeakDb: -0.5, originalGainDb: vm.outputGainDB[output],
            crossover: crossover.map {
                .init(channel: channel(output),
                      bands: [$0] + Array(repeating: FilterParams(), count: WIRE_MAX_XOVER_BANDS - 1))
            })
    }

    private func applier() -> CorrectionApplier {
        CorrectionApplier(target: vm, expectedSerial: vm.deviceSerial,
                          expectedRouting: vm.routingSnapshot)
    }

    // MARK: - Applying

    func testLinkedChannelsEachGetTheirOwnCorrection() async {
        let applier = applier()
        await applier.apply([plan(0, -6, trim: -1.234), plan(1, -3, trim: -2.345)])

        XCTAssertEqual(applier.state, .applied)
        XCTAssertEqual(board.band(channel(0), 0)?.gain, -6)
        XCTAssertEqual(board.band(channel(1), 0)?.gain, -3)
        XCTAssertEqual(board.gain(channel(0)), -1.234, accuracy: 1e-5)
        XCTAssertEqual(board.gain(channel(1)), -4.345, accuracy: 1e-5)
        let link = board.storedLinks[0]
        XCTAssertEqual(link.settings, [.crossover, .gain], "what they can still share")
        XCTAssertEqual(link.name, "Mains")
        XCTAssertEqual(board.storedLinks, vm.channelLinks)
    }

    func testAFailedApplyPutsTheLinksBackToo() async {
        let links = vm.channelLinks
        board.lostBand = DSPViewModel.filterBandAddress(ch: channel(1), band: 0)
        let applier = applier()
        await applier.apply([plan(0, -6, trim: -1), plan(1, -3, trim: -2)])

        guard case .rolledBack = applier.state else {
            return XCTFail("expected a rollback, got \(applier.state)")
        }
        await vm.finishWrites()
        XCTAssertEqual(board.storedLinks, links)
        XCTAssertEqual(vm.channelLinks, links)
        for output in 0..<2 {
            XCTAssertEqual(board.band(channel(output), 0)?.gain, 5)
            XCTAssertEqual(board.gain(channel(output)), Float(-2 * output), accuracy: 1e-5)
        }
    }

    func testACrossoverStaysLinkedOnlyWhileItIsTheSame() {
        var highPass = FilterParams()
        highPass.type = .lr4_hp
        highPass.freq = 80
        var higher = highPass
        higher.freq = 100
        func kept(_ plans: [ChannelApplyPlan]) -> Bool {
            vm.channelLinks.separated(for: plans)[0].settings.contains(.crossover)
        }
        XCTAssertTrue(kept([plan(0, -6, trim: 0), plan(1, -3, trim: 0)]))
        XCTAssertTrue(kept([plan(0, -6, trim: 0, crossover: highPass),
                            plan(1, -3, trim: 0, crossover: highPass)]))
        XCTAssertFalse(kept([plan(0, -6, trim: 0, crossover: highPass),
                             plan(1, -3, trim: 0, crossover: higher)]))
        XCTAssertFalse(kept([plan(0, -6, trim: 0, crossover: highPass)]))
    }

    func testLinksElsewhereAreLeftAlone() {
        XCTAssertEqual(vm.channelLinks.separated(for: [plan(2, -6, trim: 0)]), vm.channelLinks)
    }

    func testTheOutputIsNeverLouderOnTheWay() async {
        // Down: the gain makes room first. Up: the filters have landed first.
        await vm.setLinks(ChannelLinkTable())
        let one = plan(0, -6, trim: -9)
        for (gain, from, gainIsFirst) in [(Float(-9), Float(0), true), (0, -9, false)] {
            board.forget()
            await vm.writeBank(one.bands, to: one.destinationChannel,
                               destination: one.destination, gainDb: gain, from: from)
            await vm.finishWrites()
            let order = board.writes.map(\.what)
            XCTAssertEqual(order.count, 11, "\(order)")
            XCTAssertEqual(gainIsFirst ? order.first : order.last, "gain \(channel(0))", "\(order)")
        }
    }

    func testComparingEndsWhereItWasLastAsked() async {
        let one = plan(0, -6, trim: -1)
        await applier().apply([one])
        let comparison = CorrectionComparison(target: vm, expectedSerial: vm.deviceSerial,
                                              plans: [one])
        let first = Task { await comparison.setBypassed(true) }
        while !comparison.isSwitching { await Task.yield() }
        await comparison.setBypassed(false)
        await first.value

        XCTAssertFalse(comparison.isBypassed)
        XCTAssertFalse(comparison.isSwitching)
        XCTAssertNil(comparison.failure)
        XCTAssertEqual(board.band(channel(0), 0)?.gain, -6)
        XCTAssertEqual(board.gain(channel(0)), one.compensatedGainDb, accuracy: 1e-5)
    }

    // MARK: - Measuring

    func testMeasuringLeavesALinkedPairExactlyAsItWas() async throws {
        // One of the pair is bypassed by hand, which a link would undo when the
        // other one's bands go back.
        await vm.setLinks(ChannelLinkTable())
        vm.setBandBypass(ch: channel(1), band: 0, bypass: true)
        var link = ChannelLink()
        link.channels = csTargetMask([channel(0), channel(1)])
        link.settings = .eq
        link.eqBands = ChannelLink.allBands
        let links = ChannelLinkTable([link])
        await vm.setLinks(links)

        let preparation = DSPiDevicePreparation(vm: vm, journal: MeasurementStateJournal(url: journal))
        preparation.settleSeconds = 0
        try await preparation.prepare(mode: .outputChannels, correctedChannels: [])
        XCTAssertEqual(board.storedLinks, ChannelLinkTable())
        try await preparation.configure(path: ForcedPath(
            driveInput: 0, targetOutput: 0, bypassInputBank: 0,
            bypassOutputBank: 0, bypassCrossoversOn: []))
        XCTAssertEqual(board.band(channel(0), 0)?.bypass, true)
        await preparation.restore()

        XCTAssertEqual(board.band(channel(0), 0)?.bypass, false)
        XCTAssertEqual(board.band(channel(1), 0)?.bypass, true)
        XCTAssertEqual(board.storedLinks, links)
    }
}
