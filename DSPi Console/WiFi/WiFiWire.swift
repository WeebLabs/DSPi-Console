//
//  WiFiWire.swift
//  DSPi Console
//
//  The firmware's UDP control framing, the tuning every Wi-Fi piece shares,
//  and the DISCOVER and DNS-SD parsers.  Pure values, no sockets.  Wire
//  format: firmware current_architecture.md "UDP control transport" and
//  DSPi-Link spec 9.1.2; plan in Documentation/wifi_device_support_plan.md.
//

import Foundation

/// Every Wi-Fi timing and size in one place.  The basis of each figure is in
/// Documentation/wifi_device_support_plan.md, "Delivery classes and timing".
enum WiFiTuning {
    static let defaultPort: UInt16 = 43715
    static let bonjourServiceType = "_dspi._udp"
    /// Waits before each resend of a reliable request, the same seq every time;
    /// the firmware's own client (tools/dspi_test/device.py UDP_RETRY_S).
    static let resendSchedule: [TimeInterval] = [0.15, 0.3, 0.6, 1.2]
    /// Longest a reliable request can wait before answering TIMEOUT.
    static var reliableBudget: TimeInterval { resendSchedule.reduce(0, +) }
    /// A disposable poll is sent once and dropped after this: the longest round
    /// trip measured under Bluetooth load (170 ms) plus a margin.
    static let pollDeadline: TimeInterval = 0.2
    /// HELLO period while notifications are wanted.  The device drops its
    /// notification peer 10 s after the last authenticated request.
    static let helloInterval: TimeInterval = 3
    /// Silence after which a link reads as degraded, then offline.
    static let degradedAfter: TimeInterval = 4
    static let offlineAfter: TimeInterval = 10
    /// Silence after which the next request starts with HELLO.  The device
    /// lapses a silent holder after 10 s; this plus `reliableBudget` stays under it.
    static let reclaimAfter: TimeInterval = 7
    /// How long a USB detach may wait for the Wi-Fi path before the device
    /// goes offline like any other detach.
    static let failoverWindow: TimeInterval = 2
    /// Largest GET reply or SET payload, and the largest datagram the device
    /// takes.  It drops IP fragments, so nothing longer is ever answered.
    static let chunkSize = 512
    static let maxDatagram = 532
    /// How long a DISCOVER round listens for replies.
    static let discoverListen: TimeInterval = 1.0
    /// Pause between attempts to reach a dropped device again; the hub keeps
    /// trying for the registry's offline grace (60 s).
    static let reconnectInterval: TimeInterval = 3
    /// After a failed automatic connect to an idle-discovered device, how long
    /// before that device is tried again.
    static let autoConnectCooldown: TimeInterval = 15
    /// How recent a DISCOVER answer must be to count as the board being up.
    static let discoverAnswerFreshness: TimeInterval = 3
    /// Ceiling on all Link polls the hub sends one device over Wi-Fi.  The bench
    /// kept audio clean through a 200 req/s soak; 50 leaves a 4x margin for the
    /// UI's own reads and a radio shared with Bluetooth.
    static let maxPollRequestsPerSecond: Double = 50
    /// Telemetry push period: the view model's meter timer, so a push serves each tick.
    static let telemetryInterval: TimeInterval = 0.06
    /// Slow sections (status reads polled at 0.3 s or slower) ride every 4th push, 240 ms.
    static let telemetrySlowDivider: UInt8 = 4
    /// No push for this long while subscribed: poll again and resubscribe after a backoff.
    static let telemetryStallAfter: TimeInterval = 1.0
    /// The SET is re-sent this often: a keepalive, and a repair if the device dropped us unseen.
    static let telemetryKeepalive: TimeInterval = 3
    static let telemetryRetryBackoff: [TimeInterval] = [0.5, 1, 2, 4, 8, 15, 30]
}

