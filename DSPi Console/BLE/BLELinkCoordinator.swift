//
//  BLELinkCoordinator.swift
//  DSPi Console
//
//  One BLE path per unit this Mac may control over Bluetooth, and the list of
//  units in range.  Makes the central only when activated, scans in rounds and
//  identifies each new advertiser once by DISCOVER.  Never starts a path: the
//  hub does.  Main thread only.  Rules: ble_control_spec.md 3.5 and 11.
//

import Foundation
import Combine
import os

final class BLELinkCoordinator {
    typealias PathFactory = (_ serial: String, _ peripheral: UUID, _ token: Data) -> WiFiDevicePath
    typealias Identifier = (_ peripheral: UUID, _ done: @escaping (BLEIdentity?) -> Void) -> Void

    /// What DISCOVER over BLE says about an advertiser.
    struct BLEIdentity: Equatable {
        var serial: String
        var name: String?
        var openMode: Bool
    }

    private let records: BLEDeviceRecords
    private let hasToken: (String) -> Bool
    private let token: (String) -> Data?
    private let makeCentral: () -> BLECentral
    private let makePath: PathFactory
    private var identifier: Identifier?
    private let now: () -> Date

    private(set) var central: BLECentral?
    private var active = false

    private struct Entry {
        let path: WiFiDevicePath
        let peripheral: UUID
        let open: Bool
        let watch: AnyCancellable
    }
    private var entries: [String: Entry] = [:]
    private var sightings: [UUID: BLESighting] = [:]
    private var identifying: UUID?
    private var identifyFailedAt: [UUID: Date] = [:]
    private var scanTimer: Timer?
    private var scanning = false

    private let radioSubject = CurrentValueSubject<BLERadioState, Never>(.unknown)
    private let reachableSubject = CurrentValueSubject<[WiFiReachableDevice], Never>([])
    private let removedSubject = PassthroughSubject<String, Never>()
    private var tokenWatch: AnyCancellable?
    private let sightedSubject = PassthroughSubject<Set<String>, Never>()

    init(records: BLEDeviceRecords, hasToken: @escaping (String) -> Bool, token: @escaping (String) -> Data?,
         makeCentral: @escaping () -> BLECentral, makePath: @escaping PathFactory,
         identifier: Identifier? = nil, now: @escaping () -> Date = Date.init) {
        self.records = records
        self.hasToken = hasToken
        self.token = token
        self.makeCentral = makeCentral
        self.makePath = makePath
        self.identifier = identifier
        self.now = now
        tokenWatch = NotificationCenter.default.publisher(for: .wifiTokenChanged)
            .compactMap { $0.object as? String }
            .sink { [weak self] in self?.tokenChanged(serial: $0) }
    }

    /// Production wiring: real CoreBluetooth, the Wi-Fi token store and this install's identity.
    convenience init(records: BLEDeviceRecords = BLEDeviceRecords(), tokens: WiFiTokenStore,
                     identity: WiFiClientIdentity = .current()) {
        var centralRef: () -> BLECentral? = { nil }
        self.init(records: records,
                  hasToken: { tokens.hasToken(forSerial: $0) },
                  token: { tokens.token(forSerial: $0) },
                  makeCentral: { CoreBluetoothCentral() },
                  makePath: { serial, peripheral, token in
                      guard let central = centralRef() else { preconditionFailure("BLE path before the central") }
                      return BLEDeviceLinks.make(serial: serial, peripheral: peripheral, central: central,
                                                 token: token, identity: identity)
                  })
        centralRef = { [weak self] in self?.central }
    }

    // MARK: Published state

    /// The Mac's Bluetooth: `.unknown` until the central exists.
    var radioState: BLERadioState { radioSubject.value }
    var radioStatePublisher: AnyPublisher<BLERadioState, Never> { radioSubject.eraseToAnyPublisher() }
    var isActive: Bool { active }
    /// Units reachable over BLE now: seen advertising recently, or connected.
    var reachable: [WiFiReachableDevice] { reachableSubject.value }
    var reachablePublisher: AnyPublisher<[WiFiReachableDevice], Never> { reachableSubject.eraseToAnyPublisher() }
    var pathRemovedPublisher: AnyPublisher<String, Never> { removedSubject.eraseToAnyPublisher() }
    /// After each sighting, the serials with a path that were seen advertising just now.
    var sightedPublisher: AnyPublisher<Set<String>, Never> { sightedSubject.eraseToAnyPublisher() }

