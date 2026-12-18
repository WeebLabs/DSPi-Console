//
//  WiFiInputsTests.swift
//  DSPi ConsoleTests
//
//  The Wi-Fi Inputs section's model: rows, capabilities, the in-use lock, the
//  group auto switch and writes not yet read back.
//

import XCTest
@testable import DSPi_Console

final class WiFiInputsTests: XCTestCase {
    private typealias Row = WLSourcesFixture.Row

    /// Bluetooth on, then the given Wi-Fi rows from index 1.
    private func list(_ wifi: [Row]) -> WirelessSources {
        WirelessSources(reply: WLSourcesFixture.reply(rows: [Row(inEffect: 0x07)] + wifi))!
    }

    private let airplayOn = Row(inEffect: 0x01, caps: 0x0B, live: 0x00)
    private let notBuilt = Row(caps: 0)

    // MARK: Rows

    func testCatalogueOrderWithoutBluetooth() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt]))
        XCTAssertEqual(m.items.map(\.proto.name), ["AirPlay", "VBAN"])
        XCTAssertEqual(m.items.map(\.availability), [.available, .notBuilt])
        XCTAssertTrue(m.isShown)
    }

    /// A row the catalogue cannot name is still switchable, so a new firmware row needs no app change.
    func testUnknownBuiltRowWorksWithNoAppChange() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt, Row(inEffect: 0x08, caps: 0x0B)]))
        let extra = m.item(3)!
        XCTAssertEqual(extra.proto.name, "Wireless source 3")
        XCTAssertTrue(extra.isAvailable)
        XCTAssertFalse(extra.enabled)
        XCTAssertEqual(m.writes(enable: 3, true).map(\.settings), [0x09])
    }

    func testUnknownRowShowsWithAGenericName() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt, notBuilt, Row(inEffect: 0x01, caps: 0x09)]))
        XCTAssertEqual(m.items.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(m.items.last?.proto.name, "Wireless source 4")
        XCTAssertTrue(m.items.last!.isAvailable)
    }

    func testNothingBuiltHidesTheSection() {
        XCTAssertFalse(WiFiInputs(sources: list([notBuilt, notBuilt])).isShown)
        XCTAssertFalse(WiFiInputs(sources: nil).isShown)
        XCTAssertEqual(WiFiInputs(sources: nil).items.count, WiFiInputs.catalogue.count)
    }

    /// Built without the input capability (as RP2040 would report it): listed, never switchable.
    func testBuiltButNotAnInput() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x01, caps: 0x03), notBuilt]))
        let ap = m.item(WirelessSources.airplay)!
        XCTAssertEqual(ap.availability, .notAnInput)
        XCTAssertFalse(ap.canToggle)
        XCTAssertFalse(ap.enabled, "an unavailable row shows no settings")
        XCTAssertTrue(m.writes(enable: WirelessSources.airplay, false).isEmpty)
        XCTAssertNil(m.groupAutoSwitch)
        XCTAssertFalse(m.isShown)
    }

    func testUnbuiltRowsNeverWrite() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt]))
        XCTAssertTrue(m.writes(enable: WirelessSources.vban, true).isEmpty)
        XCTAssertEqual(m.item(WirelessSources.vban)?.availability.note, "Not in this firmware")
        let unreported = WiFiInputs(sources: list([airplayOn])).item(WirelessSources.vban)!
        XCTAssertEqual(unreported.availability, .notBuilt, "a catalogue row the device does not report")
        XCTAssertTrue(WiFiInputs(sources: list([airplayOn])).writes(enable: WirelessSources.vban, true).isEmpty)
    }

    // MARK: Enable

    func testEnableKeepsTheAutoSwitchBit() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x09, caps: 0x0B), notBuilt]))
        XCTAssertEqual(m.writes(enable: WirelessSources.airplay, false).map(\.settings), [0x08])
        XCTAssertTrue(m.writes(enable: WirelessSources.airplay, true).isEmpty, "already on")
    }

    func testBitsTheRowLacksAreNeverSent() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x00, caps: 0x09), notBuilt]))
        XCTAssertEqual(m.writes(enable: WirelessSources.airplay, true).map(\.settings), [0x01])
        XCTAssertNil(m.groupAutoSwitch, "no auto switch capability, no group control")
    }

    // MARK: In-use lock

    func testLiveInputLocksTheSwitch() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x01, caps: 0x0B, live: 0x05), notBuilt]))
        let ap = m.item(WirelessSources.airplay)!
        XCTAssertTrue(ap.inUse && ap.locked)
        XCTAssertFalse(ap.canToggle)
        XCTAssertTrue(m.writes(enable: WirelessSources.airplay, false).isEmpty)
        XCTAssertEqual(ap.status?.word, "Playing")
    }

    /// The picker's choice leads the live bit while the device switches (the pending input).
    func testSelectedSourceLocksBeforeTheDeviceReportsIt() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt]), inputSource: INPUT_SOURCE_AIRPLAY)
        XCTAssertTrue(m.item(WirelessSources.airplay)!.locked)
        XCTAssertEqual(m.item(WirelessSources.airplay)?.status?.word, "Waiting")
        XCTAssertFalse(WiFiInputs(sources: list([airplayOn, notBuilt]), inputSource: INPUT_SOURCE_USB)
            .item(WirelessSources.airplay)!.locked)
    }

    func testLockedRowStillTakesItsAutoSwitch() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x01, caps: 0x0B, live: 0x01), notBuilt]))
        XCTAssertEqual(m.writes(autoSwitch: true).map(\.settings), [0x09], "the enable bit stays on")
    }

    // MARK: Group auto switch

    func testGroupStates() {
        XCTAssertEqual(WiFiInputs(sources: list([Row(inEffect: 0x09, caps: 0x0B), notBuilt])).groupAutoSwitch, .on)
        XCTAssertEqual(WiFiInputs(sources: list([airplayOn, notBuilt])).groupAutoSwitch, .off)
        let mixed = WiFiInputs(sources: list([Row(inEffect: 0x09, caps: 0x0B), Row(inEffect: 0x01, caps: 0x0B)]))
        XCTAssertEqual(mixed.groupAutoSwitch, .mixed)
    }

    func testMixedRowsAgreeOnTheNextChange() {
        let m = WiFiInputs(sources: list([Row(inEffect: 0x09, caps: 0x0B), Row(inEffect: 0x01, caps: 0x0B)]))
        let on = m.writes(autoSwitch: true)
        XCTAssertEqual(on.map(\.index), [WirelessSources.vban])
        XCTAssertEqual(on.map(\.settings), [0x09])
        let off = m.writes(autoSwitch: false)
        XCTAssertEqual(off.map(\.index), [WirelessSources.airplay])
        XCTAssertEqual(off.map(\.settings), [0x01])
    }

    /// A protocol that is off still takes the group setting, so turning it on later needs no second step.
    func testGroupWritesDisabledBuiltRowsToo() {
        let m = WiFiInputs(sources: list([airplayOn, Row(inEffect: 0x00, caps: 0x0B)]))
        XCTAssertEqual(m.groupAutoSwitch, .off)
        let w = m.writes(autoSwitch: true)
        XCTAssertEqual(w.map(\.index), [WirelessSources.airplay, WirelessSources.vban])
        XCTAssertEqual(w.map(\.settings), [0x09, 0x08], "VBAN stays off")
    }

    func testGroupSkipsUnbuiltRows() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt]))
        XCTAssertEqual(m.autoSwitchRows.map(\.id), [WirelessSources.airplay])
        XCTAssertEqual(m.writes(autoSwitch: true).count, 1)
    }

    // MARK: Writes not yet read back

    func testPendingValueShowsOverTheDevice() {
        let m = WiFiInputs(sources: list([airplayOn, notBuilt]), pending: [WirelessSources.airplay: 0x09])
        XCTAssertTrue(m.item(WirelessSources.airplay)!.autoSwitch)
        XCTAssertEqual(m.groupAutoSwitch, .on)
        XCTAssertNil(WiFiInputs(sources: list([airplayOn, notBuilt]), pending: [WirelessSources.vban: 0x01])
            .item(WirelessSources.vban)?.status, "a pending value never makes an unbuilt row look on")
    }

    func testPendingReconcilesOnlyReadsQueuedAfterTheWrite() {
        var p = WiFiInputsPending()
        let read0 = p.seq                       // a read already in flight
        let a = p.begin(1, settings: 0x09)
        p.reconcile(readAfter: read0)
        XCTAssertEqual(p.settings, [1: 0x09], "the older read cannot flip it back")
        let b = p.begin(2, settings: 0x08)
        p.reconcile(readAfter: a)
        XCTAssertEqual(p.settings, [2: 0x08])
        p.reconcile(readAfter: b)
        XCTAssertTrue(p.entries.isEmpty)
    }

    func testRefusalDropsOnlyThatWrite() {
        var p = WiFiInputsPending()
        let first = p.begin(1, settings: 0x00)
        _ = p.begin(1, settings: 0x01)
        p.failed(1, seq: first)
        XCTAssertEqual(p.settings, [1: 0x01], "a later write to the row survives an earlier refusal")
        let third = p.seq
        p.failed(1, seq: third)
        XCTAssertTrue(p.entries.isEmpty)
    }

    // MARK: Status and copy

    func testStatusWords() {
        func status(_ settings: UInt8, _ live: UInt8) -> WiFiInputs.Status? {
            WiFiInputs(sources: list([Row(inEffect: settings, caps: 0x0B, live: live), notBuilt]))
                .item(WirelessSources.airplay)?.status
        }
        XCTAssertNil(status(0x08, 0x00), "off shows no status")
        XCTAssertEqual(status(0x09, 0x02)?.word, "Advertised")
        XCTAssertEqual(status(0x09, 0x00)?.tone, .warning, "auto switch on yet not advertised")
        XCTAssertEqual(status(0x01, 0x00)?.word, "Standby")
        XCTAssertEqual(status(0x01, 0x00)?.tone, .quiet)
        XCTAssertEqual(status(0x09, 0x0D)?.detail, "Switched here automatically")
        XCTAssertEqual(status(0x09, 0x12)?.word, "Switching")
        XCTAssertEqual(WiFiInputsSection.inUseText(status(0x09, 0x0D)), "In use as the input, switched here automatically")
        XCTAssertEqual(WiFiInputsSection.inUseText(status(0x01, 0x05)), "In use as the input")
    }

    func testRefusalWordingForEveryWiFiRow() {
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcState, source: WirelessSources.vban, turningOff: true),
                       "VBAN is the input source. Choose another source before turning VBAN off.")
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcUnsupported, source: WirelessSources.vban, turningOff: false),
                       "This firmware does not include VBAN.")
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcValue, source: WirelessSources.airplay, turningOff: false),
                       "This firmware does not accept that AirPlay setting.")
    }
}
