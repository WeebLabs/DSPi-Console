//
//  ControlCarrier.swift
//  DSPi Console
//
//  What carries the UDP control protocol's datagrams for UDPControlLink: a
//  UDP socket, or the BLE control service (BLE/BLECarrier.swift), which moves
//  byte-identical messages.  The engine owns framing, seqs, HELLO and resends.
//

import Foundation
import Network

/// Events a carrier reports, always on the engine's queue.
struct ControlCarrierEvents {
    /// A new path to the device: a fresh socket or a new BLE connection.  The
    /// device may not count this Mac as holder on it, so a HELLO is due.
    var opened: () -> Void
    /// One whole message from the device.
    var received: (Data) -> Void
    /// The path is gone and will not come back by itself (a BLE disconnect).
    var lost: () -> Void
}

protocol ControlCarrier: AnyObject {
    /// Start carrying.  Called on `queue`, which every event is delivered on.
    func open(on queue: DispatchQueue, events: ControlCarrierEvents)
    /// One message, best effort.  The engine resends on its own schedule.
    func send(_ message: Data)
    /// The last message (BYE), then close.  `done` runs once it has left or was dropped.
    func sendFinal(_ message: Data, then done: @escaping () -> Void)
    /// Close without a last message.
    func close()
}

/// The UDP socket to one device.  A failed socket is replaced after a short
/// pause; each replacement has a new source port, so it reports `opened` again.
final class UDPCarrier: ControlCarrier {
    let host: String
    let port: UInt16
    private var queue: DispatchQueue?
    private var events: ControlCarrierEvents?
    private var connection: NWConnection?
    private var running = false

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    deinit { connection?.cancel() }

    func open(on queue: DispatchQueue, events: ControlCarrierEvents) {
        self.queue = queue
        self.events = events
        running = true
        openConnection()
    }

    func send(_ message: Data) {
        connection?.send(content: message, completion: .idempotent)
    }

    func sendFinal(_ message: Data, then done: @escaping () -> Void) {
        running = false
        guard let c = connection else { done(); return }
        connection = nil
        c.send(content: message, completion: .contentProcessed { _ in c.cancel(); done() })
        queue?.asyncAfter(deadline: .now() + 0.5) { c.cancel() }
    }

    func close() {
        running = false
        connection?.cancel()
        connection = nil
    }

    private func openConnection() {
        guard let queue, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            if case .failed = state { self.connectionFailed(c) }
        }
        c.start(queue: queue)
        receive(on: c)
        events?.opened()
    }

    private func connectionFailed(_ c: NWConnection) {
        guard running, connection === c else { return }
        c.cancel()
        connection = nil
        queue?.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.running, self.connection == nil else { return }
            self.openConnection()
        }
    }

    private func receive(on c: NWConnection) {
        c.receiveMessage { [weak self, weak c] data, _, _, error in
            guard let self, let c, self.connection === c else { return }
            if let data, !data.isEmpty { self.events?.received(data) }
            if error != nil {
                // ICMP unreachable and the like: wait a little rather than spin.
                self.queue?.asyncAfter(deadline: .now() + 0.05) { self.receive(on: c) }
            } else {
                self.receive(on: c)
            }
        }
    }
}