    func path(forSerial serial: String) -> WiFiDevicePath? { entries[serial]?.path }

    /// The unit was refused this Mac on BLE: the list shows who holds it.
    func accessChanged() { publishReachable() }

    // MARK: Lifecycle

    /// Make the central (asking for Bluetooth permission the first time) and
    /// scan in rounds.  Call only when some unit is known to have BLE control on.
    func activate() {
        guard !active else { return }
        active = true
        if central == nil {
            let c = makeCentral()
            central = c
            if identifier == nil { identifier = BLEDeviceLinks.discoverIdentifier(central: c) }
            c.onStateChange = { [weak self] s in DispatchQueue.main.async { self?.radioChanged(s) } }
            c.onSighting = { [weak self] s in DispatchQueue.main.async { self?.sighted(s) } }
            radioSubject.send(c.state)
        }
        reconcile()
        startScanRounds()
    }

    /// No unit needs BLE any more: stop scanning.  Paths in use are the hub's to stop.
    func deactivate() {
        guard active else { return }
        active = false
        scanTimer?.invalidate()
        scanTimer = nil
        setScanning(false)
        reconcile()
    }

    /// Re-read the records and tokens, after an adoption, a forget or a USB read.
    func recordsChanged() { reconcile() }

    /// A path keeps the token it was made with, so it is replaced, live or not:
    /// the device drops its controller when the token changes.
    private func tokenChanged(serial: String) {
        drop(serial)
        reconcile()
    }

    // MARK: Scanning

    private func startScanRounds() {
        scanTimer?.invalidate()
        scanRound(on: true)
    }

