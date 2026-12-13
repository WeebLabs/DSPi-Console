//
//  BLEDeviceRecords.swift
//  DSPi Console
//
//  What this Mac remembers about each DSPi's BLE control, in UserDefaults:
//  which CoreBluetooth peripheral is which unit (macOS hides the address, so
//  a unit is identified once by DISCOVER and remembered), and whether BLE
//  control was on when last read.  No secret here: the token is WiFiTokenStore's.
//

import Foundation

/// The firmware's BLE and Wi-Fi control share one token and one open mode,
/// so the BLE path reuses the Wi-Fi settings and identity.  Figures: ble_control_spec.md.
enum BLETuning {
    /// The device waits for one request at a time and the link layer retransmits:
    /// 1 s, then 2 s and 3 s, as the firmware's tools/radio/ble_ctrl.py.
    static let resendSchedule: [TimeInterval] = [1, 2, 3]
    static var reliableBudget: TimeInterval { resendSchedule.reduce(0, +) }
    /// One poll: a round trip is about 60 ms, 90 ms at p99 on the bench.
    static let pollDeadline: TimeInterval = 0.5
    /// The device floors a BLE holder's telemetry at 250 ms, so meters update 4 times a second.
    static let telemetryInterval: TimeInterval = 0.25
    /// Display polls of one read go out at most this often; faster ones reuse the last answer.
    static let pollFloor: TimeInterval = 0.25
    /// Poll pause after a reliable answer: the router's next write arrives well within it.
    static let pollHoldAfterReliable: TimeInterval = 0.01
    /// Silence after which a link reads as degraded, then offline (a stall).
    static let degradedAfter: TimeInterval = 4.5
    static let offlineAfter: TimeInterval = 8
    /// The device lapses a silent holder after 10 s; this plus `reliableBudget` stays under it.
    static let reclaimAfter: TimeInterval = 3.5
    /// Scan, connect, discover and subscribe; the device advertises every 152.5 ms (1 s while it plays A2DP).
    static let connectTimeout: TimeInterval = 8
    /// How long a hub connect over BLE may take, identity read included.
    static let connectWindow: TimeInterval = 10
    /// Longest wait for BYE's write acknowledgement before disconnecting anyway.
    static let byeWait: TimeInterval = 0.5
    /// A unit counts as in range this long after its last advertisement.
    static let sightingFreshness: TimeInterval = 20
    /// Scan rounds: listen this long, then pause, while nothing is connected.
    static let scanOn: TimeInterval = 6
    static let scanOff: TimeInterval = 9
    /// Pause before an unknown advertiser that failed to identify is tried again.
    static let identifyRetry: TimeInterval = 120
    /// Link polls a hub sends one device over BLE: a 60 ms round trip leaves room for the UI's own.
    static let maxPollRequestsPerSecond: Double = 8
}

extension UDPControlTuning {
    /// The engine's timings for the BLE carrier.
    static var bluetooth: UDPControlTuning {
        var t = UDPControlTuning()
        t.resendSchedule = BLETuning.resendSchedule
        t.pollDeadline = BLETuning.pollDeadline
        t.degradedAfter = BLETuning.degradedAfter
        t.offlineAfter = BLETuning.offlineAfter
        t.reclaimAfter = BLETuning.reclaimAfter
        t.telemetryInterval = BLETuning.telemetryInterval
        t.telemetrySlowDivider = 2
        t.telemetryStallAfter = 1.5
        t.singleFlight = true
        t.chunkSize = BLEControl.chunkSize
        t.pollFloor = BLETuning.pollFloor
        t.pollHoldAfterReliable = BLETuning.pollHoldAfterReliable
        return t
    }
}

struct BLEDeviceRecord: Codable, Equatable {
    /// USB serial, 16 upper-case hex characters, compared exactly.
    var serial: String
    /// CoreBluetooth's identifier for this unit on this Mac, once identified over BLE.
    var peripheralID: UUID?
    /// The advertised unit name, for the picker before anything else is known.
    var name: String?
    /// BLE control was on when this Mac last read the device (over USB, or by
    /// finding it advertising).  Console starts Bluetooth only while some record says so.
    var controlOn: Bool
    /// The device allowed any client (open mode) when it was last identified.
    var openMode: Bool = false
}

final class BLEDeviceRecords {
    static let defaultsKey = "bleDeviceRecords"

    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, key: String = BLEDeviceRecords.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    var all: [BLEDeviceRecord] {
        lock.lock(); defer { lock.unlock() }
        return load().values.sorted { $0.serial < $1.serial }
    }

    /// Some unit is known to have BLE control on: the reason to start Bluetooth at all.
    var anyControlOn: Bool { all.contains { $0.controlOn } }

    func record(forSerial serial: String) -> BLEDeviceRecord? {
        lock.lock(); defer { lock.unlock() }
        return load()[serial]
    }

    func record(forPeripheral id: UUID) -> BLEDeviceRecord? {
        lock.lock(); defer { lock.unlock() }
        return load().values.first { $0.peripheralID == id }
    }

    /// Change the record for `serial`, making it first when there is none.
    /// An identifier moved to this serial is taken off any other one.
    func update(serial: String, _ change: (inout BLEDeviceRecord) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        var r = map[serial] ?? BLEDeviceRecord(serial: serial, controlOn: false)
        let before = r
        change(&r)
        guard r != before || map[serial] == nil else { return }
        if let id = r.peripheralID {
            for (s, other) in map where s != serial && other.peripheralID == id { map[s]?.peripheralID = nil }
        }
        map[serial] = r
        write(map)
    }

    func remove(serial: String) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard map.removeValue(forKey: serial) != nil else { return }
        write(map)
    }

    private func load() -> [String: BLEDeviceRecord] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([BLEDeviceRecord].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.serial, $0) }, uniquingKeysWith: { _, new in new })
    }

    private func write(_ map: [String: BLEDeviceRecord]) {
        let list = map.values.sorted { $0.serial < $1.serial }
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }
}
