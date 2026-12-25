import Combine
import XCTest
@testable import DSPi_Console

/// A device that accepts every command and remembers it.
final class LinksFakeTransport: DeviceTransport {
    struct Sent: Equatable { let command: VendorCommand; let value: UInt16; let data: Data }
    private let lock = NSLock()
    private var _sent: [Sent] = []
    var sent: [Sent] { lock.lock(); defer { lock.unlock() }; return _sent }
    var serial = "LINKTEST-\(UUID().uuidString)"

    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool { true }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .paged(major: 1, minor: 0) }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(deviceProtocol).eraseToAnyPublisher() }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        lock.lock(); _sent.append(Sent(command: VendorCommand((index & 0xFF00) | UInt16(request)), value: value, data: data)); lock.unlock()
    }
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        sendControlRequest(request: request, value: value, index: index, data: data)
        completion(.ok)
    }
    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> { .failure(.error) }
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }
}

/// Channel links: the record, the one-link rule, and what a write to a linked
/// channel does.  The rules mirror the firmware's tools/links_test.  No device.
final class ChannelLinksTests: XCTestCase {

    private func link(_ channels: [Int], _ settings: LinkSettings, keep: LinkSettings = [], bands: UInt16 = ChannelLink.allBands,
                      name: String = "") -> ChannelLink {
        var l = ChannelLink()
        l.channels = csTargetMask(channels)
        l.settings = settings
        l.keep = keep
        l.eqBands = settings.contains(.eq) ? bands : 0
        l.name = name
        return l
    }

    private func makeVM() -> (DSPViewModel, LinksFakeTransport) {
        let transport = LinksFakeTransport()
        let vm = DSPViewModel(transport: transport)
        for ch in 0..<vm.numChannels {
            vm.channelData[ch] = [FilterParams](repeating: FilterParams(), count: 10)
            vm.xoverData[ch] = [FilterParams](repeating: FilterParams(), count: WIRE_MAX_XOVER_BANDS)
        }
        return (vm, transport)
    }

    // MARK: Record

    func testWireRoundTrip() {
        let l = link([8, 9], [.eq, .gain, .mute], keep: .gain, bands: 0x0005, name: "Woofers")
        XCTAssertEqual([UInt8](l.wire.prefix(8)), [0x00, 0x03, 0x0D, 0x04, 0x05, 0x00, 0, 0])
        XCTAssertEqual(l.wire.count, ChannelLink.size)
        XCTAssertEqual(ChannelLink(l.wire), l)
        // At an offset, and from a slice whose indices do not start at zero.
        XCTAssertEqual(ChannelLink(Data([1, 2, 3]) + l.wire, at: 3), l)
        XCTAssertEqual(ChannelLink((Data([1, 2, 3]) + l.wire).dropFirst(3)), l)
        XCTAssertNil(ChannelLink(Data(count: 23)))
    }

    func testNameIsCutToFitWithItsTerminator() {
        let l = link([0, 1], .gain, name: "Überlange Bezeichnung")
        XCTAssertEqual(l.wire.count, ChannelLink.size)
        XCTAssertEqual(l.wire.last, 0)
        XCTAssertTrue("Überlange Bezeichnung".hasPrefix(ChannelLink(l.wire)!.name))
    }

    func testTheTwoHiddenBandsFollowTheShownOnes() {
        var l = link([0, 1], .eq)
        l.setBand(3, false)
        XCTAssertEqual(l.eqBands, 0x03F7)
        l.setBand(3, true)
        XCTAssertEqual(l.eqBands, ChannelLink.allBands)
        for b in 0..<10 { l.setBand(b, false) }
        XCTAssertFalse(l.settings.contains(.eq))
    }

    func testTidyDropsWhatCannotBeStored() {
        var l = link([0, 1], .mute, keep: [.gain, .delay])
        l.tidy()
        XCTAssertEqual(l.keep, [])
        l.channels = 1
        l.tidy()
        XCTAssertEqual(l, ChannelLink())
    }

    // MARK: One link per setting

    func testPlacingMovesSettingsOffTheOtherLink() {
        var t = ChannelLinkTable()
        t[0] = link([8, 9], [.eq, .gain], keep: .gain, name: "Woofers")
        let all = link([8, 9, 10, 11], .gain, keep: .gain)
        XCTAssertEqual(t.conflicts(all, at: 1).settings, .gain)
        let next = t.placing(all, at: 1)
        XCTAssertEqual(next[0].settings, .eq)
        XCTAssertEqual(next[0].keep, [])
        XCTAssertEqual(next[1], all)
        XCTAssertTrue(next.conflicts(next[0], at: 0).links.isEmpty)
    }

