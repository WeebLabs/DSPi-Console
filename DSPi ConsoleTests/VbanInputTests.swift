//
//  VbanInputTests.swift
//  DSPi ConsoleTests
//
//  VBAN as a Wi-Fi input: RADIO.VBAN_STATUS and RADIO.VBAN_NAME decoding, the
//  stream name field's rules, its backup, and the statistics section's snapshots.
//

import XCTest
import SwiftUI
@testable import DSPi_Console

/// RADIO.VBAN_STATUS bytes as firmware vban.c vban_status() writes them.
enum VbanStatusFixture {
    struct Fields {
        var flags: UInt8 = 0x1D            // on, the input, locked, a stream
        var state: UInt8 = 2               // running
        var channels: UInt8 = 2
        var format: UInt8 = 0x01           // 16-bit PCM
        var ip: [UInt8] = [192, 168, 1, 24]
        var port: UInt16 = 65450
        var spp: UInt16 = 256
        var name = "Bench1"
        var rate: UInt32 = 48000
        var latencyMs: UInt16 = 250, mostMs: UInt16 = 258
        var ring: UInt32 = 12936, fill: UInt32 = 11607
        /// packets, bytes, lost, late, reordered, duplicates, foreign, refused, bad, past the ring.
        var counters: [UInt32] = [2245, 2361740, 0, 0, 0, 0, 0, 0, 0, 0]
        var maxGapUs: UInt32 = 13480
        var hist: [UInt16] = [1304, 1, 0, 0, 0, 0]
        var underruns: UInt32 = 0, silent: UInt32 = 0, resyncs: UInt32 = 2, skips: UInt32 = 0
        var ppmX100: Int32 = 133, errUs: Int32 = 79
        var windows: UInt16 = 10, streams: UInt16 = 1
        var sinceMs: UInt32 = 3
        var autoFlags: UInt8 = 0, returnTo: UInt8 = 0
    }