/// GETs that only feed a live display: meters, analyser frames, status
/// counters.  A hub uses it for remote sessions, whose requests cannot say which
/// reads are polls; the local UI marks its polls itself (`DeviceTransport.poll`).
enum WiFiPollClass {
    static let displayTelemetry: Set<VendorCommand> = [
        VC.MEAS.LEVELS, VC.MEAS.RTA_BANDS, VC.MEAS.RTA_BANDS_ALL, VC.MEAS.RTA_BINS, VC.MEAS.RTA_STATUS,
        VC.MEAS.SIGGEN_STATUS, VC.DYN.LIMITER_METERS, VC.FX.UPMIX_STATUS, VC.FX.SUBHARM_METER,
        VC.OUTPUT.LATENCY_STATUS, VC.SYS.PIPELINE_STATS, VC.SYS.USB_AUDIO_STATUS, VC.SYS.SPDIF_TX_STATS,
        VC.CLOCK.I2S_SLAVE_STATUS, VC.SYS.BUFFER_STATS, VC.OUTPUT.ADAT_TX_STATUS, VC.INPUT.LG_SOUND_SYNC_STATUS,
        VC.INPUT.SPDIF_RX_STATUS,
    ]

    static func isDisplayTelemetry(_ command: VendorCommand) -> Bool { displayTelemetry.contains(command) }
}

enum WiFiWire {
    static let sync: UInt8 = 0xA5
    static let version: UInt8 = 1
    static let requestHeaderSize = 20
    static let replyHeaderSize = 8
    static let notifyHeaderSize = 6
    static let tokenLength = 8
    static let discoverPayloadSize = 48
    /// HELLO identity payload and the holder name field (firmware "One network controller").
    static let clientIDLength = 8
    static let holderNameLength = 24
    static let helloPayloadSize = 33

    enum PacketType: UInt8 {
        case set = 0x01, get = 0x02, discover = 0x10, hello = 0x20, bye = 0x21, notify = 0x40
    }
    /// The control-taken notice, sent once to a holder another client displaced.
    static let controlTakenType: UInt8 = 0x41
    /// A telemetry push to the subscribed holder (firmware "Telemetry push").
    static let telemetryType: UInt8 = 0x42
    static let telemetryHeaderSize = 13
    static let telemetrySectionHeaderSize = 3
    static let replyBit: UInt8 = 0x80

    /// Firmware statuses that exist only on this transport.  The hub consumes
    /// them and never forwards them (Link spec 8.1).
    enum AccessStatus: UInt8 {
        case auth = 0x08       // wrong or no token
        case disabled = 0x09   // Wi-Fi control switched off
        case inUse = 0x0A      // another client holds control; the request did not run
    }

    /// The UDP `wIndex` carries the page in its high byte and 0 below; USB
    /// adds its interface number, which the device does not want here.
    static func wireIndex(_ usbIndex: UInt16) -> UInt16 { usbIndex & 0xFF00 }

    struct Request: Equatable {
        var type: PacketType
        var seq: UInt16
        var token: Data
        var bRequest: UInt8 = 0
        var wValue: UInt16 = 0
        var wIndex: UInt16 = 0
        var wLength: UInt16 = 0
        var payload = Data()

        /// A token shorter than 8 bytes is zero padded; DISCOVER sends zeros.
        func encode() -> Data {
            var d = Data(capacity: WiFiWire.requestHeaderSize + payload.count)
            d.append(WiFiWire.sync)
            d.append(type.rawValue)
            d.appendLE(seq)
            var tok = token.prefix(WiFiWire.tokenLength)
            if tok.count < WiFiWire.tokenLength { tok.append(Data(count: WiFiWire.tokenLength - tok.count)) }
            d.append(tok)
            d.append(bRequest)
            d.append(0)
            d.appendLE(wValue)
            d.appendLE(wIndex)
            d.appendLE(wLength)
            d.append(payload)
            return d
        }

        static func decode(_ d: Data) -> Request? {
            let b = [UInt8](d)
            guard b.count >= WiFiWire.requestHeaderSize, b[0] == WiFiWire.sync,
                  let type = PacketType(rawValue: b[1]) else { return nil }
            return Request(type: type, seq: le16(b, 2), token: Data(b[4..<12]), bRequest: b[12],
                           wValue: le16(b, 14), wIndex: le16(b, 16), wLength: le16(b, 18),
                           payload: Data(b[20...]))
        }
    }