    func testBandsClashOneByOne() {
        var t = ChannelLinkTable()
        t[0] = link([0, 1], .eq, bands: 0x003)
        XCTAssertTrue(t.conflicts(link([1, 2], .eq, bands: 0x00C), at: 1).links.isEmpty)
        XCTAssertEqual(t.conflicts(link([1, 2], .eq, bands: 0x006), at: 1).settings, .eq)
        XCTAssertEqual(t.placing(link([1, 2], .eq, bands: 0x006), at: 1)[0].eqBands, 0x001)
        XCTAssertEqual(t.members(0, .eq, band: 1), 0b11)
        XCTAssertEqual(t.members(0, .eq, band: 2), 0b01)
    }

    func testStartingSettingsAvoidWhatIsTaken() {
        var t = ChannelLinkTable()
        XCTAssertEqual(t.starting(0b11, input: true), link([0, 1], [.eq, .gain], keep: .gain))
        t[0] = link([8, 9], .gain, keep: .gain)
        let l = t.starting(csTargetMask([9, 10]), input: false)
        XCTAssertEqual(l.settings, [.eq, .crossover, .mute])
        XCTAssertEqual(l.keep, [])
    }

    /// The device refuses a record that claims a setting another link still holds,
    /// so replay the writes against that rule.
    func testWriteOrderNeverClashes() {
        let a = link([0, 1], [.eq, .gain], keep: .gain), b = link([2, 3], [.eq, .gain], keep: .gain)
        let tables: [ChannelLinkTable] = [
            ChannelLinkTable(), ChannelLinkTable([a, b]), ChannelLinkTable([b, a]),
            ChannelLinkTable([link([0, 1], .eq), link([0, 1, 2, 3], .gain)]),
            ChannelLinkTable([link([0, 1, 2, 3], .gain), link([0, 1], .eq), link([2, 3], .eq)]),
            ChannelLinkTable([link([0, 1], .eq, bands: 0x00F), link([0, 1], .eq, bands: 0x0F0)]),
            ChannelLinkTable([link([0, 1], .eq, bands: 0x0F0), link([0, 1], .eq, bands: 0x00F)]),
        ]
        for (i, from) in tables.enumerated() {
            for (j, to) in tables.enumerated() {
                var device = from
                for (index, l) in DSPViewModel.linkWrites(from: from, to: to) {
                    XCTAssertTrue(!l.isActive || device.conflicts(l, at: index).links.isEmpty, "\(i) to \(j), link \(index)")
                    device[index] = l
                }
                XCTAssertEqual(device, to, "\(i) to \(j)")
            }
        }
        let t = ChannelLinkTable([a])
        var renamed = t
        renamed[0].name = "Mains"
        XCTAssertEqual(DSPViewModel.linkWrites(from: t, to: renamed).count, 1, "a rename does not clear the link first")
    }

    // MARK: Moving

    func testKeepingDifferencesStopsAtTheFirstLimit() {
        var t = ChannelLinkTable()
        t[0] = link([8, 9], .gain, keep: .gain)
        let now: [Int: Float] = [8: 0, 9: 9]
        XCTAssertEqual(t.resolve(8, .gain, 2, limits: -60...12) { now[$0]! }, [8: 2, 9: 11])
        XCTAssertEqual(t.resolve(8, .gain, 6, limits: -60...12) { now[$0]! }, [8: 3, 9: 12])
        t[0].keep = []
        XCTAssertEqual(t.resolve(8, .gain, 6, limits: -60...12) { now[$0]! }, [8: 6, 9: 6])
        XCTAssertEqual(t.resolve(3, .gain, 6, limits: -60...12) { _ in 0 }, [3: 6])
    }

    func testAMemberBeyondTheLimitDoesNotJump() {
        var t = ChannelLinkTable()
        t[0] = link([8, 9], .gain, keep: .gain)
        let now: [Int: Float] = [8: 0, 9: 20]
        XCTAssertEqual(t.resolve(8, .gain, 3, limits: -60...12) { now[$0]! }, [8: 0, 9: 20])
        XCTAssertEqual(t.resolve(8, .gain, -3, limits: -60...12) { now[$0]! }, [8: -3, 9: 17])
    }

