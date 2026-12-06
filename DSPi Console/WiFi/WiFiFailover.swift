//
//  WiFiFailover.swift
//  DSPi Console
//
//  Keeps one Wi-Fi path per adopted device, from discovery and the adoption
//  records, for the hub to fail over to when USB detaches and for the picker
//  to list.  Rules: DSPi-Link spec 9.1.2 "One device, two links".
//

import Foundation
import Combine

/// A path that can read and check the board's identity before it is attached.
/// WiFiDeviceLink answers commands only once identified.
protocol WiFiIdentifyingPath: WiFiDevicePath {
    func identify(expectedSerial: String?,
                  completion: @escaping (Result<HubDeviceInfo, WiFiIdentifyError>) -> Void)
}

extension WiFiDeviceLink: WiFiIdentifyingPath {}

/// An adopted device the hub could reach over Wi-Fi now.
struct WiFiReachableDevice: Equatable {
    var serial: String
    /// The name the device advertises, when discovery carried one.
    var name: String?
}

/// Main thread only.  Owns at most one path per adopted serial and never
/// builds one without a stored token, so an unadopted device is never sent a
/// request.  It neither starts discovery nor starts its paths: the hub does.
final class WiFiLinkCoordinator {
    typealias PathFactory = (_ serial: String, _ host: String, _ port: UInt16, _ token: Data) -> WiFiDevicePath

    private let records: WiFiDeviceRecords
    private let hasToken: (String) -> Bool
    private let token: (String) -> Data?
    private let makePath: PathFactory

    private struct Entry {
        let path: WiFiDevicePath
        let host: String
        let port: UInt16
        let liveness: AnyCancellable
    }
    private var entries: [String: Entry] = [:]
    /// The latest discovery round, keyed by resolved serial.
    private var sightings: [String: WiFiDiscoveredDevice] = [:]
    private var discoveryCancellable: AnyCancellable?

    private let reachableSubject = CurrentValueSubject<[WiFiReachableDevice], Never>([])
    private let removedSubject = PassthroughSubject<String, Never>()

    init(records: WiFiDeviceRecords, hasToken: @escaping (String) -> Bool,
         token: @escaping (String) -> Data?, makePath: @escaping PathFactory) {
        self.records = records
        self.hasToken = hasToken
        self.token = token
        self.makePath = makePath
    }

    /// Production wiring: tokens from the keychain, real UDP links.
    convenience init(records: WiFiDeviceRecords = WiFiDeviceRecords(),
                     tokens: WiFiTokenStore = WiFiTokenStore()) {
        self.init(records: records,
                  hasToken: { tokens.hasToken(forSerial: $0) },
                  token: { tokens.token(forSerial: $0) },
                  makePath: { WiFiDeviceLink(serial: $0, host: $1, port: $2, token: $3) })
    }

    /// Adopted devices reachable over Wi-Fi now, sorted by serial.
    var reachable: [WiFiReachableDevice] { reachableSubject.value }
    var reachablePublisher: AnyPublisher<[WiFiReachableDevice], Never> { reachableSubject.eraseToAnyPublisher() }
    /// A serial whose path was dropped (forgotten, token gone, moved address).
    var pathRemovedPublisher: AnyPublisher<String, Never> { removedSubject.eraseToAnyPublisher() }

    func path(forSerial serial: String) -> WiFiDevicePath? { entries[serial]?.path }
    /// The address the path for `serial` sends to, for the status tooltip.
    func host(forSerial serial: String) -> String? { entries[serial]?.host }

    /// Feed every discovery round from `discovery` into `update(discovered:)`.
    @MainActor func follow(_ discovery: WiFiDiscovery) {
        discoveryCancellable = discovery.devicesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update(discovered: $0) }
    }

    func update(discovered: [WiFiDiscoveredDevice]) {
        var bySerial: [String: WiFiDiscoveredDevice] = [:]
        for d in discovered {
            // A reply without a serial is matched by the MAC recorded at adoption.
            guard let serial = d.serial ?? d.mac.flatMap({ records.record(forMAC: $0)?.serial }) else { continue }
            bySerial[serial] = d
        }
        sightings = bySerial
        reconcile()
    }

    /// Re-read the adoption records and tokens, after an adoption or a forget.
    func recordsChanged() { reconcile() }

    // MARK: - Private

    private func reconcile() {
        var wanted: [String: (host: String, port: UInt16)] = [:]
        for record in records.all where hasToken(record.serial) {
            if let seen = sightings[record.serial] {
                wanted[record.serial] = (seen.host, seen.port)
                if record.lastHost != seen.host || record.port != seen.port {
                    records.update(serial: record.serial) { $0.lastHost = seen.host; $0.port = seen.port }
                }
            } else if let host = record.lastHost {
                wanted[record.serial] = (host, record.port)
            }
        }

        for (serial, entry) in entries {
            guard let want = wanted[serial] else { drop(serial); continue }
            // A path that still answers is kept even if discovery reports a
            // new address; it is replaced once it has gone quiet.
            if (want.host != entry.host || want.port != entry.port), !Self.isLive(entry.path.liveness) {
                drop(serial)
            }
        }
        for (serial, want) in wanted where entries[serial] == nil {
            guard let token = token(serial) else { continue }
            let path = makePath(serial, want.host, want.port, token)
            let liveness = path.livenessPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.publishReachable() }
            entries[serial] = Entry(path: path, host: want.host, port: want.port, liveness: liveness)
        }
        publishReachable()
    }

    private func drop(_ serial: String) {
        guard let entry = entries.removeValue(forKey: serial) else { return }
        removedSubject.send(serial)
        entry.path.wantsNotifications = false
        entry.path.stop()
    }

    private static func isLive(_ l: WiFiLiveness) -> Bool { l == .online || l == .degraded }

    private func publishReachable() {
        let list = entries.compactMap { serial, entry -> WiFiReachableDevice? in
            guard entry.path.accessProblem == nil,
                  sightings[serial] != nil || Self.isLive(entry.path.liveness) else { return nil }
            return WiFiReachableDevice(serial: serial, name: sightings[serial]?.name)
        }.sorted { $0.serial < $1.serial }
        if list != reachableSubject.value { reachableSubject.send(list) }
    }
}
