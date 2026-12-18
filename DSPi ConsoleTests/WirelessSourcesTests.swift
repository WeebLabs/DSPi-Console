//
//  WirelessSourcesTests.swift
//  DSPi ConsoleTests
//
//  RADIO.WL_SOURCES: the reply parser, the row SET, and the backup mapping.
//

import XCTest
@testable import DSPi_Console

/// RADIO.WL_SOURCES replies as firmware 81a5825 builds them (wireless_sources_spec.md section 4).
enum WLSourcesFixture {
    struct Row {
        var inEffect: UInt8 = 0
        var stored: UInt8? = nil
        var caps: UInt8 = 0x0F
        var live: UInt8 = 0
        var queued = false
    }

    /// A shipping radio image: Bluetooth built, AirPlay and VBAN rows reading zero.
    static func reply(bluetooth: Row, airplay: Row? = nil, radioQueued: Bool = false) -> Data {
        reply(rows: [bluetooth, airplay ?? Row(caps: 0), Row(caps: 0)], radioQueued: radioQueued)
    }

    static func reply(rows: [Row], rowSize: Int = 4, radioQueued: Bool = false) -> Data {
        var mask: UInt8 = 0
        for (i, r) in rows.enumerated() where r.queued { mask |= 1 << i }
        var out: [UInt8] = [UInt8(rows.count), UInt8(rowSize), radioQueued || mask != 0 ? 1 : 0, mask]
        for r in rows {
            var row = [r.inEffect, r.stored ?? r.inEffect, r.caps, r.live]
            row += [UInt8](repeating: 0xEE, count: max(0, rowSize - 4))
            out += row
        }
        return Data(out)
    }
}

final class WirelessSourcesTests: XCTestCase {

    // MARK: Parser