    // MARK: View model

    func testGainMovesPartnersButSendsOnce() {
        let (vm, transport) = makeVM()
        let a = vm.chOut1
        vm.channelLinks[0] = link([a, a + 1], .gain, keep: .gain)
        vm.outputGainDB[0] = -3
        vm.outputGainDB[1] = -6
        vm.setOutputGain(output: 0, db: -1)
        XCTAssertEqual(vm.outputGainDB[0], -1)
        XCTAssertEqual(vm.outputGainDB[1], -4)
        let writes = transport.sent.filter { $0.command == VC.ROUTE.OUTPUT_GAIN || $0.command == VC.LINK.CHANNEL_GAIN }
        XCTAssertEqual(writes.map(\.command), [VC.ROUTE.OUTPUT_GAIN])
        XCTAssertEqual(writes.map(\.value), [0])
    }

    func testOptionMovesOneChannelOnlyWhereDifferencesAreKept() {
        let (vm, transport) = makeVM()
        let a = vm.chOut1
        vm.channelLinks[0] = link([a, a + 1], [.gain, .delay], keep: .gain)
        vm.linkDragIsSolo = true
        vm.setOutputGain(output: 0, db: -1)
        XCTAssertEqual(vm.outputGainDB[1], 0)
        XCTAssertEqual(transport.sent.last?.command, VC.LINK.CHANNEL_GAIN)
        XCTAssertEqual(transport.sent.last?.value, UInt16(a))
        vm.setOutputDelay(output: 0, ms: 4)
        XCTAssertEqual(vm.outputDelayMS[1], 4, "an identical delay has no difference to set")
        XCTAssertEqual(transport.sent.last?.command, VC.ROUTE.OUTPUT_DELAY)
    }

    func testFilterMuteAndCrossoverReachPartners() {
        let (vm, _) = makeVM()
        let a = vm.chOut1
        vm.channelLinks[0] = link([a, a + 1], [.eq, .crossover, .mute], bands: 0b1)
        let p = FilterParams(type: .peaking, freq: 100, q: 1, gain: 3)
        vm.setFilter(ch: a, band: 0, p: p)
        vm.setFilter(ch: a, band: 1, p: p)
        XCTAssertEqual(vm.channelData[a + 1]?[0].gain, 3)
        XCTAssertEqual(vm.channelData[a + 1]?[1].type, .flat, "band 2 is not linked")
        vm.setOutputMute(output: 1, muted: true)
        XCTAssertTrue(vm.outputMuted[0])
        vm.setCrossoverBand(ch: a + 1, localBand: 2, p: FilterParams(type: .lr4_hp, freq: 80))
        XCTAssertEqual(vm.xoverData[a]?[2].freq, 80)
    }

    func testMismatchNamesOnlyWhatShouldBeIdentical() {
        let (vm, _) = makeVM()
        var l = link([0, 1], [.eq, .gain], keep: .gain)
        vm.preampDB[0] = -6
        XCTAssertEqual(vm.linkMismatch(l), [])
        l.keep = []
        XCTAssertEqual(vm.linkMismatch(l), .gain)
        vm.channelData[0]?[4] = FilterParams(type: .peaking, freq: 100, q: 1, gain: 3)
        XCTAssertEqual(vm.linkMismatch(l), [.eq, .gain])
        l.setBand(4, false)
        XCTAssertEqual(vm.linkMismatch(l), .gain)
        vm.channelData[0] = []
        XCTAssertEqual(vm.linkMismatch(l), .gain, "bands not read yet are not a mismatch")
    }

    func testMatchCopiesSharedSettingsAndTellsTheDevice() {
        let (vm, transport) = makeVM()
        vm.preampDB[0] = -6
        vm.channelData[0]?[0] = FilterParams(type: .peaking, freq: 100, q: 1, gain: 3)
        var t = ChannelLinkTable()
        t[2] = link([0, 1], [.eq, .gain], keep: .gain)
        vm.setChannelLinks(t, match: (2, 0))
        XCTAssertEqual(vm.channelData[1]?[0].gain, 3)
        XCTAssertEqual(vm.preampDB[1], 0, "kept differences stay")
        DSPViewModel.waitForLinkWrites()
        XCTAssertEqual(transport.sent.map(\.command), [VC.LINK.ENTRY, VC.LINK.MATCH])
        XCTAssertEqual(transport.sent.map(\.value), [2, 2])
        XCTAssertEqual(transport.sent.last?.data, Data([0]))
    }

