//
//  WiFiInputs.swift
//  DSPi Console
//
//  Settings > Inputs > Wi-Fi Inputs as data: the Wi-Fi rows of RADIO.WL_SOURCES
//  against the protocols this Console knows.  Shape in Documentation/wifi_device_ux_shape.md.
//

import SwiftUI

struct WiFiInputs: Equatable {
    /// A Wi-Fi protocol this Console can name, in display order.
    struct WiFiProtocol: Equatable {
        var index: Int
        var name: String
        var detail: String
        var icon: String
        /// The status word while it can be reached from another input.
        var reachableWord: String
        /// Its INPUT_SOURCE_* number, when this Console knows one.
        var inputSource: Int?
    }

    static let catalogue: [WiFiProtocol] = [
        WiFiProtocol(index: WirelessSources.airplay, name: "AirPlay",
                 detail: "Play from a Mac, iPhone or iPad on this network.",
                 icon: "airplayaudio", reachableWord: "Advertised", inputSource: INPUT_SOURCE_AIRPLAY),
        WiFiProtocol(index: WirelessSources.vban, name: "VBAN",
                 detail: "Play from Voicemeeter and other VBAN senders.",
                 icon: "point.3.connected.trianglepath.dotted", reachableWord: "Listening", inputSource: INPUT_SOURCE_VBAN),
        WiFiProtocol(index: WirelessSources.opusRTP, name: "Opus over RTP",
                 detail: "Play Opus streams sent over RTP from a computer.",
                 icon: "waveform", reachableWord: "Listening", inputSource: nil),
    ]

    static func protocolFor(_ index: Int) -> WiFiProtocol {
        catalogue.first { $0.index == index }
            ?? WiFiProtocol(index: index, name: WirelessSources.name(index),
                        detail: "A network audio input this Console does not know yet.",
                        icon: "wifi", reachableWord: "Reachable", inputSource: nil)
    }

    enum Availability: Equatable {
        case available
        /// The device reports no row, or one that is not built.
        case notBuilt
        /// Built, but this platform cannot take it as an input.
        case notAnInput

        var note: String? {
            switch self {
            case .available: return nil
            case .notBuilt: return "Not in this firmware"
            case .notAnInput: return "Not available on this device"
            }
        }
    }

    struct Status: Equatable {
        enum Tone: Equatable { case good, pending, warning, quiet }
        var word: String
        var tone: Tone
        var detail: String?

        var color: Color {
            switch tone {
            case .good: return .green
            case .pending: return .yellow
            case .warning: return .orange
            case .quiet: return .secondary
            }
        }
    }

    struct Item: Equatable, Identifiable {
        var proto: WiFiProtocol
        var availability: Availability
        /// The settings the controls show: a write this Console has in flight, else the device's in effect.
        var settings: UInt8
        var caps: WirelessSources.Caps
        var live: WirelessSources.Live
        var writeQueued: Bool
        /// The input, or about to be: the firmware refuses turning it off.
        var inUse: Bool
        /// VBAN only: the stream name its auto switch takes, nil where the device has none to show.
        var streamName: String? = nil

        var id: Int { proto.index }
        var isAvailable: Bool { availability == .available }
        var enabled: Bool { settings & WirelessSources.Bit.enabled != 0 }
        var autoSwitch: Bool { settings & WirelessSources.Bit.autoSwitch != 0 }
        var hasAutoSwitch: Bool { isAvailable && caps.contains(.autoSwitch) }
        var locked: Bool { inUse && enabled }
        var canToggle: Bool { isAvailable && !locked }

        var writableBits: UInt8 {
            WirelessSources.Bit.enabled | (caps.contains(.autoSwitch) ? WirelessSources.Bit.autoSwitch : 0)
        }

        var lockMessage: String { WiFiInputs.inputHoldsMessage(proto.name) }

        /// The name field shows while VBAN is on, as Bluetooth's scan options show while it is.
        var showsStreamName: Bool { streamName != nil && isAvailable && enabled }

        /// Auto Switch is on for VBAN but no name is stored, so it never switches.
        var streamNameMissing: Bool { showsStreamName && hasAutoSwitch && autoSwitch && streamName?.isEmpty == true }

        /// Nil while off or unavailable.
        var status: Status? {
            guard isAvailable, enabled else { return nil }
            if live.contains(.sessionWaiting) {
                return Status(word: "Switching", tone: .pending, detail: "A stream is waiting for the input")
            }
            if inUse {
                let how = live.contains(.returnArmed) ? "Switched here automatically" : nil
                return live.contains(.playing) ? Status(word: "Playing", tone: .good, detail: how)
                    : Status(word: "Waiting", tone: .pending, detail: how ?? "No audio yet")
            }
            if live.contains(.reachable) { return Status(word: proto.reachableWord, tone: .good, detail: nil) }
            if autoSwitch { return Status(word: "Inactive", tone: .warning, detail: "Not reachable on the network now") }
            return Status(word: "Standby", tone: .quiet,
                          detail: "\(proto.reachableWord) only while it is the input")
        }
    }

    enum GroupAutoSwitch: Equatable { case on, off, mixed }

    var items: [Item]