    func testShippingImage() throws {
        let list = try XCTUnwrap(WirelessSources(reply: WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x0F, live: 0x03))))
        XCTAssertEqual(list.rows.count, 3)
        let bt = try XCTUnwrap(list.row(WirelessSources.bluetooth))
        XCTAssertTrue(bt.isBuilt && bt.enabled && bt.autoSwitch)
        XCTAssertEqual(bt.caps, [.built, .autoSwitch, .scanModes, .input])
        XCTAssertEqual(bt.live, [.isInput, .reachable])
        XCTAssertEqual(bt.writableBits, 0x0F)
        XCTAssertFalse(list.row(WirelessSources.airplay)!.isBuilt, "AirPlay reads zero without DSPI_AIRPLAY")
        XCTAssertFalse(list.row(WirelessSources.vban)!.isBuilt)
        XCTAssertFalse(list.radioWriteQueued)
    }

    func testAirPlayRowTakesOnlyEnableAndAutoSwitch() throws {
        let data = WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x07),
                                          airplay: .init(inEffect: 0x09, caps: 0x0B, live: 0x0A))
        let ap = try XCTUnwrap(WirelessSources(reply: data)?.row(WirelessSources.airplay))
        XCTAssertTrue(ap.isBuilt && ap.enabled && ap.autoSwitch)
        XCTAssertEqual(ap.writableBits, 0x09)
        XCTAssertEqual(ap.live, [.reachable, .returnArmed])
    }

    func testQueuedRowShowsInEffectAndKeepsStored() throws {
        let data = WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x0F, stored: 0x07, queued: true))
        let list = try XCTUnwrap(WirelessSources(reply: data))
        let bt = try XCTUnwrap(list.row(0))
        XCTAssertTrue(bt.writeQueued)
        XCTAssertEqual(bt.inEffect, 0x0F)
        XCTAssertEqual(bt.stored, 0x07)
        XCTAssertTrue(list.radioWriteQueued)
        XCTAssertFalse(list.row(1)!.writeQueued, "the mask is per row")
    }

    /// Another radio setting queued (header flag 1) is not this row's write.
    func testOtherRadioWriteIsNotARowWrite() throws {
        let list = try XCTUnwrap(WirelessSources(reply: WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x07),
                                                                               radioQueued: true)))
        XCTAssertTrue(list.radioWriteQueued)
        XCTAssertFalse(list.rows.contains(where: \.writeQueued))
    }

    func testShortRepliesKeepWholeRowsOnly() {
        let full = WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x07))
        XCTAssertNil(WirelessSources(reply: Data()))
        XCTAssertNil(WirelessSources(reply: full.prefix(3)))
        XCTAssertEqual(WirelessSources(reply: full.prefix(4))?.rows.count, 0)
        XCTAssertEqual(WirelessSources(reply: full.prefix(7))?.rows.count, 0, "a partial row is dropped")
        XCTAssertEqual(WirelessSources(reply: full.prefix(8))?.rows.count, 1)
        XCTAssertEqual(WirelessSources(reply: full.prefix(15))?.rows.count, 2)
        XCTAssertNil(WirelessSources(reply: Data([3, 2, 0, 0, 1, 1])), "a row size below 4 is no layout this build knows")
    }

    func testExtraRowsAndLongerRows() throws {
        var rows = [WLSourcesFixture.Row(inEffect: 0x0B, live: 0x24), .init(caps: 0), .init(caps: 0),
                    .init(caps: 0), .init(inEffect: 0x01, caps: 0x01)]
        rows[0].queued = true
        let list = try XCTUnwrap(WirelessSources(reply: WLSourcesFixture.reply(rows: rows, rowSize: 6)))
        XCTAssertEqual(list.rows.count, 5)
        XCTAssertEqual(list.row(0)?.inEffect, 0x0B)
        XCTAssertEqual(list.row(4)?.isBuilt, true, "a source this build has no name for still parses")
        XCTAssertEqual(WirelessSources.name(3), "Wireless source 3")
        XCTAssertEqual(WirelessSources.name(4), "Wireless source 4")
        XCTAssertTrue(list.row(0)!.writeQueued)
    }

    func testUnknownBitsAreIgnoredButKept() throws {
        let data = WLSourcesFixture.reply(bluetooth: .init(inEffect: 0x47, caps: 0xFF, live: 0xE5))
        let bt = try XCTUnwrap(WirelessSources(reply: data)?.row(0))
        XCTAssertTrue(bt.caps.contains([.built, .autoSwitch, .scanModes, .input]))
        XCTAssertTrue(bt.live.contains([.isInput, .playing]))
        XCTAssertFalse(bt.live.contains(.reachable))
        let edit = WirelessSwitches.Bluetooth(raw: bt.inEffect)
        XCTAssertTrue(edit.sink && edit.discoverable && edit.connectable && !edit.autoSwitch)
        XCTAssertEqual(edit.otherBits, 0x40)
        XCTAssertEqual(edit.raw, 0x47)
    }

    // MARK: SET

    func testRowSetPayload() {
        XCTAssertEqual(WirelessSources.setPayload(source: WirelessSources.bluetooth, settings: 0x0F), Data([0, 0x0F]))
        XCTAssertEqual(WirelessSources.setPayload(source: WirelessSources.airplay, settings: 0x09), Data([1, 0x09]))
        let info = VendorCommandRegistry.info(for: VC.RADIO.WL_SOURCES)
        XCTAssertEqual(info?.setMin, 2)
        XCTAssertEqual(info?.setMax, 2)
        guard case .fixed(let n) = info?.getLength else { return XCTFail("WL_SOURCES has a fixed reply") }
        XCTAssertLessThanOrEqual(n, Int(WirelessSwitches.replyLength), "the read asks for at least every row the registry has")
    }

    func testRefusalWording() {
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcState, source: 0, turningOff: true),
                       BluetoothInputSection.inputSourceHoldsMessage)
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcState, source: 1, turningOff: true),
                       "AirPlay is the input source. Choose another source before turning AirPlay off.")
        XCTAssertNil(WirelessSwitches.refusalMessage(.vcState, source: 0, turningOff: false), "generic text")
        XCTAssertEqual(WirelessSwitches.refusalMessage(.vcUnsupported, source: 1, turningOff: false),
                       "This firmware does not include AirPlay.")
        XCTAssertNil(WirelessSwitches.refusalMessage(.vcBusy, source: 0, turningOff: false))
    }

    // MARK: Backup

    /// A file from a Console before the source list holds only the Bluetooth byte.
    func testOldBackupMapsToTheBluetoothRow() throws {
        let json = #"{"schema":1,"meta":{},"device":{},"presets":[],"wireless":{"bluetoothConfig":15}}"#
        let backup = try JSONDecoder().decode(DeviceBackup.self, from: Data(json.utf8))
        XCTAssertNil(backup.wireless?.sources)
        XCTAssertEqual(backup.wireless?.restoreSettings, [.init(source: WirelessSources.bluetooth, settings: 0x0F)])
        XCTAssertTrue(DeviceRestorePlanner.steps(for: backup).contains(.wireless))
    }

    func testNewBackupCarriesEveryBuiltRowAndTheOldKey() throws {
        let list = WirelessSources(reply: WLSourcesFixture.reply(
            bluetooth: .init(inEffect: 0x0D, stored: 0x07, queued: true),
            airplay: .init(inEffect: 0x09, caps: 0x0B)))
        let block = try XCTUnwrap(DeviceStateCapture.wirelessBlock(list))
        XCTAssertEqual(block.sources, [.init(source: 0, settings: 0x0D), .init(source: 1, settings: 0x09)],
                       "settings in effect, VBAN (not built) left out")
        XCTAssertEqual(block.bluetoothConfig, 0x0D)

        var backup = DeviceBackup()
        backup.wireless = block
        let back = try JSONDecoder().decode(DeviceBackup.self, from: JSONEncoder().encode(backup))
        XCTAssertEqual(back.wireless?.restoreSettings, block.sources, "the list wins over the Bluetooth byte")
    }

    func testNoBuiltRowsNoBlock() {
        XCTAssertNil(DeviceStateCapture.wirelessBlock(nil))
        let none = WirelessSources(reply: WLSourcesFixture.reply(rows: [.init(caps: 0), .init(caps: 0), .init(caps: 0)]))
        XCTAssertNil(DeviceStateCapture.wirelessBlock(none))
    }

    func testBadSourceEntryDropsOnlyItself() throws {
        let json = #"{"wireless":{"sources":[{"source":0,"settings":7},{"source":"x"},{"source":1,"settings":9}]}}"#
        let backup = try JSONDecoder().decode(DeviceBackup.self, from: Data(json.utf8))
        XCTAssertEqual(backup.wireless?.restoreSettings, [.init(source: 0, settings: 7), .init(source: 1, settings: 9)])
    }
}
