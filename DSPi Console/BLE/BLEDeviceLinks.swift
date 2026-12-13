//
//  BLEDeviceLinks.swift
//  DSPi Console
//
//  Builds the BLE flavour of the shared device link: the same UDP control
//  engine and WiFiDeviceLink, with a BLE carrier and BLE timings, so HELLO,
//  the holder rules, the token, telemetry and chunking are not forked.
//

import Foundation

enum BLEDeviceLinks {
    static func make(serial: String, peripheral: UUID, central: BLECentral, token: Data,
                     identity: WiFiClientIdentity?) -> WiFiDeviceLink {
        let engine = UDPControlLink(carrier: BLECarrier(peripheralID: peripheral, central: central),
                                    token: token, identity: identity, tuning: .bluetooth)
        return WiFiDeviceLink(serial: serial, engine: engine, link: .ble)
    }

    /// The identity of an advertiser from DISCOVER, which needs no token and
    /// never claims control.  Connects, asks once (with resends), disconnects.
    static func discoverIdentifier(central: BLECentral) -> BLELinkCoordinator.Identifier {
        return { peripheral, done in
            let engine = UDPControlLink(carrier: BLECarrier(peripheralID: peripheral, central: central),
                                        token: Data(count: WiFiWire.tokenLength), identity: nil,
                                        tuning: .bluetooth)
            let once = BLEOnce()
            let finish: (BLELinkCoordinator.BLEIdentity?) -> Void = { identity in
                guard once.claim() else { return }
                engine.stop()
                done(identity)
            }
            engine.start()
            engine.send(.discover) { result in
                guard case .success(let r) = result, r.status == 0 else { return finish(nil) }
                finish(parseDiscover([UInt8](r.payload)))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + BLETuning.connectWindow) { finish(nil) }
        }
    }

    /// The DISCOVER payload as BLE carries it: the same 97 bytes as over UDP.
    static func parseDiscover(_ p: [UInt8]) -> BLELinkCoordinator.BLEIdentity? {
        guard p.count >= WiFiWire.discoverPayloadSize, p[0] == WiFiWire.version,
              let serial = WiFiIdentityField.serial(fromDiscoverPayload: p) else { return nil }
        let nameBytes = p[16..<48].prefix { $0 != 0 }
        let name = nameBytes.isEmpty ? nil : String(decoding: nameBytes, as: UTF8.self)
        let open = WiFiIdentityField.control(fromDiscoverPayload: p)?.openMode ?? false
        return BLELinkCoordinator.BLEIdentity(serial: serial, name: name, openMode: open)
    }
}