    /// Listen for `scanOn`, pause for `scanOff`.  No scan while a path is connected:
    /// the connected unit does not advertise, and the radio is better spent on it.
    private func scanRound(on: Bool) {
        guard active else { return }
        setScanning(on && radioState == .poweredOn && !entries.values.contains { Self.isLive($0.path.liveness) })
        let wait = on ? BLETuning.scanOn : BLETuning.scanOff
        scanTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.scanRound(on: !on)
        }
        publishReachable()
    }

    private func setScanning(_ on: Bool) {
        guard on != scanning, let central else { return }
        scanning = on
        if on { central.startScan() } else { central.stopScan() }
    }

    private func radioChanged(_ s: BLERadioState) {
        radioSubject.send(s)
        if s != .poweredOn { scanning = false }
        if active, s == .poweredOn { startScanRounds() }
        publishReachable()
    }

    // MARK: Sightings and identity

    private func sighted(_ s: BLESighting) {
        guard active else { return }
        sightings[s.id] = s
        if let r = records.record(forPeripheral: s.id) {
            if let name = s.name, name != r.name { records.update(serial: r.serial) { $0.name = name } }
            // Advertising proves BLE control is on, whatever the last USB read said.
            if !r.controlOn { records.update(serial: r.serial) { $0.controlOn = true }; reconcile() }
            publishReachable()
            if entries[r.serial] != nil { sightedSubject.send([r.serial]) }
        } else {
            identifyNext()
        }
    }

    /// One unknown advertiser at a time: connect, DISCOVER, disconnect.
    private func identifyNext() {
        guard identifying == nil, let identifier, radioState == .poweredOn else { return }
        let t = now()
        guard let next = sightings.values
            .filter({ s in
                records.record(forPeripheral: s.id) == nil
                    && t.timeIntervalSince(s.seenAt) < BLETuning.sightingFreshness
                    && (identifyFailedAt[s.id].map { t.timeIntervalSince($0) >= BLETuning.identifyRetry } ?? true)
            })
            .max(by: { $0.rssi < $1.rssi }) else { return }
        identifying = next.id
        bleLog.info("ble \(next.id.uuidString.prefix(8), privacy: .public): identifying (rssi \(next.rssi))")
        identifier(next.id) { [weak self] identity in
            DispatchQueue.main.async { self?.identified(next.id, identity) }
        }
    }

    private func identified(_ id: UUID, _ identity: BLEIdentity?) {
        identifying = nil
        if let identity {
            bleLog.notice("ble \(id.uuidString.prefix(8), privacy: .public): is \(identity.serial, privacy: .public), open mode \(identity.openMode)")
            records.update(serial: identity.serial) {
                $0.peripheralID = id
                $0.controlOn = true
                $0.openMode = identity.openMode
                if let n = identity.name, !n.isEmpty { $0.name = n }
            }
            reconcile()
            if entries[identity.serial] != nil { sightedSubject.send([identity.serial]) }
        } else {
            bleLog.notice("ble \(id.uuidString.prefix(8), privacy: .public): DISCOVER got no answer; retry in \(Int(BLETuning.identifyRetry)) s")
            identifyFailedAt[id] = now()
        }
        identifyNext()
    }

    // MARK: Paths

    /// A path for each identified unit with BLE control on that this Mac may
    /// control: its token is in the keychain, or it was in open mode.
    private func reconcile() {
        var wanted: [String: (peripheral: UUID, open: Bool)] = [:]
        for r in records.all where r.controlOn {
            guard let id = r.peripheralID else { continue }
            if hasToken(r.serial) {
                wanted[r.serial] = (id, false)
            } else if r.openMode {
                wanted[r.serial] = (id, true)
            }
        }
        for (serial, entry) in entries {
            let want = wanted[serial]
            // A path in use is kept until it goes quiet; the hub decides when to let go.
            guard want?.peripheral != entry.peripheral || want?.open != entry.open else { continue }
            if Self.isLive(entry.path.liveness) { continue }
            drop(serial)
        }
        for (serial, want) in wanted where entries[serial] == nil && central != nil {
            guard let tok = want.open ? Data(count: WiFiWire.tokenLength) : token(serial) else { continue }
            let path = makePath(serial, want.peripheral, tok)
            bleLog.info("ble path for \(serial, privacy: .public) (\(want.open ? "open mode" : "token", privacy: .public))")
            let watch = path.livenessPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.livenessChanged() }
            entries[serial] = Entry(path: path, peripheral: want.peripheral, open: want.open, watch: watch)
        }
        publishReachable()
    }

    private func livenessChanged() {
        if active, scanning, entries.values.contains(where: { Self.isLive($0.path.liveness) }) { setScanning(false) }
        publishReachable()
    }

    private func drop(_ serial: String) {
        guard let entry = entries.removeValue(forKey: serial) else { return }
        bleLog.info("ble path for \(serial, privacy: .public) dropped")
        removedSubject.send(serial)
        entry.path.wantsNotifications = false
        entry.path.stop()
    }

    static func isLive(_ l: WiFiLiveness) -> Bool { l == .online || l == .degraded }

    /// A unit held by another controller stays listed, marked, so it can be
    /// taken over; one that refused this Mac's token does not.
    private func publishReachable() {
        let t = now()
        let list = entries.compactMap { serial, entry -> WiFiReachableDevice? in
            let problem = entry.path.accessProblem
            guard problem == nil || problem?.isHeldElsewhere == true else { return nil }
            let fresh = sightings[entry.peripheral].map { t.timeIntervalSince($0.seenAt) < BLETuning.sightingFreshness }
            guard active, radioState == .poweredOn, fresh == true || Self.isLive(entry.path.liveness) else { return nil }
            let held = problem.flatMap { p -> WiFiHolder? in
                guard p.isHeldElsewhere else { return nil }
                return WiFiHolder(clientID: Data(count: WiFiWire.clientIDLength), name: p.holderName ?? "")
            }
            return WiFiReachableDevice(serial: serial, name: records.record(forSerial: serial)?.name,
                                       heldBy: held, openMode: entry.open, link: .ble)
        }.sorted { $0.serial < $1.serial }
        if list != reachableSubject.value { reachableSubject.send(list) }
    }
}