    struct Reply: Equatable {
        /// The request type this answers, without the reply bit.
        var type: PacketType
        var seq: UInt16
        var status: UInt8
        var payload: Data

        func encode() -> Data {
            var d = Data([WiFiWire.sync, type.rawValue | WiFiWire.replyBit])
            d.appendLE(seq)
            d.append(status)
            d.append(0)
            d.appendLE(UInt16(payload.count))
            d.append(payload)
            return d
        }
    }

    enum Datagram: Equatable {
        case reply(Reply)
        /// One notification packet, as on USB.
        case notification(Data)
        /// Another client took control; the new holder's name, empty when anonymous.
        case controlTaken(String)
        case telemetry(Telemetry)
    }

    /// One telemetry datagram.  Each section's payload is byte for byte the
    /// reply of the GET it replaces.
    struct Telemetry: Equatable {
        struct Section: Equatable {
            var id: UInt8
            var payload: Data
        }
        var seq: UInt16
        /// Device `time_us_32()` when the sections began to be read; wraps.  Not used
        /// for ordering: within an epoch the sequence alone is enough.
        var deviceTimeUs: UInt32
        var part: UInt8
        var partCount: UInt8
        /// +1 each time a subscription starts from unsubscribed, wrapping; seq restarts with it.
        var epoch: UInt8
        var sections: [Section]

        func encode() -> Data {
            var body = Data()
            for s in sections {
                body.append(s.id)
                body.appendLE(UInt16(s.payload.count))
                body.append(s.payload)
            }
            var d = Data([WiFiWire.sync, WiFiWire.telemetryType])
            d.appendLE(seq)
            d.appendLE(UInt16(body.count))
            d.appendLE32(deviceTimeUs)
            d.append(part)
            d.append(partCount)
            d.append(epoch)
            d.append(body)
            return d
        }

        /// Strict: the body length must match the datagram, every section must
        /// fit exactly, and the part fields must be 0 of 1, or 0 or 1 of 2.
        static func decode(_ b: [UInt8]) -> Telemetry? {
            let h = WiFiWire.telemetryHeaderSize
            guard b.count >= h, b[0] == WiFiWire.sync, b[1] == WiFiWire.telemetryType,
                  Int(le16(b, 4)) == b.count - h else { return nil }
            let part = b[10], count = b[11]
            guard (1...2).contains(count), part < count else { return nil }
            var sections: [Section] = []
            var i = h
            while i < b.count {
                guard b.count - i >= WiFiWire.telemetrySectionHeaderSize else { return nil }
                let n = Int(le16(b, i + 1))
                let start = i + WiFiWire.telemetrySectionHeaderSize
                guard b.count - start >= n else { return nil }
                sections.append(Section(id: b[i], payload: Data(b[start..<(start + n)])))
                i = start + n
            }
            let time = UInt32(b[6]) | UInt32(b[7]) << 8 | UInt32(b[8]) << 16 | UInt32(b[9]) << 24
            return Telemetry(seq: le16(b, 2), deviceTimeUs: time, part: part, partCount: count, epoch: b[12],
                             sections: sections)
        }
    }

    /// nil for anything that is not a well-formed reply, notification or push.
    static func decode(_ d: Data) -> Datagram? {
        let b = [UInt8](d)
        guard b.count >= 2, b[0] == sync else { return nil }
        if b[1] == telemetryType {
            return Telemetry.decode(b).map { .telemetry($0) }
        }
        if b[1] == controlTakenType {
            guard b.count >= notifyHeaderSize else { return nil }
            let n = min(Int(le16(b, 4)), b.count - notifyHeaderSize)
            return .controlTaken(holderName(Array(b[notifyHeaderSize..<(notifyHeaderSize + n)])))
        }
        if b[1] == PacketType.notify.rawValue {
            guard b.count >= notifyHeaderSize else { return nil }
            let n = Int(le16(b, 4))
            guard b.count >= notifyHeaderSize + n else { return nil }
            return .notification(Data(b[notifyHeaderSize..<(notifyHeaderSize + n)]))
        }
        guard b[1] & replyBit != 0, let type = PacketType(rawValue: b[1] & ~replyBit),
              b.count >= replyHeaderSize else { return nil }
        let n = Int(le16(b, 6))
        guard b.count >= replyHeaderSize + n else { return nil }
        return .reply(Reply(type: type, seq: le16(b, 2), status: b[4],
                            payload: Data(b[replyHeaderSize..<(replyHeaderSize + n)])))
    }

