//
//  BLEFraming.swift
//  DSPi Console
//
//  The BLE control service's GATT identity, its limits and its fragment
//  framing.  Each message is byte for byte a UDP control datagram; every
//  write and notification is one fragment with a one-byte header.  Wire
//  contract: firmware Documentation/Features/ble_control_spec.md, section 9.
//

import Foundation
import CoreBluetooth

enum BLEControl {
    static let serviceUUID = CBUUID(string: "dcdd934e-90a2-4b1b-acfe-65cb2a3eb724")
    static let commandUUID = CBUUID(string: "dcdd934f-90a2-4b1b-acfe-65cb2a3eb724")
    static let replyUUID = CBUUID(string: "dcdd9350-90a2-4b1b-acfe-65cb2a3eb724")

    /// Largest message either way: the device builds every message in one 276-byte buffer.
    static let maxMessage = 276
    /// Largest GET reply payload (276 less the 8-byte reply header).
    static let maxGetReply = 268
    /// STORE.ALL_PARAMS chunk both ways: the largest SET payload a message holds.
    static let chunkSize = 256
    /// Data bytes per fragment at the minimum ATT MTU (23 less 3, less the header).
    static let minFragmentData = 19

    /// RADIO.CTRL_CONFIG enable bit, and its GET flag for "BLE control running".
    static let ctrlConfigBit: UInt8 = 0x02
    static let ctrlLiveFlag: UInt8 = 0x10
}

/// Splitting a message into fragments, and joining the device's back up.
enum BLEFraming {
    static let first: UInt8 = 0x80
    static let last: UInt8 = 0x40
    static let indexMask: UInt8 = 0x3F

    /// Fragments of `message`, each a header byte then at most `dataPerFragment`
    /// bytes (CoreBluetooth: `maximumWriteValueLength(for: .withoutResponse) - 1`).
    /// An empty message still makes one fragment, so the device sees first and last.
    static func fragments(of message: Data, dataPerFragment: Int) -> [Data] {
        let size = max(1, dataPerFragment)
        let bytes = [UInt8](message)
        let count = max(1, (bytes.count + size - 1) / size)
        return (0..<count).map { i in
            var header = UInt8(i & Int(indexMask))
            if i == 0 { header |= first }
            if i == count - 1 { header |= last }
            let lo = i * size, hi = min(bytes.count, lo + size)
            return Data([header] + bytes[lo..<hi])
        }
    }
}

/// Joins reply-characteristic fragments into messages (spec 9.5).  A first
/// fragment discards anything partial; a gap, or data with no first fragment,
/// discards the message.  Nothing times out: the next first fragment is the signal.
struct BLEReassembler {
    private var buffer: Data?
    private var nextIndex: UInt8 = 0
    /// Messages discarded for a gap, a missing first fragment or excess length.
    private(set) var discarded = 0

    /// Feed one notification value; returns a message when this completed one.
    mutating func feed(_ fragment: Data) -> Data? {
        guard let header = fragment.first else { return nil }
        let index = header & BLEFraming.indexMask
        if header & BLEFraming.first != 0 {
            if buffer != nil { discarded += 1 }
            buffer = Data()
            nextIndex = 0
        }
        guard var b = buffer else { discarded += 1; return nil }
        guard index == nextIndex else {
            buffer = nil
            discarded += 1
            return nil
        }
        b.append(fragment.dropFirst())
        guard b.count <= BLEControl.maxMessage else {
            buffer = nil
            discarded += 1
            return nil
        }
        nextIndex = (nextIndex &+ 1) & BLEFraming.indexMask
        if header & BLEFraming.last != 0 {
            buffer = nil
            return b
        }
        buffer = b
        return nil
    }

    mutating func reset() { buffer = nil; nextIndex = 0 }
}
