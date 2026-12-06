//
//  WiFiTokenStore.swift
//  DSPi Console
//
//  The 8-byte Wi-Fi control token of each adopted device, in the keychain,
//  keyed by the device's USB serial (DSPi-Link spec 9.1.2, "The token").
//  The token never appears in a log, a description or UserDefaults.
//

import Foundation
import Security

final class WiFiTokenStore {
    static let defaultService = "com.weeblabs.dspi-console.wifi-token"

    private let service: String

    /// Tests pass their own `service` so they never touch real tokens.
    init(service: String = WiFiTokenStore.defaultService) {
        self.service = service
    }

    /// A new token from the system's cryptographic random source.  All zero
    /// means "remove the token" to the firmware, so it is never returned.
    func makeToken() -> Data {
        var bytes = [UInt8](repeating: 0, count: WiFiWire.tokenLength)
        repeat {
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            precondition(status == errSecSuccess, "no system random source")
        } while bytes.allSatisfy { $0 == 0 }
        return Data(bytes)
    }

    /// Store or replace the token for `serial`.  False when the keychain refused it.
    @discardableResult
    func store(_ token: Data, forSerial serial: String) -> Bool {
        guard token.count == WiFiWire.tokenLength else { return false }
        let query = baseQuery(serial)
        let update: [String: Any] = [kSecValueData as String: token]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = token
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    /// Nothing but the Wi-Fi link may call this.
    func token(forSerial serial: String) -> Data? {
        var query = baseQuery(serial)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, data.count == WiFiWire.tokenLength else { return nil }
        return data
    }

    func hasToken(forSerial serial: String) -> Bool {
        var query = baseQuery(serial)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    func removeToken(forSerial serial: String) {
        SecItemDelete(baseQuery(serial) as CFDictionary)
    }

    /// What the keychain holds for `serial` now, opaque, so adoption can put
    /// it back after a failed device write without reading the token itself.
    func saveState(forSerial serial: String) -> SavedState {
        SavedState(serial: serial, token: token(forSerial: serial))
    }

    func restore(_ saved: SavedState) {
        if let token = saved.token {
            store(token, forSerial: saved.serial)
        } else {
            removeToken(forSerial: saved.serial)
        }
    }

    struct SavedState: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        fileprivate let serial: String
        fileprivate let token: Data?
        var description: String { "WiFiTokenStore.SavedState(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: []) }
    }

    private func baseQuery(_ serial: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: serial]
    }
}