    /// Catalogue entries first, then any Wi-Fi row the device reports that this Console cannot name.
    /// `vbanName` is the stream name to show, nil when the device reports none.
    init(sources: WirelessSources?, pending: [Int: UInt8] = [:], inputSource: Int? = nil, vbanName: String? = nil) {
        let rows = (sources?.rows ?? []).filter { $0.index != WirelessSources.bluetooth }
        let known = Set(Self.catalogue.map(\.index))
        let protocols = Self.catalogue + rows.map(\.index).filter { !known.contains($0) }.sorted().map(Self.protocolFor)
        items = protocols.map { proto in
            let row = rows.first { $0.index == proto.index }
            let availability: Availability = row?.isBuilt != true ? .notBuilt
                : row?.caps.contains(.input) != true ? .notAnInput : .available
            let settings = availability == .available ? (pending[proto.index] ?? row?.inEffect ?? 0) : 0
            let live = row?.live ?? []
            let selected = proto.inputSource != nil && proto.inputSource == inputSource
            return Item(proto: proto, availability: availability, settings: settings, caps: row?.caps ?? [],
                        live: live, writeQueued: row?.writeQueued == true,
                        inUse: availability == .available && (live.contains(.isInput) || selected),
                        streamName: proto.index == WirelessSources.vban && availability == .available ? vbanName : nil)
        }
    }

    /// The section shows only while some Wi-Fi protocol can be an input.
    var isShown: Bool { items.contains(where: \.isAvailable) }

    func item(_ index: Int) -> Item? { items.first { $0.id == index } }

    /// Every built protocol with an auto switch, off ones included, so one turned on later already agrees.
    var autoSwitchRows: [Item] { items.filter(\.hasAutoSwitch) }

    var groupAutoSwitch: GroupAutoSwitch? {
        let rows = autoSwitchRows
        guard !rows.isEmpty else { return nil }
        if rows.allSatisfy(\.autoSwitch) { return .on }
        return rows.contains(where: \.autoSwitch) ? .mixed : .off
    }

    /// The row SETs that turn one protocol on or off; none while it is locked or unavailable.
    func writes(enable index: Int, _ on: Bool) -> [(index: Int, settings: UInt8)] {
        guard let item = item(index), item.isAvailable, item.enabled != on, on || !item.locked else { return [] }
        let bits = item.settings & item.writableBits
        return [(index, on ? bits | WirelessSources.Bit.enabled : bits & ~WirelessSources.Bit.enabled)]
    }

    /// The row SETs that bring every auto switch row to `on`, skipping rows already there.
    func writes(autoSwitch on: Bool) -> [(index: Int, settings: UInt8)] {
        autoSwitchRows.filter { $0.autoSwitch != on }.map { item in
            let bits = item.settings & item.writableBits
            return (item.id, on ? bits | WirelessSources.Bit.autoSwitch : bits & ~WirelessSources.Bit.autoSwitch)
        }
    }

    static func inputHoldsMessage(_ name: String) -> String {
        "\(name) is the input source. Choose another source before turning \(name) off."
    }

    static let autoSwitchCaption = "When on, a sender that starts playing takes the input until it stops. When off, a protocol is reachable only while it is the input."
    static let mixedCaption = "Set differently for each protocol. Changing it sets them all."

    static let streamNameLabel = "Stream name"
    static let streamNameNote = "Auto Switch takes the input only for a stream with this name. Once VBAN is the input, any stream plays."
    static let streamNameMissingNote = "Auto Switch is on, but with no stream name it never switches to VBAN."

    /// The protocols the auto switch reaches, as a sentence: "Applies to AirPlay and VBAN."
    var autoSwitchScope: String? {
        let names = autoSwitchRows.map(\.proto.name)
        guard let last = names.last else { return nil }
        let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return "Applies to \(list)."
    }

    /// Which rows disagree, so a mixed switch says what it would change: "On for AirPlay, off for VBAN."
    var autoSwitchMixedDetail: String? {
        guard groupAutoSwitch == .mixed else { return nil }
        let on = autoSwitchRows.filter(\.autoSwitch).map(\.proto.name).joined(separator: ", ")
        let off = autoSwitchRows.filter { !$0.autoSwitch }.map(\.proto.name).joined(separator: ", ")
        return "On for \(on), off for \(off). Changing it sets them all."
    }
}

struct WiFiInputsRefusal: Equatable {
    var index: Int
    var message: String
}

/// Row writes this Console has sent but not yet seen in a read, so a read that
/// was already in flight cannot flip a switch back.
struct WiFiInputsPending: Equatable {
    struct Entry: Equatable {
        var settings: UInt8
        var seq: UInt64
    }

    private(set) var entries: [Int: Entry] = [:]
    /// Bumped per write.  A read queued after write n reports n's result.
    private(set) var seq: UInt64 = 0

    var settings: [Int: UInt8] { entries.mapValues(\.settings) }

    mutating func begin(_ index: Int, settings: UInt8) -> UInt64 {
        seq += 1
        entries[index] = Entry(settings: settings, seq: seq)
        return seq
    }

    /// A refused write shows the device's value again, unless a later write replaced it.
    mutating func failed(_ index: Int, seq: UInt64) {
        if entries[index]?.seq == seq { entries[index] = nil }
    }

    /// A read queued after `seq` was taken has seen every write up to it.
    mutating func reconcile(readAfter seq: UInt64) {
        entries = entries.filter { $0.value.seq > seq }
    }

    mutating func clear() { entries = [:] }
}
