//
//  WirelessSources.swift
//  DSPi Console
//
//  RADIO.WL_SOURCES: one row per wireless audio source (Bluetooth, AirPlay,
//  VBAN).  Layout: firmware Documentation/Features/wifi_bluetooth/wireless_sources_spec.md.
//

import Foundation

struct WirelessSources: Equatable {
    static let bluetooth = 0
    static let airplay = 1
    static let vban = 2
    /// Not reported by firmware yet: the next row it adds.
    static let opusRTP = 3

    /// Settings bits, the same in "in effect" and "stored" and in a SET.
    enum Bit {
        static let enabled: UInt8 = 0x01
        static let discoverable: UInt8 = 0x02
        static let connectable: UInt8 = 0x04
        static let autoSwitch: UInt8 = 0x08
    }

    struct Caps: OptionSet, Equatable {
        let rawValue: UInt8
        static let built = Caps(rawValue: 0x01)
        static let autoSwitch = Caps(rawValue: 0x02)
        static let scanModes = Caps(rawValue: 0x04)   // discoverable and connectable
        static let input = Caps(rawValue: 0x08)
    }

    struct Live: OptionSet, Equatable {
        let rawValue: UInt8
        static let isInput = Live(rawValue: 0x01)
        static let reachable = Live(rawValue: 0x02)
        static let playing = Live(rawValue: 0x04)
        static let returnArmed = Live(rawValue: 0x08)
        static let sessionWaiting = Live(rawValue: 0x10)
    }

    struct Row: Equatable {
        var index: Int
        /// The queued value while a write waits, else the stored one: what the controls show.
        var inEffect: UInt8
        var stored: UInt8
        var caps: Caps
        var live: Live
        /// A write of this row's own settings is queued and not yet in flash.
        var writeQueued: Bool

        var isBuilt: Bool { caps.contains(.built) }
        var enabled: Bool { inEffect & Bit.enabled != 0 }
        var autoSwitch: Bool { inEffect & Bit.autoSwitch != 0 }

        /// The bits a SET to this row may carry; anything else is VC_ERR_VALUE.
        var writableBits: UInt8 {
            Bit.enabled | (caps.contains(.autoSwitch) ? Bit.autoSwitch : 0)
                | (caps.contains(.scanModes) ? Bit.discoverable | Bit.connectable : 0)
        }
    }

    /// Header flag 1: some radio settings write is queued (not necessarily one of these rows).
    var radioWriteQueued = false
    var rows: [Row] = []

    func row(_ index: Int) -> Row? { rows.first { $0.index == index } }

    /// Count and row size come from the header, so a firmware with more rows or
    /// longer rows parses; a reply too short for a row ends the list there.
    init?(reply d: Data) {
        let b = [UInt8](d)
        guard b.count >= 4, b[1] >= 4 else { return nil }
        let count = Int(b[0]), size = Int(b[1])
        radioWriteQueued = b[2] & 0x01 != 0
        for i in 0..<count {
            let at = 4 + i * size
            guard at + 4 <= b.count else { break }
            rows.append(Row(index: i, inEffect: b[at], stored: b[at + 1],
                            caps: Caps(rawValue: b[at + 2]), live: Live(rawValue: b[at + 3]),
                            writeQueued: i < 8 && b[3] & (1 << i) != 0))
        }
    }

    init(rows: [Row] = [], radioWriteQueued: Bool = false) {
        self.rows = rows
        self.radioWriteQueued = radioWriteQueued
    }

    /// The SET payload: u8 source index, u8 settings bits.
    static func setPayload(source: Int, settings: UInt8) -> Data {
        Data([UInt8(truncatingIfNeeded: source), settings])
    }

    static func name(_ source: Int) -> String {
        switch source {
        case bluetooth: return "Bluetooth"
        case airplay: return "AirPlay"
        case vban: return "VBAN"
        case opusRTP: return "Opus over RTP"
        default: return "Wireless source \(source)"
        }
    }
}