    // MARK: Notifications

    private func bytes(_ f: Float) -> Data { withUnsafeBytes(of: f) { Data($0) } }

    func testNotifiedLinkableValuesAreDecoded() {
        let (vm, _) = makeVM()
        XCTAssertTrue(vm.applyNotifiedLinkable(offset: BULK_PREAMP_OFFSET + 4, size: 4, payload: bytes(-7)))
        XCTAssertEqual(vm.preampDB[1], -7)
        XCTAssertTrue(vm.applyNotifiedLinkable(offset: BULK_OUTPUTS_OFFSET + 12 + 1, size: 1, payload: Data([1])))
        XCTAssertTrue(vm.outputMuted[1])
        XCTAssertTrue(vm.applyNotifiedLinkable(offset: BULK_OUTPUTS_OFFSET + 12 + 4, size: 4, payload: bytes(-2)))
        XCTAssertEqual(vm.outputGainDB[1], -2)
        XCTAssertTrue(vm.applyNotifiedLinkable(offset: BULK_OUTPUTS_OFFSET + 12 + 8, size: 4, payload: bytes(5)))
        XCTAssertEqual(vm.outputDelayMS[1], 5)
        let l = link([0, 1], .eq, name: "Mains")
        XCTAssertTrue(vm.applyNotifiedLinkable(offset: BULK_LINKS_OFFSET + 3 * ChannelLink.size, size: 24, payload: l.wire))
        XCTAssertEqual(vm.channelLinks[3], l)
        XCTAssertFalse(vm.applyNotifiedLinkable(offset: BULK_OUTPUTS_OFFSET, size: 1, payload: Data([1])), "enable needs a full read")
        XCTAssertFalse(vm.applyNotifiedLinkable(offset: BULK_EQ_OFFSET, size: 16, payload: Data(count: 16)))
    }