    /// The bench reading: 'Bench1' from 192.168.1.24:65450, 48 kHz, 12 s in.
    static func reply(_ f: Fields = Fields()) -> Data {
        var o = [UInt8](repeating: 0, count: 134)
        func u16(_ at: Int, _ v: UInt16) { o[at] = UInt8(v & 0xFF); o[at + 1] = UInt8(v >> 8) }
        func u32(_ at: Int, _ v: UInt32) { for i in 0..<4 { o[at + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
        o[0] = f.flags
        o[132] = f.autoFlags; o[133] = f.returnTo
        guard f.flags & 0x04 != 0 else { return Data(o) }
        o[1] = f.state; o[2] = f.channels; o[3] = f.format
        o[4..<8] = f.ip[0..<4]
        u16(8, f.port); u16(10, f.spp)
        for (i, b) in f.name.utf8.prefix(16).enumerated() { o[12 + i] = b }
        u32(28, f.rate); u16(32, f.latencyMs); u16(34, f.mostMs)
        u32(36, f.ring); u32(40, f.fill)
        for (i, c) in f.counters.enumerated() { u32(44 + 4 * i, c) }
        u32(84, f.maxGapUs)
        for (i, h) in f.hist.enumerated() { u16(88 + 2 * i, h) }
        u32(100, f.underruns); u32(104, f.silent); u32(108, f.resyncs); u32(112, f.skips)
        u32(116, UInt32(bitPattern: f.ppmX100)); u32(120, UInt32(bitPattern: f.errUs))
        u16(124, f.windows); u16(126, f.streams); u32(128, f.sinceMs)
        return Data(o)
    }

    /// RADIO.VBAN_NAME: flags, 0, the name in effect, the stored name.
    static func nameReply(inEffect: String, stored: String? = nil, queued: Bool = false) -> Data {
        var o = [UInt8](repeating: 0, count: 34)
        o[0] = queued ? 1 : 0
        for (i, b) in inEffect.utf8.prefix(16).enumerated() { o[2 + i] = b }
        for (i, b) in (stored ?? inEffect).utf8.prefix(16).enumerated() { o[18 + i] = b }
        return Data(o)
    }
}

final class VbanInputTests: XCTestCase {
    private typealias Row = WLSourcesFixture.Row

    // MARK: Status

    func testRealReadingDecodes() throws {
        let s = try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(), wifi: nil))
        XCTAssertTrue(s.isInput)
        XCTAssertTrue(s.streamLive)
        XCTAssertFalse(s.settling, "12 s in")
        XCTAssertEqual(s.streamName, "Bench1")
        XCTAssertEqual(s.senderString, "192.168.1.24:65450")
        XCTAssertEqual(s.rateHz, 48000)
        XCTAssertEqual(s.channels, 2)
        XCTAssertEqual(s.samplesPerPacket, 256)
        XCTAssertEqual(s.playoutString, "Running")
        XCTAssertEqual(s.stateString, "Playing")
        XCTAssertEqual(s.latencyMs, 250)
        XCTAssertEqual(s.mostLatencyMs, 258)
        XCTAssertEqual(s.fillFrames, 11607)
        XCTAssertEqual(s.ringFrames, 12936)
        XCTAssertEqual(s.bufferMs, 241.8, accuracy: 0.1)
        XCTAssertEqual(s.packets, 2245)
        XCTAssertEqual(s.bytes, 2361740)
        XCTAssertEqual(s.lost, 0)
        XCTAssertEqual(s.gapHistogram, [1304, 1, 0, 0, 0, 0])
        XCTAssertEqual(s.longestGapUs, 13480)
        XCTAssertEqual(s.underruns, 0)
        XCTAssertEqual(s.silentFrames, 0)
        XCTAssertEqual(s.resyncs, 2)
        XCTAssertEqual(s.trimPpm, 1.33, accuracy: 0.0001)
        XCTAssertEqual(s.depthErrorUs, 79)
        XCTAssertEqual(s.clockWindows, 10)
        XCTAssertEqual(s.sinceLastPacketMs, 3)
        XCTAssertEqual(s.formatString, "48.0 kHz, 2 ch")
    }

    func testNegativeTrimAndCountersKeepTheirOffsets() throws {
        var f = VbanStatusFixture.Fields()
        f.ppmX100 = -250; f.errUs = -1200
        f.counters = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
        f.underruns = 11; f.silent = 4800; f.sinceMs = 0xFFFF_FFFF
        let s = try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil))
        XCTAssertEqual(s.trimPpm, -2.5, accuracy: 0.0001)
        XCTAssertEqual(s.depthErrorUs, -1200)
        XCTAssertEqual([s.packets, s.bytes, s.lost, s.late, s.reordered, s.duplicates, s.foreign, s.refused, s.bad, s.pastRing],
                       [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(s.ignoredPackets, 6 + 7 + 8 + 9)
        XCTAssertEqual(s.silentMs, 100, accuracy: 0.001)
        XCTAssertNil(s.sinceLastPacketMs, "0xFFFFFFFF: no packet yet")
    }

    /// Bytes 1 to 131 read zero unless VBAN is the input.
    func testNotTheInput() throws {
        var f = VbanStatusFixture.Fields()
        f.flags = 0x03
        let s = try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil))
        XCTAssertFalse(s.isInput)
        XCTAssertEqual(s.stateString, "Not the input")
        XCTAssertEqual(s.senderString, "-")
        XCTAssertEqual(s.packets, 0)
    }

    func testSettlingAndNoStream() throws {
        var f = VbanStatusFixture.Fields()
        f.flags = 0x1D | 0x20
        XCTAssertEqual(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil)?.stateString, "Settling")
        f.flags = 0x0D
        let idle = try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil))
        XCTAssertEqual(idle.stateString, "No Stream")
        XCTAssertEqual(idle.senderString, "-")
        f.flags = 0x1D; f.state = 4
        XCTAssertEqual(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil)?.stateString, "Prefilling")
    }

    func testShortStatusIsNil() {
        XCTAssertNil(VbanStreamStats.fromData(status: VbanStatusFixture.reply().prefix(133), wifi: nil))
    }

    func testLengthsMatchTheRegistry() {
        XCTAssertEqual(VendorCommandRegistry.info(for: VC.RADIO.VBAN_STATUS)?.getLength, .fixed(Int(VbanStreamStats.statusLength)))
        XCTAssertEqual(VendorCommandRegistry.info(for: VC.RADIO.VBAN_NAME)?.getLength, .fixed(Int(VbanStreamName.replyLength)))
        XCTAssertTrue(VendorCommandRegistry.info(for: VC.RADIO.VBAN_NAME)?.flags.contains(.setUsbOnly) == true)
    }

    // MARK: Stream name

    func testNameReplyDecodes() throws {
        let n = try XCTUnwrap(VbanStreamName(reply: VbanStatusFixture.nameReply(inEffect: "Stream1", stored: "Old", queued: true)))
        XCTAssertEqual(n.inEffect, "Stream1")
        XCTAssertEqual(n.stored, "Old")
        XCTAssertTrue(n.writeQueued)
        let full = try XCTUnwrap(VbanStreamName(reply: VbanStatusFixture.nameReply(inEffect: "ABCDEFGHIJKLMNOP")))
        XCTAssertEqual(full.inEffect, "ABCDEFGHIJKLMNOP", "16 characters with no NUL")
        XCTAssertEqual(VbanStreamName(reply: Data(count: 34))?.inEffect, "")
        XCTAssertNil(VbanStreamName(reply: Data(count: 33)))
    }

    func testNameValidation() {
        XCTAssertEqual(VbanStreamName.sanitize("Bench 1"), "Bench 1")
        XCTAssertEqual(VbanStreamName.sanitize("Stüdio\u{0007}é"), "Stdio")
        XCTAssertEqual(VbanStreamName.sanitize("ABCDEFGHIJKLMNOPQRS"), "ABCDEFGHIJKLMNOP")
        XCTAssertEqual(VbanStreamName.setPayload(""), Data([0]), "a leading NUL stores the empty name")
        XCTAssertEqual(VbanStreamName.setPayload("Stream1"), Data("Stream1".utf8))
        XCTAssertEqual(VbanStreamName.setPayload("ABCDEFGHIJKLMNOPQRS").count, 16)
        XCTAssertEqual(VbanStreamName.decode([0x41, 0xFF, 0x42, 0, 0x43]), "A?B")
    }

    func testPendingNameReconciles() {
        var p = VbanNamePending()
        let first = p.begin("A")
        let second = p.begin("B")
        p.failed(seq: first)
        XCTAssertEqual(p.name, "B", "a stale failure leaves the later write")
        p.reconcile(readAfter: first)
        XCTAssertEqual(p.name, "B")
        p.reconcile(readAfter: second)
        XCTAssertNil(p.name)
    }

    // MARK: Catalogue and gating

    private func list(vban: Row) -> WirelessSources {
        WirelessSources(reply: WLSourcesFixture.reply(rows: [Row(inEffect: 0x07), Row(inEffect: 0x09, caps: 0x0B), vban]))!
    }

    func testOlderFirmwareKeepsTheGreyedRow() {
        let m = WiFiInputs(sources: list(vban: Row(caps: 0)), vbanName: nil)
        let v = m.item(WirelessSources.vban)!
        XCTAssertEqual(v.availability.note, "Not in this firmware")
        XCTAssertNil(v.streamName)
        XCTAssertFalse(v.showsStreamName)
        XCTAssertEqual(m.autoSwitchRows.map(\.id), [WirelessSources.airplay])
    }

    func testBuiltRowIsARealRow() {
        let m = WiFiInputs(sources: list(vban: Row(inEffect: 0x00, caps: 0x0B)), vbanName: "")
        let v = m.item(WirelessSources.vban)!
        XCTAssertTrue(v.isAvailable)
        XCTAssertNil(v.status, "off")
        XCTAssertFalse(v.showsStreamName, "the name shows only while VBAN is on")
        XCTAssertEqual(m.writes(enable: WirelessSources.vban, true).map(\.settings), [0x01])
        XCTAssertEqual(m.autoSwitchScope, "Applies to AirPlay and VBAN.")
    }

    func testListeningAndTheInput() {
        var m = WiFiInputs(sources: list(vban: Row(inEffect: 0x09, caps: 0x0B, live: 0x02)), vbanName: "Bench1")
        XCTAssertEqual(m.item(WirelessSources.vban)?.status?.word, "Listening")
        m = WiFiInputs(sources: list(vban: Row(inEffect: 0x09, caps: 0x0B, live: 0x07)), vbanName: "Bench1")
        XCTAssertEqual(m.item(WirelessSources.vban)?.status?.word, "Playing")
        XCTAssertTrue(m.item(WirelessSources.vban)!.locked)
        m = WiFiInputs(sources: list(vban: Row(inEffect: 0x01, caps: 0x0B)), inputSource: INPUT_SOURCE_VBAN, vbanName: "")
        XCTAssertTrue(m.item(WirelessSources.vban)!.locked, "the picker's selection leads the live bits")
    }

    func testEmptyNameWithAutoSwitchIsCalledOut() {
        let on = WiFiInputs(sources: list(vban: Row(inEffect: 0x09, caps: 0x0B)), vbanName: "")
        XCTAssertTrue(on.item(WirelessSources.vban)!.streamNameMissing)
        let named = WiFiInputs(sources: list(vban: Row(inEffect: 0x09, caps: 0x0B)), vbanName: "Bench1")
        XCTAssertFalse(named.item(WirelessSources.vban)!.streamNameMissing)
        let manual = WiFiInputs(sources: list(vban: Row(inEffect: 0x01, caps: 0x0B)), vbanName: "")
        XCTAssertFalse(manual.item(WirelessSources.vban)!.streamNameMissing, "no auto switch, nothing missing")
        let off = WiFiInputs(sources: list(vban: Row(inEffect: 0x08, caps: 0x0B)), vbanName: "")
        XCTAssertFalse(off.item(WirelessSources.vban)!.streamNameMissing, "VBAN off: the field is hidden")
    }

    func testNameNeverAttachesToAnotherRow() {
        let m = WiFiInputs(sources: list(vban: Row(inEffect: 0x09, caps: 0x0B)), vbanName: "Bench1")
        XCTAssertNil(m.item(WirelessSources.airplay)?.streamName)
        XCTAssertEqual(m.item(WirelessSources.vban)?.streamName, "Bench1")
    }

    // MARK: Backup

    func testBackupCarriesTheStreamName() throws {
        let block = try XCTUnwrap(DeviceStateCapture.wirelessBlock(list(vban: Row(inEffect: 0x09, caps: 0x0B)),
                                                                   vbanName: VbanStreamName(inEffect: "Bench1")))
        XCTAssertEqual(block.sources, [.init(source: 0, settings: 0x07), .init(source: 1, settings: 0x09),
                                       .init(source: 2, settings: 0x09)], "VBAN's enable and auto switch")
        XCTAssertEqual(block.vbanStreamName, "Bench1")
        var backup = DeviceBackup()
        backup.wireless = block
        let back = try DeviceBackupFile.decode(DeviceBackupFile.encode(backup))
        XCTAssertEqual(back.wireless?.vbanStreamName, "Bench1")
        XCTAssertEqual(back.wireless?.restoreSettings, block.sources)
    }

    func testEmptyNameRoundTripsAsEmpty() throws {
        var backup = DeviceBackup()
        backup.wireless = DeviceStateCapture.wirelessBlock(list(vban: Row(inEffect: 0x01, caps: 0x0B)),
                                                           vbanName: VbanStreamName(inEffect: ""))
        let back = try DeviceBackupFile.decode(DeviceBackupFile.encode(backup))
        XCTAssertEqual(back.wireless?.vbanStreamName, "")
    }

    func testOlderBackupsStillLoad() throws {
        let json = #"{"schema":1,"device":{},"presets":[],"wireless":{"bluetoothConfig":7,"sources":[{"source":0,"settings":7},{"source":1,"settings":9}]}}"#
        let b = try DeviceBackupFile.decode(Data(json.utf8))
        XCTAssertNil(b.wireless?.vbanStreamName)
        XCTAssertEqual(b.wireless?.restoreSettings.count, 2)
        let bad = #"{"schema":1,"device":{},"presets":[],"wireless":{"bluetoothConfig":7,"vbanStreamName":42}}"#
        XCTAssertNil(try DeviceBackupFile.decode(Data(bad.utf8)).wireless?.vbanStreamName, "a wrong type is dropped")
        let again = try JSONSerialization.jsonObject(with: DeviceBackupFile.encode(b)) as! [String: Any]
        XCTAssertFalse((again["wireless"] as! [String: Any]).keys.contains("vbanStreamName"), "absent stays absent")
    }

    func testImageWithoutVbanBacksUpNoName() throws {
        let block = try XCTUnwrap(DeviceStateCapture.wirelessBlock(list(vban: Row(caps: 0))))
        XCTAssertNil(block.vbanStreamName)
        XCTAssertEqual(block.sources?.map(\.source), [0, 1])
    }

    func testANameAloneStillPlansTheWirelessStep() {
        var b = DeviceBackup()
        var w = DeviceBackup.WirelessBlock()
        w.vbanStreamName = "Bench1"
        b.wireless = w
        XCTAssertTrue(DeviceRestorePlanner.steps(for: b).contains(.wireless))
    }

    // MARK: Snapshots

    /// One Stats for Nerds column (the window's minimum split three ways).
    @MainActor
    private func renderStats(_ s: VbanStreamStats, _ name: String, height: CGFloat = 520) {
        DarkSnapshot.write(VbanStatsSection(stats: s, onClear: {}).toolColumn().padding(.vertical, 16),
                           name: "stats_vban_\(name)", size: CGSize(width: 250, height: height))
    }

    @MainActor
    func testStatsSnapshots() throws {
        var wifi = [UInt8](repeating: 0, count: 40)
        wifi[0] = 3; wifi[4] = UInt8(bitPattern: -58); wifi[5] = 6
        let playing = try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(), wifi: Data(wifi)))
        renderStats(playing, "playing")
        var f = VbanStatusFixture.Fields()
        f.flags = 0x1D | 0x20
        renderStats(try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: Data(wifi))), "settling")
        f.flags = 0x03
        renderStats(try XCTUnwrap(VbanStreamStats.fromData(status: VbanStatusFixture.reply(f), wifi: nil)),
                    "not_the_input", height: 140)
    }
}
