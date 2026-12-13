//
//  BLECarrier.swift
//  DSPi Console
//
//  Carries UDPControlLink's datagrams over one BLE connection: each message is
//  split into fragments on the command characteristic and joined back from the
//  reply notifications.  The engine above keeps one request in flight, resends
//  after 1 s and says HELLO on every new connection.  Spec: ble_control_spec.md 9-10.
//

import Foundation
import os

final class BLECarrier: ControlCarrier {
    let peripheralID: UUID
    private let central: BLECentral
    private let connectTimeout: TimeInterval
    private var queue: DispatchQueue?
    private var events: ControlCarrierEvents?
    private var connection: BLEConnection?
    /// Bumps per connect, so a late event from a closed connection is ignored.
    private var attempt = 0
    private var ready = false
    private var reassembler = BLEReassembler()

    /// Messages over the size cap, which the device would drop unanswered.
    private(set) var oversizeDropped = 0

    init(peripheralID: UUID, central: BLECentral, connectTimeout: TimeInterval = BLETuning.connectTimeout) {
        self.peripheralID = peripheralID
        self.central = central
        self.connectTimeout = connectTimeout
    }

    deinit { connection?.cancel() }

    func open(on queue: DispatchQueue, events: ControlCarrierEvents) {
        self.queue = queue
        self.events = events
        attempt += 1
        let mine = attempt
        ready = false
        reassembler.reset()
        let hop: (@escaping () -> Void) -> Void = { [weak self] body in
            queue.async { guard let self, self.attempt == mine else { return }; body() }
        }
        connection = central.connect(peripheralID, timeout: connectTimeout, events: BLEConnectionEvents(
            ready: { hop { [weak self] in self?.becameReady() } },
            notified: { data in hop { [weak self] in self?.notified(data) } },
            closed: { hop { [weak self] in self?.closed() } }))
        // Bluetooth off, or a peripheral the Mac no longer knows: gone at once.
        if connection == nil { queue.async { [weak self] in if self?.attempt == mine { self?.closed() } } }
    }

    private func becameReady() {
        ready = true
        events?.opened()
    }

    private func notified(_ fragment: Data) {
        let before = reassembler.discarded
        if let message = reassembler.feed(fragment) { events?.received(message) }
        if reassembler.discarded != before {
            bleLog.notice("ble \(self.peripheralID.uuidString.prefix(8), privacy: .public): reply fragments did not join up, message dropped")
        }
    }

    private func closed() {
        connection = nil
        ready = false
        attempt += 1
        events?.lost()
    }

    func send(_ message: Data) {
        guard ready, let connection else { return }
        guard message.count <= BLEControl.maxMessage else {
            oversizeDropped += 1
            bleLog.error("ble \(self.peripheralID.uuidString.prefix(8), privacy: .public): \(message.count) B message over the BLE cap, not sent")
            return
        }
        connection.write(BLEFraming.fragments(of: message, dataPerFragment: connection.fragmentData),
                         confirmLast: false, written: nil)
    }

    /// BYE's last fragment is written with a response, so the disconnect after
    /// it cannot overtake it; the device answers that write once it took it in.
    func sendFinal(_ message: Data, then done: @escaping () -> Void) {
        guard ready, let connection, message.count <= BLEControl.maxMessage else { close(); done(); return }
        attempt += 1
        ready = false
        self.connection = nil
        let once = BLEOnce()
        let finish = { [weak connection] in
            guard once.claim() else { return }
            connection?.cancel()
            done()
        }
        connection.write(BLEFraming.fragments(of: message, dataPerFragment: connection.fragmentData),
                         confirmLast: true, written: finish)
        queue?.asyncAfter(deadline: .now() + BLETuning.byeWait, execute: finish)
    }

    func close() {
        attempt += 1
        ready = false
        connection?.cancel()
        connection = nil
    }
}

/// Lets exactly one of several racing callbacks through.
final class BLEOnce {
    private var done = false
    private let lock = NSLock()
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
