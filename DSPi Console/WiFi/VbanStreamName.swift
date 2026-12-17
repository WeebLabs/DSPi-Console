//
//  VbanStreamName.swift
//  DSPi Console
//
//  RADIO.VBAN_NAME: the one stream name VBAN's auto switch takes.  Layout in
//  the firmware's pages/radio.def; behaviour in wireless_sources_spec.md section 10.
//

import Foundation

struct VbanStreamName: Equatable {
    static let replyLength: UInt16 = 34
    /// VBAN's stream name field.
    static let maxLength = 16

    /// The queued name while a write waits, else the stored one: what the field shows.
    var inEffect: String
    var stored: String
    var writeQueued: Bool

    init(inEffect: String, stored: String? = nil, writeQueued: Bool = false) {
        self.inEffect = inEffect
        self.stored = stored ?? inEffect
        self.writeQueued = writeQueued
    }

    /// u8 flags (1 write queued), u8 0, char[16] in effect, char[16] stored.  Nil on a short reply.
    init?(reply: Data) {
        let b = [UInt8](reply)
        guard b.count >= Int(Self.replyLength) else { return nil }
        writeQueued = b[0] & 0x01 != 0
        inEffect = Self.decode(b[2..<18])
        stored = Self.decode(b[18..<34])
    }

    /// Up to the first NUL.  A byte the field could not hold reads as "?" so the name still shows.
    static func decode<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        String(bytes.prefix { $0 != 0 }.map { (32..<127).contains($0) ? Character(UnicodeScalar($0)) : "?" })
    }

    /// What the field accepts: printable ASCII, at most 16 characters.
    static func sanitize(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.lazy.filter { (32..<127).contains($0.value) }.prefix(maxLength))
        return String(scalars)
    }

    /// The SET payload: the name's bytes, or one NUL for no name (the SET takes 1 to 16 bytes).
    static func setPayload(_ name: String) -> Data {
        let clean = sanitize(name)
        return clean.isEmpty ? Data([0]) : Data(clean.utf8)
    }
}

/// A name this Console wrote and a read has not shown yet, as WiFiInputsPending for the rows.
struct VbanNamePending: Equatable {
    private(set) var name: String?
    private(set) var seq: UInt64 = 0
    private var nameSeq: UInt64 = 0

    mutating func begin(_ name: String) -> UInt64 {
        seq += 1
        self.name = name
        nameSeq = seq
        return seq
    }

    mutating func failed(seq: UInt64) {
        if nameSeq == seq { name = nil }
    }

    mutating func reconcile(readAfter seq: UInt64) {
        if nameSeq <= seq { name = nil }
    }

    mutating func clear() { name = nil }
}
