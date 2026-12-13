//
//  BLECentral.swift
//  DSPi Console
//
//  CoreBluetooth behind two small protocols, so the BLE control path and its
//  tests run without a radio.  The real central is made only when first
//  needed, since making it is what asks macOS for Bluetooth permission.
//  Connection steps follow ble_control_spec.md section 17.
//

import Foundation
import CoreBluetooth
import os

/// The Mac's Bluetooth as Console can use it.
/// The BLE control path's log, for diagnosing a failed connect from a user report.
let bleLog = Logger(subsystem: "WeebLabs.DSPi-Console", category: "ble")

enum BLERadioState: Equatable {
    /// Not asked yet, or CoreBluetooth has not said.
    case unknown
    case resetting
    /// This Mac has no Bluetooth LE radio.
    case unsupported
    /// The person declined, or a policy blocks it, in Privacy & Security.
    case unauthorized
    case poweredOff
    case poweredOn

    init(_ state: CBManagerState) {
        switch state {
        case .poweredOn: self = .poweredOn
        case .poweredOff: self = .poweredOff
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .unsupported
        case .resetting: self = .resetting
        default: self = .unknown
        }
    }

    /// The permission alone, readable without making a central (and so without asking).
    static var authorizationDenied: Bool {
        switch CBManager.authorization {
        case .denied, .restricted: return true
        default: return false
        }
    }
}

/// One advertiser of the DSPi control service.
struct BLESighting: Equatable {
    /// CoreBluetooth's per-Mac identifier; macOS hides the address.
    var id: UUID
    /// The unit name from the scan response, when one was heard.
    var name: String?
    var rssi: Int
    var seenAt: Date
}

/// What one connection reports, on the central's queue.
struct BLEConnectionEvents {
    /// Services found and reply notifications confirmed on: requests may go out.
    var ready: () -> Void
    /// One reply-characteristic notification value (one fragment).
    var notified: (Data) -> Void
    /// Disconnected, failed to connect, or timed out connecting.  Sent once.
    var closed: () -> Void
}

/// One connection to a DSPi's control service.
protocol BLEConnection: AnyObject {
    var peripheralID: UUID { get }
    /// Data bytes a fragment may carry (the write limit less the header).  Valid once ready.
    var fragmentData: Int { get }
    /// Queue fragments, written in order without response.  A full transmit
    /// queue waits, never drops.  `confirmLast` writes the last one with a
    /// response and runs `written` once the device acknowledged it (or the link closed).
    func write(_ fragments: [Data], confirmLast: Bool, written: (() -> Void)?)
    /// Disconnect.  `closed` follows.
    func cancel()
}

/// The Mac's Bluetooth LE central, as Console uses it.
protocol BLECentral: AnyObject {
    var state: BLERadioState { get }
    /// Radio state changes and sightings, on the central's queue.
    var onStateChange: ((BLERadioState) -> Void)? { get set }
    var onSighting: ((BLESighting) -> Void)? { get set }
    /// Scan for the control service.  Ignored until powered on.
    func startScan()
    func stopScan()
    /// Connect to a peripheral seen or remembered by `id`.  nil when the Mac
    /// does not know it or Bluetooth is not on.  Never pairs or bonds.
    func connect(_ id: UUID, timeout: TimeInterval, events: BLEConnectionEvents) -> BLEConnection?
}

// MARK: - CoreBluetooth

/// The real central.  Everything runs on one private serial queue.
final class CoreBluetoothCentral: NSObject, BLECentral, CBCentralManagerDelegate {
    private let queue = DispatchQueue(label: "dspi.ble.central")
    private var manager: CBCentralManager!
    private var stateValue: BLERadioState = .unknown
    private let lock = NSLock()
    private var wantsScan = false
    private var connections: [UUID: CoreBluetoothConnection] = [:]

    var onStateChange: ((BLERadioState) -> Void)?
    var onSighting: ((BLESighting) -> Void)?