    /// A partner's value from mid-drag, shown after the drag, would undo its last step.
    func testPartnerValuesWaitForTheDrag() {
        let (vm, _) = makeVM()
        let a = vm.chOut1
        vm.channelLinks[0] = link([a, a + 1], .gain, keep: .gain)
        vm.sendOutputGainToDevice(output: 0, db: -2)
        XCTAssertEqual(vm.outputGainPreview.gains[1], -2)
        XCTAssertTrue(vm.holdLinkedChange(offset: UInt16(BULK_OUTPUTS_OFFSET + 12 + 4), size: 4, payload: bytes(-2)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(vm.outputGainDB[1], 0, "still dragging")
        vm.setOutputGain(output: 0, db: -3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(vm.outputGainDB[1], -3)
        XCTAssertTrue(vm.outputGainPreview.gains.isEmpty)
        // With no drag, a change made on the device shows within a moment.
        XCTAssertTrue(vm.holdLinkedChange(offset: UInt16(BULK_OUTPUTS_OFFSET + 12 + 4), size: 4, payload: bytes(-9)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(vm.outputGainDB[1], -9)
        XCTAssertFalse(vm.holdLinkedChange(offset: UInt16(BULK_MASTER_VOLUME_OFFSET), size: 4, payload: bytes(0)))
    }

    /// Moving output 1 moves output 2, and setting output 2 right after makes that step old.
    func testOurLaterWriteOutlastsAPartnersOlderStep() {
        let (vm, _) = makeVM()
        let gain = UInt16(BULK_OUTPUTS_OFFSET + 12 + 4)
        vm.setOutputGain(output: 1, db: -5)
        XCTAssertTrue(vm.holdLinkedChange(offset: gain, size: 4, payload: bytes(-6.5)))
        vm.dropHeldLinkChanges(offset: gain + 12, size: 4)
        XCTAssertEqual(vm.heldLinkChanges.count, 1, "another output's write leaves it alone")
        vm.dropHeldLinkChanges(offset: gain, size: 4)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(vm.outputGainDB[1], -5)
    }

    /// A slider held still is still a drag, however long ago it last sent a value.
    func testHoldingASliderStillKeepsTheDrag() {
        let (vm, _) = makeVM()
        vm.beginLinkableDrag()
        vm.sendOutputGainToDevice(output: 0, db: -2)
        XCTAssertEqual(vm.linkDragEnd, .distantFuture)
        vm.setOutputGain(output: 0, db: -3)
        vm.endLinkableDrag()
        XCTAssertNil(vm.linkDragEnd)
    }

    func testDelayStopsAtTheDelayLine() {
        for (platform, limit) in [("RP2040", Float(21)), ("RP2350", 42)] {
            let (vm, transport) = makeVM()
            vm.platformName = platform
            vm.setOutputDelay(output: 0, ms: 60)
            XCTAssertEqual(vm.outputDelayMS[0], limit)
            let sent = transport.sent.last?.data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            XCTAssertEqual(sent, limit)
        }
    }

    /// The device keeps one delay per output, whichever command sets it.
    func testChannelDelayOnAnOutputIsItsOutputDelay() {
        let (vm, _) = makeVM()
        vm.setDelay(ch: vm.chOut1 + 1, ms: 5)
        XCTAssertEqual(vm.outputDelayMS[1], 5)
        XCTAssertEqual(vm.channelDelays[vm.chOut1 + 1], 5)
    }

    // MARK: Moving the app's old pair links into the preset

    func testAdoptingStoredPairs() {
        var device = ChannelLinkTable()
        device[0] = link([0, 1], [.eq, .gain], keep: .gain)
        let all = DSPViewModel.adopting(pairs: 0b0011, into: device, inputCount: 8) { _ in true }
        XCTAssertEqual(all.active.map { all[$0].channels }, [0b0011, 0b1100])
        let none = DSPViewModel.adopting(pairs: 0, into: device, inputCount: 8) { _ in true }
        XCTAssertEqual(none.active, [])
        let drifted = DSPViewModel.adopting(pairs: 0b0011, into: device, inputCount: 8) { _ in false }
        XCTAssertEqual(drifted, device, "a pair whose EQ differs stays unlinked")
        device[0].name = "Mains"
        XCTAssertEqual(DSPViewModel.adopting(pairs: 0, into: device, inputCount: 8) { _ in true }, device, "a link the user named is theirs")
        XCTAssertEqual(DSPViewModel.adopting(pairs: 0xFF, into: ChannelLinkTable(), inputCount: 2) { _ in true }.active.count, 1)
    }

    // MARK: Documents

    func testDocumentLinksMoveBetweenPlatforms() throws {
        var doc = PresetDocument()
        let woofers = link([8, 9], [.eq, .crossover, .gain, .delay], keep: [.gain, .delay], bands: 0b11, name: "Woofers")
        doc.global.links = [PresetDocument.LinkBlock(woofers, inputCount: 8),
                            PresetDocument.LinkBlock(link([2, 3], .eq), inputCount: 8)]
        let read = try JSONDecoder().decode(PresetDocument.self, from: JSONEncoder().encode(doc))
        let same = read.linkTable(inputCount: 8, outputCount: 8)
        XCTAssertEqual(same[0], woofers)
        XCTAssertEqual(same[1], link([2, 3], .eq))
        // On RP2040 the outputs start at channel 2 and inputs 3 and 4 do not exist.
        let small = read.linkTable(inputCount: 2, outputCount: 4)
        XCTAssertEqual(small.active, [0])
        XCTAssertEqual(small[0].channels, 0b1100)
    }

    func testOldDocumentsKeepTheirPairs() throws {
        let doc = try JSONDecoder().decode(PresetDocument.self,
                                           from: Data(#"{"global": {"inputPairLinked": [true, false, true, false]}}"#.utf8))
        XCTAssertNil(doc.global.links)
        let table = doc.linkTable(inputCount: 8, outputCount: 8)
        XCTAssertEqual(table.active.map { table[$0].channels }, [0b11, 0b11_0000])
        XCTAssertEqual(table[0].keep, .gain, "the trims in the file are left as they are")
        XCTAssertEqual(doc.linkTable(inputCount: 2, outputCount: 4).active.count, 1)
    }

    /// A 1.1.6 file has neither tone nor output links.  An import leaves both
    /// alone; a restored preset must not take them from the one before it.
    func testAFileFromBeforeLinksAndToneLeavesThemAlone() throws {
        for restoring in [false, true] {
            let vm = DSPViewModel(transport: LinksFakeTransport())
            vm.firmwareWireFormatVersion = WIRE_FORMAT_VERSION
            let (first, outputs) = (vm.chOut1, link([vm.chOut1, vm.chOut1 + 1], [.gain, .mute]))
            vm.setChannelLinks(ChannelLinkTable([link([0, 1], .inputs), outputs]))
            vm.setTone(false)
            vm.setToneBass(4)
            let doc = try JSONDecoder().decode(PresetDocument.self,
                                               from: Data(#"{"schemaVersion":1,"global":{"inputPairLinked":[false,false,false,false]}}"#.utf8))
            XCTAssertNil(doc.tone)
            let done = expectation(description: "applied")
            PresetDocumentApply.apply(doc, to: vm, options: PresetApplyOptions(audioProcessing: true, volumeLevels: false,
                                                                               hardwareIO: false, restoreMode: restoring),
                                      holdingLock: true) { _ in done.fulfill() }
            wait(for: [done], timeout: 20)
            XCTAssertNil(vm.channelLinks.link(for: .eq, channel: 0), "the file says the inputs are not linked")
            XCTAssertEqual(vm.channelLinks.link(for: .gain, channel: first)?.channels, restoring ? nil : outputs.channels)
            XCTAssertEqual(vm.toneEnabled, restoring)
            XCTAssertEqual(vm.tone.bassDB, restoring ? 0 : 4)
        }
    }

    // MARK: Control Surfaces channel list

    private let out = CsNounDesc(actions: 0x0FFF, targetKind: CS_TARGET_OUTPUT_CH, targetCount: 8)
    private let band = CsNounDesc(actions: 0x0FFF, targetKind: CS_TARGET_DSP_BAND, targetCount: 16)

    func testChannelListGroupsWhatTheFunctionShares() {
        var layout = CsChannelLayout(inputCount: 8, outputCount: 8)
        layout.links[0] = link([8, 9], [.eq, .gain], bands: 0b1, name: "Woofers")
        layout.limiterGroups = [0, 0, 2, 2, 0, 0, 0, 0]
        XCTAssertEqual(layout.linked(out, noun: CS_NOUN_OUTPUT_GAIN, band: 0), [.init(targets: 0b11, name: "Woofers")])
        XCTAssertEqual(layout.linked(out, noun: CS_NOUN_OUTPUT_MUTE, band: 0), [])
        XCTAssertEqual(layout.linked(band, noun: CS_NOUN_FILTER_FREQ, band: 0), [.init(targets: 0x0300, name: "Woofers")])
        XCTAssertEqual(layout.linked(band, noun: CS_NOUN_FILTER_FREQ, band: 1), [], "band 2 is not linked")
        XCTAssertEqual(layout.linked(band, noun: CS_NOUN_FILTER_FREQ, band: 20), [], "the crossover is not linked")
        XCTAssertEqual(layout.linked(out, noun: CS_NOUN_LIMITER_THRESHOLD, band: 0), [.init(targets: 0b1100, name: "Limiter Group 2")])
        XCTAssertEqual(layout.linked(out, noun: CS_NOUN_LIMITER_LINK, band: 0), [])
    }

    func testChannelListText() {
        var layout = CsChannelLayout(inputCount: 8, outputCount: 8)
        layout.links[0] = link([8, 9], .gain, name: "Woofers")
        let name: (Int) -> String = { "Out \($0 + 1)" }
        func summary(_ t: UInt16) -> String { layout.summary(t, out, noun: CS_NOUN_OUTPUT_GAIN, name: name) }
        XCTAssertEqual(summary(0b11), "Woofers")
        XCTAssertEqual(summary(0b01), "Woofers", "one member moves them both")
        XCTAssertEqual(summary(0b111), "Woofers, Out 3")
        XCTAssertEqual(summary(0xFF), "All Outputs")
        XCTAssertEqual(layout.collapsedNames(0b11, out, noun: CS_NOUN_OUTPUT_GAIN, name: name), "Out 1, Out 2")
        XCTAssertNil(layout.collapsedNames(0b100, out, noun: CS_NOUN_OUTPUT_GAIN, name: name))
        XCTAssertNil(layout.collapsedNames(0xFF, out, noun: CS_NOUN_OUTPUT_GAIN, name: name))
        XCTAssertTrue(layout.isOneLink(0b11, out, noun: CS_NOUN_OUTPUT_GAIN, band: 0))
        XCTAssertFalse(layout.isOneLink(0b111, out, noun: CS_NOUN_OUTPUT_GAIN, band: 0))
        layout.links[0].name = ""
        XCTAssertEqual(summary(0b11), "Out 1, Out 2")
        // A new control starts on the whole link.
        XCTAssertEqual(layout.retarget(0, band: 0, from: nil, to: out, noun: CS_NOUN_OUTPUT_GAIN).targets, 0b11)
    }
}
