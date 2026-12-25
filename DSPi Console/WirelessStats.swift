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
    /// AAC payload rate of the last second, or nil for another codec.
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
        } else if a.count >= 12, a[1] == 2 || a[1] == 3 {
            s.codec = a[1] == 2 ? "aptX HD" : "aptX"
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

/// RADIO.VBAN_STATUS (134 B) and the Wi-Fi link.  Layout: firmware vban.c vban_status().
struct VbanStreamStats: Equatable {
    static let statusLength: UInt16 = 134

    enum Flag {
        static let on: UInt8 = 0x01
        static let autoSwitch: UInt8 = 0x02
        static let isInput: UInt8 = 0x04
        static let locked: UInt8 = 0x08
        static let streamLive: UInt8 = 0x10
        /// The stream's first 5 s: arrival gap statistics are held off.
        static let settling: UInt8 = 0x20
    }

    var flags: UInt8 = 0
    var playoutState: UInt8 = 0
    var channels: UInt8 = 0
    var sender = "-"
    var senderPort: UInt16 = 0
    var samplesPerPacket: UInt16 = 0
    var streamName = ""
    var rateHz: UInt32 = 0
    var latencyMs: UInt16 = 0
    var mostLatencyMs: UInt16 = 0
    var ringFrames: UInt32 = 0
    var fillFrames: UInt32 = 0
    var packets: UInt32 = 0
    var bytes: UInt32 = 0
    var lost: UInt32 = 0
    var late: UInt32 = 0
    var reordered: UInt32 = 0
    var duplicates: UInt32 = 0
    var foreign: UInt32 = 0
    var refused: UInt32 = 0
    var bad: UInt32 = 0
    var pastRing: UInt32 = 0
    var longestGapUs: UInt32 = 0
    /// Arrival gaps under 10, 20, 50, 100, 200 ms and longer.
    var gapHistogram: [UInt16] = Array(repeating: 0, count: 6)
    var underruns: UInt32 = 0
    var silentFrames: UInt32 = 0
    var resyncs: UInt32 = 0
    var skippedFrames: UInt32 = 0
    var trimPpm: Double = 0
    var depthErrorUs: Int32 = 0
    var clockWindows: UInt16 = 0
    var streams: UInt16 = 0
    /// Nil before the first packet.
    var sinceLastPacketMs: UInt32? = nil
    var wifiRssi: Int? = nil
    var wifiChannel: UInt8 = 0
    var wifiLosses: UInt16 = 0

    var isInput: Bool { flags & Flag.isInput != 0 }
    var streamLive: Bool { flags & Flag.streamLive != 0 }
    var settling: Bool { flags & Flag.settling != 0 }

    /// Bytes 1 to 131 read zero unless VBAN is the input, so only byte 0 is read then.
    static func fromData(status: Data, wifi: Data?) -> VbanStreamStats? {
        let b = [UInt8](status)
        guard b.count >= Int(statusLength) else { return nil }
        var s = VbanStreamStats()
        s.flags = b[0]
        let w = wifi.map { [UInt8]($0) } ?? []
        if w.count >= 18 {
            s.wifiRssi = w[0] == 3 ? Int(Int8(bitPattern: w[4])) : nil
            s.wifiChannel = w[5]
            s.wifiLosses = le16(w, 16)
        }
        guard s.isInput else { return s }
        s.playoutState = b[1]
        s.channels = b[2]
        if s.streamLive {
            s.sender = b[4..<8].map(String.init).joined(separator: ".")
            s.senderPort = le16(b, 8)
        }
        s.samplesPerPacket = le16(b, 10)
        s.streamName = VbanStreamName.decode(b[12..<28])
        s.rateHz = le32(b, 28)
        s.latencyMs = le16(b, 32)
        s.mostLatencyMs = le16(b, 34)
        s.ringFrames = le32(b, 36)
        s.fillFrames = le32(b, 40)
        let c = (0..<10).map { le32(b, 44 + 4 * $0) }
        (s.packets, s.bytes, s.lost, s.late, s.reordered) = (c[0], c[1], c[2], c[3], c[4])
        (s.duplicates, s.foreign, s.refused, s.bad, s.pastRing) = (c[5], c[6], c[7], c[8], c[9])
        s.longestGapUs = le32(b, 84)
        s.gapHistogram = (0..<6).map { le16(b, 88 + 2 * $0) }
        s.underruns = le32(b, 100)
        s.silentFrames = le32(b, 104)
        s.resyncs = le32(b, 108)
        s.skippedFrames = le32(b, 112)
        s.trimPpm = Double(lei32(b, 116)) / 100
        s.depthErrorUs = lei32(b, 120)
        s.clockWindows = le16(b, 124)
        s.streams = le16(b, 126)
        let since = le32(b, 128)
        s.sinceLastPacketMs = since == 0xFFFF_FFFF ? nil : since
        return s
    }

    /// The stream's state in one word, for the section's state row.
    var stateString: String {
        if !isInput { return "Not the input" }
        if !streamLive { return "No Stream" }
        if settling { return "Settling" }
        return playoutState == 2 ? "Playing" : playoutString
    }

    var stateColor: Color {
        if !isInput || !streamLive { return .gray }
        if settling { return .yellow }
        return playoutState == 2 ? .green : .orange
    }

    var playoutString: String {
        let names = ["Idle", "Timing", "Running", "Resyncing", "Prefilling"]
        return names.indices.contains(Int(playoutState)) ? names[Int(playoutState)] : "State \(playoutState)"
    }

    var senderString: String { streamLive ? "\(sender):\(senderPort)" : "-" }

    var formatString: String {
        guard streamLive, rateHz > 0 else { return "-" }
        return String(format: "%.1f kHz", Double(rateHz) / 1000) + ", \(channels) ch"
    }

    private func ms(frames: UInt32) -> Double { rateHz > 0 ? Double(frames) * 1000 / Double(rateHz) : 0 }

    var bufferMs: Double { ms(frames: fillFrames) }
    var silentMs: Double { ms(frames: silentFrames) }
    /// Duplicates, other senders, the wrong format and malformed packets: all dropped on arrival.
    var ignoredPackets: UInt32 { duplicates &+ foreign &+ refused &+ bad }
}

/// Stats for Nerds' VBAN section; the clear button sends RADIO.VBAN_STATUS SET 1.
struct VbanStatsSection: View {
    var stats: VbanStreamStats
    var onClear: () -> Void

    static let notInputNote = "Counters show while VBAN is the input source."

    var body: some View {
        let s = stats
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StatsSectionLabel(title: "VBAN INPUT")
                Spacer()
                if s.isInput {
                    Button("Clear Counters", action: onClear)
                        .controlSize(.small)
                        .help("Set every VBAN counter back to zero")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                StatsStateRow(title: "Stream", color: s.stateColor, value: s.stateString)
                if s.isInput {
                    SystemInfoRow(title: "Stream Name", value: s.streamLive && !s.streamName.isEmpty ? s.streamName : "-")
                    SystemInfoRow(title: "Sender", value: s.senderString)
                    SystemInfoRow(title: "Format", value: s.formatString)
                    SystemInfoRow(title: "Packet Size", value: s.streamLive ? "\(s.samplesPerPacket) frames" : "-")
                    SystemInfoRow(title: "Playout", value: s.playoutString)
                    SystemInfoRow(title: "Latency", value: "\(s.latencyMs) ms, most \(s.mostLatencyMs)")
                    SystemInfoRow(title: "Buffer", value: String(format: "%.0f ms", s.bufferMs))
                    SystemInfoRow(title: "Underruns", value: "\(s.underruns) (" + String(format: "%.0f ms", s.silentMs) + ")",
                                  valueColor: s.underruns > 0 ? .orange : .primary)
                    SystemInfoRow(title: "Lost Packets", value: "\(s.lost)",
                                  valueColor: s.lost > 0 ? .orange : .primary)
                    SystemInfoRow(title: "Late Packets", value: "\(s.late)")
                    SystemInfoRow(title: "Reordered", value: "\(s.reordered)")
                    SystemInfoRow(title: "Ignored Packets", value: "\(s.ignoredPackets)")
                        .help("Duplicates \(s.duplicates), other senders \(s.foreign), wrong format \(s.refused), malformed \(s.bad)")
                    SystemInfoRow(title: "Longest Arrival Gap",
                                  value: s.settling ? "Settling" : String(format: "%.1f ms", Double(s.longestGapUs) / 1000))
                        .help("Measured from 5 s after each stream starts")
                    SystemInfoRow(title: "Resyncs", value: "\(s.resyncs)")
                        .help("Times playback was placed in the buffer. Each stream start counts 2.")
                    SystemInfoRow(title: "Clock Trim", value: String(format: "%+.2f ppm", s.trimPpm))
                    SystemInfoRow(title: "Wi-Fi Signal", value: wirelessSignalString(s.wifiRssi))
                    SystemInfoRow(title: "Wi-Fi Channel", value: s.wifiChannel == 0 ? "-" : "\(s.wifiChannel)")
                    SystemInfoRow(title: "Wi-Fi Drops", value: "\(s.wifiLosses)")
                } else {
                    Text(Self.notInputNote)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}