    /// A reply status as the command layer sees it.  AUTH, DISABLED and IN_USE
    /// mean the device is out of reach for control, so they read as NO_DEVICE;
    /// the link reports which one through `WiFiAccessProblem`.
    static func linkStatus(_ raw: UInt8) -> LinkStatus {
        if AccessStatus(rawValue: raw) != nil { return .noDevice }
        return LinkStatus(decoding: raw)
    }

    /// The device refuses these over Wi-Fi with VC_ERR_BLOCKED, so the
    /// transport refuses them locally and the UI can disable them up front.
    /// STORE.ALL_PARAMS is not one: the transport moves it in chunks.
    static func isRefusedOverWiFi(_ command: VendorCommand, isSet: Bool) -> Bool {
        if command == VC.STORE.ALL_PARAMS || command == VC.STORE.ALL_PARAMS_CHUNK { return false }
        guard let info = VendorCommandRegistry.info(for: command) else { return false }
        if info.flags.contains(.usbOnly) { return true }
        return isSet && (info.flags.contains(.setUsbOnly) || info.flags.contains(.wiredOnly))
    }

    static func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }

    /// HELLO payload: client ID[8], name[24] UTF-8 NUL padded, flags (bit 0 take control).
    static func helloPayload(clientID: Data, name: String, take: Bool) -> Data {
        var d = Data(clientID.prefix(clientIDLength))
        if d.count < clientIDLength { d.append(Data(count: clientIDLength - d.count)) }
        var n = Data(truncatedName(name, maxBytes: holderNameLength).utf8)
        n.append(Data(count: holderNameLength - n.count))
        d.append(n)
        d.append(take ? 1 : 0)
        return d
    }

    /// A name cut to at most `maxBytes` of UTF-8 on a character boundary.
    static func truncatedName(_ name: String, maxBytes: Int) -> String {
        var out = ""
        var used = 0
        for ch in name {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }

    /// A NUL-padded name off the wire, control characters dropped.  Empty for
    /// an anonymous client; bad UTF-8 is replaced, never fatal.
    static func holderName(_ bytes: [UInt8]) -> String {
        let raw = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Control holder

/// Who holds a device's network control, from DISCOVER.  The firmware serves
/// one network client at a time; USB, UART and I2C are never blocked.
struct WiFiHolder: Equatable {
    /// 8 bytes; all zero for an anonymous client (one that sent no HELLO identity).
    var clientID: Data
    /// Empty for an anonymous client.
    var name: String

    var isAnonymous: Bool { clientID.allSatisfy { $0 == 0 } }
}

/// DISCOVER payload bytes 64 to 96, from firmware built after 2026-12-06.
struct WiFiControlAdvert: Equatable {
    /// Open mode: any client on the network may control the device, no token checked.
    var openMode: Bool
    /// nil while control is free.
    var holder: WiFiHolder?
}

// MARK: - Liveness and access

/// How a Wi-Fi link to one device is doing, from the replies it gets.
enum WiFiLiveness: Equatable {
    /// Not started, or stopped.
    case idle
    case online
    /// Silent for `WiFiTuning.degradedAfter`: requests may be timing out.
    case degraded
    /// Silent for `WiFiTuning.offlineAfter`, or refused for access.
    case offline
}

/// Why the device stopped serving this Mac, as opposed to merely going quiet.
enum WiFiAccessProblem: Equatable {
    /// AUTH: someone set a new token over USB.  Recovery is re-adoption over USB.
    case tokenRejected
    /// DISABLED: Wi-Fi control was switched off on the device.
    case controlDisabled
    /// AUTH to a link with no token: the device left open mode.
    case openModeOff
    /// IN_USE before this Mac held control.  `holder` nil or empty: anonymous.
    case inUse(holder: String?)
    /// Another client took control from this Mac: the notice, or IN_USE after holding it.
    case controlTaken(by: String?)

    /// The terminal cases: the link sends nothing more until a person acts
    /// (Take Control, picking the device again, or USB).  Never retried on a timer.
    var isTerminal: Bool {
        switch self {
        case .controlDisabled: return false
        default: return true
        }
    }

    /// Another controller holds the device: listed, and Take Control offered.
    var isHeldElsewhere: Bool {
        switch self {
        case .inUse, .controlTaken: return true
        default: return false
        }
    }

    var holderName: String? {
        switch self {
        case .inUse(let n), .controlTaken(let n): return n.flatMap { $0.isEmpty ? nil : $0 }
        default: return nil
        }
    }

    var userMessage: String {
        switch self {
        case .tokenRejected:
            return "The device rejected this Mac's access token. Connect it over USB to set it up again."
        case .controlDisabled:
            return "Wi-Fi control is off on the device. Connect it over USB to turn it on."
        case .openModeOff:
            return "This DSPi no longer allows any Console on the network. Connect it over USB to set up Wi-Fi control from this Mac."
        case .inUse:
            return "This DSPi is in use by \(holderName ?? "another controller")."
        case .controlTaken:
            return holderName.map { "Disconnected because \($0) took control of this DSPi." }
                ?? "Disconnected because another controller took control of this DSPi."
        }
    }

    /// "In use by <name>", or the anonymous wording, for the picker and the prompt.
    static func inUseText(_ holder: String?) -> String {
        guard let holder, !holder.isEmpty else { return "In use by another controller" }
        return "In use by \(holder)"
    }

    /// The same problem with the holder's name filled in when the device did not send it.
    func naming(_ holder: String?) -> WiFiAccessProblem {
        guard holderName == nil, let holder, !holder.isEmpty else { return self }
        switch self {
        case .inUse: return .inUse(holder: holder)
        case .controlTaken: return .controlTaken(by: holder)
        default: return self
        }
    }
}

// MARK: - Discovery

/// One sighting of a device on the network, from a DISCOVER reply or DNS-SD.
struct WiFiAdvert: Equatable {
    enum Source: Equatable { case discover, bonjour }

    var source: Source
    /// The USB serial, once the firmware carries it (see `WiFiIdentityField`).
    var serial: String?
    /// Radio MAC, lower-case and colon separated.  DISCOVER only.
    var mac: String?
    /// IPv4 address in dotted form, or a host name from DNS-SD.
    var host: String
    var port: UInt16
    /// 0 RP2040, 1 RP2350, as `SYS.PLATFORM` reports.
    var platform: UInt8?
    var firmware: FirmwareVersion?
    var vendorMajor: UInt8?
    var wireVersion: UInt8?
    var name: String?
    /// DISCOVER flag 2: a token is provisioned.  nil when unknown.
    var tokenProvisioned: Bool?
    /// DNS-SD instance name, for resolving and for withdrawal.
    var instance: String?
    /// Open mode and the holder, nil from firmware whose reply stops at 64 bytes.
    var control: WiFiControlAdvert? = nil
}

/// Where the serial sits in each advert: the USB iSerialNumber, 16 upper-case
/// hex characters, compared as an exact string.  A 48-byte DISCOVER reply or
/// a TXT record without `sn` predates it; identify by the recorded MAC then.
enum WiFiIdentityField {
    /// DISCOVER payload bytes 48 to 63, ASCII with no NUL.  Fields are only
    /// ever appended, so bytes past 64 are ignored.
    static let discoverSerialOffset = 48
    static let serialLength = 16
    static let txtSerialKey = "sn"

    static func serial(fromDiscoverPayload p: [UInt8]) -> String? {
        let start = discoverSerialOffset
        guard p.count >= start + serialLength else { return nil }
        return validSerial(Array(p[start..<(start + serialLength)]))
    }

    static func serial(fromTXT txt: [String: String]) -> String? {
        txt[txtSerialKey].flatMap { validSerial(Array($0.utf8)) }
    }

    static let discoverControlOffset = 64
    static let discoverControlEnd = 97

    /// Open mode is read only from offset 64 bit 0, never from byte 7: some
    /// builds keep "token required" set while open.  The holder needs all 97 bytes.
    static func control(fromDiscoverPayload p: [UInt8]) -> WiFiControlAdvert? {
        let o = discoverControlOffset
        guard p.count > o else { return nil }
        guard p.count >= discoverControlEnd else { return WiFiControlAdvert(openMode: p[o] & 0x01 != 0, holder: nil) }
        let held = p[o] & 0x02 != 0
        let idEnd = o + 1 + WiFiWire.clientIDLength
        let holder = held ? WiFiHolder(clientID: Data(p[(o + 1)..<idEnd]),
                                       name: WiFiWire.holderName(Array(p[idEnd..<discoverControlEnd]))) : nil
        return WiFiControlAdvert(openMode: p[o] & 0x01 != 0, holder: holder)
    }

    private static func validSerial(_ bytes: [UInt8]) -> String? {
        guard bytes.count == serialLength,
              bytes.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension WiFiWire {
    /// A DISCOVER reply datagram from `host`.  nil unless it is a well-formed
    /// OK reply of framing version 1; a longer payload is tolerated.
    static func parseDiscoverReply(_ datagram: Data, host: String) -> WiFiAdvert? {
        guard case .reply(let r)? = decode(datagram), r.type == .discover, r.status == 0,
              r.payload.count >= discoverPayloadSize else { return nil }
        let p = [UInt8](r.payload)
        guard p[0] == version else { return nil }
        let mac = p[8..<14].map { String(format: "%02x", $0) }.joined(separator: ":")
        let nameBytes = p[16..<48].prefix { $0 != 0 }
        return WiFiAdvert(source: .discover,
                          serial: WiFiIdentityField.serial(fromDiscoverPayload: p),
                          mac: mac, host: host, port: le16(p, 14), platform: p[1],
                          firmware: FirmwareVersion(Int(p[2]), Int(p[3]), Int(p[4]), Int(p[5])),
                          vendorMajor: p[6], wireVersion: p[0],
                          name: nameBytes.isEmpty ? nil : String(decoding: nameBytes, as: UTF8.self),
                          tokenProvisioned: p[7] & 0x02 != 0, instance: nil,
                          control: WiFiIdentityField.control(fromDiscoverPayload: p))
    }

    /// A resolved `_dspi._udp` instance.  nil when its framing version is
    /// known and not 1.
    static func parseBonjour(instance: String, host: String, port: UInt16,
                             txt: [String: String]) -> WiFiAdvert? {
        let wire = txt["wire"].flatMap { UInt8($0) }
        if let wire, wire != version { return nil }
        let platform: UInt8? = {
            switch txt["plat"]?.lowercased() {
            case "rp2040": return 0
            case "rp2350": return 1
            default: return nil
            }
        }()
        return WiFiAdvert(source: .bonjour, serial: WiFiIdentityField.serial(fromTXT: txt),
                          mac: nil, host: host, port: port, platform: platform,
                          firmware: txt["fw"].flatMap { FirmwareVersion($0) },
                          vendorMajor: txt["vc"].flatMap { UInt8($0) }, wireVersion: wire,
                          name: nil, tokenProvisioned: nil, instance: instance, control: nil)
    }
}

fileprivate extension Data {
    mutating func appendLE(_ v: UInt16) {
        append(UInt8(truncatingIfNeeded: v))
        append(UInt8(truncatingIfNeeded: v >> 8))
    }

    mutating func appendLE32(_ v: UInt32) {
        appendLE(UInt16(truncatingIfNeeded: v))
        appendLE(UInt16(truncatingIfNeeded: v >> 16))
    }
}
