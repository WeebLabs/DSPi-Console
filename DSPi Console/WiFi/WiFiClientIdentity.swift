//
//  WiFiClientIdentity.swift
//  DSPi Console
//
//  Who this Console install is to a device's network controller rule: a
//  random 8-byte ID made once and the Mac's name.  Not a secret.  Rules:
//  firmware current_architecture.md "One network controller".
//

import Foundation
import SystemConfiguration

struct WiFiClientIdentity: Equatable {
    /// 8 random bytes, never all zero (zero is the firmware's anonymous client).
    var clientID: Data
    /// Shown to other controllers as "In use by <name>"; at most 24 UTF-8 bytes.
    var name: String

    static let defaultsKey = "wifiClientID"

    /// The stored ID, made on first use, and this Mac's current name.
    static func current(defaults: UserDefaults = .standard) -> WiFiClientIdentity {
        WiFiClientIdentity(clientID: storedID(defaults: defaults), name: macName())
    }

    static func storedID(defaults: UserDefaults = .standard) -> Data {
        if let hex = defaults.string(forKey: defaultsKey), let id = Data(hexString: hex),
           id.count == WiFiWire.clientIDLength, id.contains(where: { $0 != 0 }) {
            return id
        }
        var rng = SystemRandomNumberGenerator()
        var id = Data((0..<WiFiWire.clientIDLength).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
        if id.allSatisfy({ $0 == 0 }) { id[0] = 1 }
        defaults.set(id.map { String(format: "%02x", $0) }.joined(), forKey: defaultsKey)
        return id
    }

    /// The Computer Name from Sharing settings, cut on a character boundary.
    static func macName() -> String {
        let raw = (SCDynamicStoreCopyComputerName(nil, nil) as String?)
            ?? Host.current().localizedName ?? "Mac"
        return WiFiWire.truncatedName(raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                      maxBytes: WiFiWire.holderNameLength)
    }

    var helloPayloadTake: Data { WiFiWire.helloPayload(clientID: clientID, name: name, take: true) }
    var helloPayload: Data { WiFiWire.helloPayload(clientID: clientID, name: name, take: false) }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var out = Data()
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}