    override init() {
        super.init()
        // No power alert: a Mac with Bluetooth off simply goes on without it.
        manager = CBCentralManager(delegate: self, queue: queue,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    var state: BLERadioState { lock.lock(); defer { lock.unlock() }; return stateValue }

    func startScan() {
        queue.async { [self] in
            wantsScan = true
            scanIfWanted()
        }
    }

    func stopScan() {
        queue.async { [self] in
            wantsScan = false
            if manager.state == .poweredOn { manager.stopScan() }
        }
    }

    private func scanIfWanted() {
        guard wantsScan, manager.state == .poweredOn else { return }
        // Duplicates on: each advertisement refreshes how recently a unit was seen.
        manager.scanForPeripherals(withServices: [BLEControl.serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func connect(_ id: UUID, timeout: TimeInterval, events: BLEConnectionEvents) -> BLEConnection? {
        queue.sync {
            guard manager.state == .poweredOn else {
                log.notice("ble \(id.short, privacy: .public): no connect, Bluetooth is \(String(describing: self.stateValue), privacy: .public)")
                return nil
            }
            guard let peripheral = manager.retrievePeripherals(withIdentifiers: [id]).first else {
                log.notice("ble \(id.short, privacy: .public): no connect, this Mac does not know the peripheral")
                return nil
            }
            log.info("ble \(id.short, privacy: .public): connecting")
            connections[id]?.close(cancel: true)
            let c = CoreBluetoothConnection(peripheral: peripheral, manager: manager, queue: queue, events: events)
            connections[id] = c
            c.start(timeout: timeout) { [weak self, weak c] in
                guard let self, let c, self.connections[id] === c else { return }
                self.connections[id] = nil
            }
            return c
        }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let s = BLERadioState(central.state)
        lock.lock(); stateValue = s; lock.unlock()
        log.notice("ble radio \(String(describing: s), privacy: .public)")
        if central.state == .poweredOn {
            scanIfWanted()
        } else {
            for c in connections.values { c.close(cancel: false) }
            connections.removeAll()
        }
        onStateChange?(s)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // The advertised name, not CBPeripheral.name, which may be a stale GAP name.
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        onSighting?(BLESighting(id: peripheral.identifier, name: name, rssi: RSSI.intValue, seenAt: Date()))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connections[peripheral.identifier]?.didConnect()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log.notice("ble \(peripheral.identifier.short, privacy: .public): connect failed: \(error.text, privacy: .public)")
        connections.removeValue(forKey: peripheral.identifier)?.close(cancel: false)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        log.notice("ble \(peripheral.identifier.short, privacy: .public): disconnected: \(error.text, privacy: .public)")
        connections.removeValue(forKey: peripheral.identifier)?.close(cancel: false)
    }
}

/// One peripheral's connection: discovery, subscription and the write queue.
private final class CoreBluetoothConnection: NSObject, BLEConnection, CBPeripheralDelegate {
    let peripheral: CBPeripheral
    private weak var manager: CBCentralManager?
    private let queue: DispatchQueue
    private let events: BLEConnectionEvents
    private var command: CBCharacteristic?
    private var closed = false
    private var isReady = false
    private var timer: DispatchWorkItem?
    private var onClose: (() -> Void)?
    private struct Pending { var value: Data; var withResponse: Bool; var written: (() -> Void)? }
    private var pending: [Pending] = []
    /// A write with response is out; nothing more goes until it is acknowledged.
    private var awaitingResponse: (() -> Void)??
    private let sizeLock = NSLock()
    private var fragmentDataValue = BLEControl.minFragmentData
    /// What the connection was doing, for the timeout log line.
    private var stage = "connecting"

    init(peripheral: CBPeripheral, manager: CBCentralManager, queue: DispatchQueue, events: BLEConnectionEvents) {
        self.peripheral = peripheral
        self.manager = manager
        self.queue = queue
        self.events = events
        super.init()
        peripheral.delegate = self
    }

    var peripheralID: UUID { peripheral.identifier }
    var fragmentData: Int { sizeLock.lock(); defer { sizeLock.unlock() }; return fragmentDataValue }

    func start(timeout: TimeInterval, onClose: @escaping () -> Void) {
        self.onClose = onClose
        let t = DispatchWorkItem { [weak self] in
            guard let self, !self.isReady else { return }
            log.notice("ble \(self.peripheralID.short, privacy: .public): not ready after \(timeout, privacy: .public) s (\(self.stage, privacy: .public))")
            self.close(cancel: true)
        }
        timer = t
        queue.asyncAfter(deadline: .now() + timeout, execute: t)
        manager?.connect(peripheral, options: nil)
    }

    func didConnect() {
        stage = "discovering services"
        // Discover by UUID on every connection: the device never says its database changed.
        peripheral.discoverServices([BLEControl.serviceUUID])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == BLEControl.serviceUUID }) else {
            log.notice("ble \(self.peripheralID.short, privacy: .public): control service not found: \(error.text, privacy: .public)")
            return close(cancel: true)
        }
        stage = "discovering characteristics"
        peripheral.discoverCharacteristics([BLEControl.commandUUID, BLEControl.replyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        guard let cmd = chars.first(where: { $0.uuid == BLEControl.commandUUID }),
              let reply = chars.first(where: { $0.uuid == BLEControl.replyUUID }) else {
            log.notice("ble \(self.peripheralID.short, privacy: .public): control characteristics not found: \(error.text, privacy: .public)")
            return close(cancel: true)
        }
        command = cmd
        stage = "subscribing"
        // Writes 01 00 to the reply CCCD; requests wait for the confirmation below.
        peripheral.setNotifyValue(true, for: reply)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == BLEControl.replyUUID else { return }
        guard error == nil, characteristic.isNotifying else {
            log.notice("ble \(self.peripheralID.short, privacy: .public): reply subscription failed: \(error.text, privacy: .public)")
            return close(cancel: true)
        }
        guard !isReady else { return }
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        sizeLock.lock(); fragmentDataValue = max(1, limit - 1); sizeLock.unlock()
        log.info("ble \(self.peripheralID.short, privacy: .public): ready, \(limit) B writes")
        isReady = true
        timer?.cancel()
        events.ready()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == BLEControl.replyUUID, let value = characteristic.value else { return }
        events.notified(value)
    }

    func write(_ fragments: [Data], confirmLast: Bool, written: (() -> Void)?) {
        queue.async { [self] in
            guard !closed else { written?(); return }
            for (i, f) in fragments.enumerated() {
                let last = i == fragments.count - 1
                pending.append(Pending(value: f, withResponse: last && confirmLast, written: last ? written : nil))
            }
            drain()
        }
    }

    private func drain() {
        guard let command, isReady, !closed, awaitingResponse == nil else { return }
        while let next = pending.first {
            if next.withResponse {
                pending.removeFirst()
                awaitingResponse = .some(next.written)
                peripheral.writeValue(next.value, for: command, type: .withResponse)
                return
            }
            // A full queue is never written into: CoreBluetooth would drop the fragment.
            guard peripheral.canSendWriteWithoutResponse else { return }
            pending.removeFirst()
            peripheral.writeValue(next.value, for: command, type: .withoutResponse)
            next.written?()
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { drain() }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log.notice("ble \(self.peripheralID.short, privacy: .public): confirmed write failed: \(error.localizedDescription, privacy: .public)")
        }
        guard let done = awaitingResponse else { return }
        awaitingResponse = nil
        done?()
        drain()
    }

    func cancel() {
        queue.async { [self] in close(cancel: true) }
    }

    /// Once: report closed, answer waiting writers, and drop the link if asked.
    func close(cancel: Bool) {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        if cancel, let manager { manager.cancelPeripheralConnection(peripheral) }
        let waiting = pending.compactMap { $0.written } + (awaitingResponse.flatMap { $0 }.map { [$0] } ?? [])
        pending.removeAll()
        awaitingResponse = nil
        waiting.forEach { $0() }
        onClose?()
        onClose = nil
        events.closed()
    }
}

private let log = bleLog

private extension UUID {
    /// Enough of CoreBluetooth's per-Mac identifier to tell units apart in a log.
    var short: String { String(uuidString.prefix(8)) }
}

private extension Optional where Wrapped == Error {
    var text: String { self?.localizedDescription ?? "no error given" }
}
