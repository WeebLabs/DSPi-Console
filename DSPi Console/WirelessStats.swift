import SwiftUI

// Stats for Nerds health rows for the wireless inputs.  Layouts are the
// firmware's RADIO page replies (Protocol/dspi_commands.json, RADIO page docs).

private func le16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
private func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}
private func lei32(_ b: [UInt8], _ o: Int) -> Int32 { Int32(bitPattern: le32(b, o)) }

/// RADIO.BT_AUDIO_STATUS (256 B) plus the codec from RADIO.BT_AAC_STATUS (48 B).
struct BluetoothStreamStats: Equatable {
    static let audioLength: UInt16 = 256
    static let aacLength: UInt16 = 48

    var connected = false
    var streaming = false
    var codec = "-"
    /// AAC payload rate of the last second, or nil for SBC.
    var aacKbps: Double? = nil
    var sbcBitpool: Int? = nil
    /// The phone's link signal; nil when the radio has no reading.
    var rssiDbm: Int? = nil
    var playoutState: UInt8 = 0
    var fillMs: Double = 0
    var lowestFillFrames: UInt16 = 0
    var depthMs: UInt16 = 0
    var underruns: UInt32 = 0
    var underrunMs: UInt32 = 0
    var lateDropped: UInt32 = 0
    var sequenceGaps: UInt32 = 0
    var badFrames: UInt32 = 0
    var longestGapMs: Double = 0
    var trimPpm: Double = 0
    var cpuPercent: Double = 0

    static func fromData(audio: Data, aac: Data?) -> BluetoothStreamStats? {
        let b = [UInt8](audio)
        guard b.count >= 228 else { return nil }
        var s = BluetoothStreamStats()
        s.connected = b[0] & 0x08 != 0
        s.streaming = b[0] & 0x20 != 0
        s.rssiDbm = b[167] == 0x80 ? nil : Int(Int8(bitPattern: b[167]))
        s.sequenceGaps = le32(b, 40)
        s.longestGapMs = Double(le32(b, 52)) / 1000
        s.playoutState = b[168]
        s.lowestFillFrames = le16(b, 172)
        s.depthMs = le16(b, 178)
        s.fillMs = Double(le16(b, 180)) / 10
        s.underruns = le32(b, 184)
        s.underrunMs = le32(b, 188)
        s.lateDropped = le32(b, 192)
        s.badFrames = le32(b, 212)
        s.trimPpm = Double(lei32(b, 216)) / 100
        s.cpuPercent = Double(le16(b, 220)) / 10
        let a = aac.map { [UInt8]($0) } ?? []
        if a.count >= 12, a[1] == 1 {
            s.codec = "AAC"
            s.aacKbps = Double(le32(a, 8)) / 1000
        } else if s.streaming || b[18] != 0 {
            // SBC frame header byte 2 is the bitpool of the newest frame.
            s.codec = "SBC"
            s.sbcBitpool = b[23] == 0 ? nil : Int(b[23])
        }
        return s
    }

    var playoutString: String {
        ["Idle", "Filling", "Playing", "Underrun", "Refilling"].indices.contains(Int(playoutState))
            ? ["Idle", "Filling", "Playing", "Underrun", "Refilling"][Int(playoutState)] : "State \(playoutState)"
    }

    var playoutColor: Color {
        switch playoutState {
        case 2: return .green
        case 1, 4: return .orange
        case 3: return .red
        default: return .gray
        }
    }

    var codecString: String {
        if let k = aacKbps { return k > 0 ? String(format: "AAC %.0f kbit/s", k) : "AAC" }
        if let p = sbcBitpool { return "SBC, bitpool \(p)" }
        return codec
    }
}

/// RADIO.AIRPLAY_STATUS (156 B), RADIO.AIRPLAY_STREAM session 0 (240 B) and the Wi-Fi link.
struct AirPlayStreamStats: Equatable {
    static let statusLength: UInt16 = 156
    static let streamLength: UInt16 = 240
    /// One ALAC packet: 352 frames at 44.1 kHz.
    static let packetMs = 352.0 / 44.1

    var session: UInt8 = 0
    var peer = "-"
    var playoutState: UInt8 = 0
    var latencyMs: UInt16 = 0
    var ringPackets: UInt16 = 0
    var underruns: UInt32 = 0
    var missedPackets: UInt32 = 0
    var resendsAsked: UInt32 = 0
    var resendsReceived: UInt32 = 0
    var longestGapMs: Double = 0
    var worstLatenessMs: Double = 0
    var senderPpm: Double = 0
    var trimPpm: Double = 0
    var wifiRssi: Int? = nil
    var wifiChannel: UInt8 = 0
    var wifiLosses: UInt16 = 0

    static func fromData(status: Data, stream: Data?, wifi: Data?) -> AirPlayStreamStats? {
        let b = [UInt8](status)
        guard b.count >= 100 else { return nil }
        var s = AirPlayStreamStats()
        s.session = b[1]
        if b[1] != 0 { s.peer = b[4..<8].map(String.init).joined(separator: ".") }
        s.longestGapMs = Double(le32(b, 24)) / 1000
        s.worstLatenessMs = Double(le32(b, 40)) / 1000
        s.playoutState = b[93]
        s.trimPpm = Double(lei32(b, 96)) / 100
        let r = stream.map { [UInt8]($0) } ?? []
        if r.count >= 72 {
            s.latencyMs = le16(r, 6)
            s.ringPackets = le16(r, 14)
            s.senderPpm = Double(lei32(r, 28)) / 100
            // Session counters from byte 72, in radio/ap_recv.h AP_S_* order.
            let count = Int(le16(r, 2))
            func counter(_ i: Int) -> UInt32 { i < count && 72 + 4 * i + 4 <= r.count ? le32(r, 72 + 4 * i) : 0 }
            s.missedPackets = counter(3)
            s.underruns = counter(4)
            s.resendsAsked = counter(12)
            s.resendsReceived = counter(13)
        }
        let w = wifi.map { [UInt8]($0) } ?? []
        if w.count >= 18 {
            s.wifiRssi = w[0] == 3 ? Int(Int8(bitPattern: w[4])) : nil
            s.wifiChannel = w[5]
            s.wifiLosses = le16(w, 16)
        }
        return s
    }

    var sessionString: String {
        let names = ["Idle", "Connected", "Announced", "Set Up", "Streaming"]
        return names.indices.contains(Int(session)) ? names[Int(session)] : "State \(session)"
    }

    var sessionColor: Color {
        switch session {
        case 4: return playoutState == 2 ? .green : .orange
        case 0: return .gray
        default: return .orange
        }
    }

    var playoutString: String {
        let names = ["Idle", "Timing", "Running", "Resyncing", "Prefilling"]
        return names.indices.contains(Int(playoutState)) ? names[Int(playoutState)] : "State \(playoutState)"
    }

    var missedMs: Double { Double(missedPackets) * Self.packetMs }
}

/// Wi-Fi signal in words, on the Wireless settings scale.
func wirelessSignalString(_ dbm: Int?) -> String {
    guard let dbm else { return "-" }
    let word = dbm >= -60 ? "Good" : dbm >= -72 ? "Fair" : "Weak"
    return "\(dbm) dBm (\(word))"
}
