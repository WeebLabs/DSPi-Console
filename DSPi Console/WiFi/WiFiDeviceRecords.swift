//
//  WiFiDeviceRecords.swift
//  DSPi Console
//
//  The non-secret half of an adopted Wi-Fi device: serial, radio MAC, port
//  and last address, in UserDefaults.  The token lives in WiFiTokenStore.
//

import Foundation

struct WiFiDeviceRecord: Codable, Equatable {
    /// USB serial, 16 upper-case hex characters, compared exactly.
    var serial: String
    /// Radio MAC, lower-case and colon separated, as `WiFiAdvert.mac`.
    var mac: String
    var port: UInt16
    /// Last IPv4 address or host name the device was seen at.
    var lastHost: String?
    var adoptedAt: Date

    /// "02:00:00:00:00:01" form of six MAC bytes.
    static func macString(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    static func normalizedMAC(_ mac: String) -> String {
        mac.lowercased().replacingOccurrences(of: "-", with: ":")
    }
}

final class WiFiDeviceRecords {
    static let defaultsKey = "wifiDeviceRecords"

    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, key: String = WiFiDeviceRecords.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    var all: [WiFiDeviceRecord] {
        lock.lock(); defer { lock.unlock() }
        return load().values.sorted { $0.adoptedAt < $1.adoptedAt }
    }

    func record(forSerial serial: String) -> WiFiDeviceRecord? {
        lock.lock(); defer { lock.unlock() }
        return load()[serial]
    }

    /// For a 48-byte DISCOVER reply, which carries the MAC but no serial.
    func record(forMAC mac: String) -> WiFiDeviceRecord? {
        let wanted = WiFiDeviceRecord.normalizedMAC(mac)
        lock.lock(); defer { lock.unlock() }
        return load().values.first { $0.mac == wanted }
    }

    /// Insert or replace the record for `record.serial`.
    func save(_ record: WiFiDeviceRecord) {
        var r = record
        r.mac = WiFiDeviceRecord.normalizedMAC(r.mac)
        lock.lock(); defer { lock.unlock() }
        var map = load()
        map[r.serial] = r
        write(map)
    }

    /// Change one field set of an existing record; nothing when there is none.
    func update(serial: String, _ change: (inout WiFiDeviceRecord) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard var r = map[serial] else { return }
        change(&r)
        r.mac = WiFiDeviceRecord.normalizedMAC(r.mac)
        map[serial] = r
        write(map)
    }

    func remove(serial: String) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        guard map.removeValue(forKey: serial) != nil else { return }
        write(map)
    }

    private func load() -> [String: WiFiDeviceRecord] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([WiFiDeviceRecord].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.serial, $0) }, uniquingKeysWith: { _, new in new })
    }

    private func write(_ map: [String: WiFiDeviceRecord]) {
        let list = map.values.sorted { $0.serial < $1.serial }
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }
}
