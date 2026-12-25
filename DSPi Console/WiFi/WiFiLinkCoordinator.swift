//
//  WiFiLinkCoordinator.swift
//  DSPi Console
//
//  Keeps one Wi-Fi path per adopted device, from discovery and the adoption
//  records, for the hub to connect, hand over to and from, and for the picker
//  to list.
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

/// A device the hub could reach over Wi-Fi now: adopted on this Mac, or in open mode.
struct WiFiReachableDevice: Equatable {
    var serial: String
    /// The name the device advertises, when discovery carried one.
    var name: String?
    /// Another client holds its network control (DISCOVER, or a refusal of this
    /// Mac); nil while free or held by this Console.  Its name may be empty.
    var heldBy: WiFiHolder? = nil
    /// Reached with no token: the device allows any Console on the network.
    var openMode = false
    /// The link this entry reaches the unit over: Wi-Fi, or BLE (BLELinkCoordinator).
    var link: LinkDeviceLink = .wifi
}

/// Main thread only.  Owns at most one path per adopted serial, and one per
/// device DISCOVER reports in open mode (with a zero token, which only open
/// mode accepts).  Any other device is never sent a request.  It neither
/// starts discovery nor starts its paths: the hub does.
final class WiFiLinkCoordinator {
    typealias PathFactory = (_ serial: String, _ host: String, _ port: UInt16, _ token: Data) -> WiFiDevicePath

    private let records: WiFiDeviceRecords
    private let hasToken: (String) -> Bool
    private let token: (String) -> Data?
    private let makePath: PathFactory
    /// This install's client ID, so a device held by this Console reads as free.
    private let clientID: Data

    private struct Entry {
        let path: WiFiDevicePath
        let host: String
        let port: UInt16
        /// Built for open mode, with no token.
        let open: Bool
        let watch: AnyCancellable
    }
    private var entries: [String: Entry] = [:]
    /// The latest discovery round, keyed by resolved serial.
    private var sightings: [String: WiFiDiscoveredDevice] = [:]
    private var discoveryCancellable: AnyCancellable?

    private let reachableSubject = CurrentValueSubject<[WiFiReachableDevice], Never>([])
    private let removedSubject = PassthroughSubject<String, Never>()
    private var tokenWatch: AnyCancellable?
    private let answeredSubject = PassthroughSubject<Set<String>, Never>()

    init(records: WiFiDeviceRecords, hasToken: @escaping (String) -> Bool,
         token: @escaping (String) -> Data?, clientID: Data = Data(count: WiFiWire.clientIDLength),
         makePath: @escaping PathFactory) {
        self.records = records
        self.hasToken = hasToken
        self.token = token
        self.clientID = clientID
        self.makePath = makePath
        tokenWatch = NotificationCenter.default.publisher(for: .wifiTokenChanged)
            .compactMap { $0.object as? String }
            .sink { [weak self] in self?.tokenChanged(serial: $0) }
    }

    /// Production wiring: tokens from the keychain, real UDP links with this install's identity.
    convenience init(records: WiFiDeviceRecords = WiFiDeviceRecords(),
                     tokens: WiFiTokenStore = WiFiTokenStore(),
                     identity: WiFiClientIdentity = .current()) {
        self.init(records: records,
                  hasToken: { tokens.hasToken(forSerial: $0) },
                  token: { tokens.token(forSerial: $0) },
                  clientID: identity.clientID,
                  makePath: { WiFiDeviceLink(serial: $0, host: $1, port: $2, token: $3, identity: identity) })
    }

    /// Adopted devices reachable over Wi-Fi now, sorted by serial.
    var reachable: [WiFiReachableDevice] { reachableSubject.value }
    var reachablePublisher: AnyPublisher<[WiFiReachableDevice], Never> { reachableSubject.eraseToAnyPublisher() }
    /// A serial whose path was dropped (forgotten, token gone, moved address).
    var pathRemovedPublisher: AnyPublisher<String, Never> { removedSubject.eraseToAnyPublisher() }
    /// After every discovery update, the serials that answered DISCOVER within
    /// `WiFiTuning.discoverAnswerFreshness`.
    /// Only a powered board answers, while a Bonjour sighting can outlive a
    /// power cut by hours, so this, not the reachable list, says a board is up.
    var discoverAnsweredPublisher: AnyPublisher<Set<String>, Never> { answeredSubject.eraseToAnyPublisher() }

    func path(forSerial serial: String) -> WiFiDevicePath? { entries[serial]?.path }
    /// The address the path for `serial` sends to, for the status tooltip.
    func host(forSerial serial: String) -> String? { entries[serial]?.host }

    /// Another client holding `serial`, as the latest DISCOVER round saw it.
    /// nil when free, held by this Console, or unknown (older firmware).
    func holder(forSerial serial: String) -> WiFiHolder? {
        guard let h = sightings[serial]?.control?.holder, h.clientID != clientID else { return nil }
        return h
    }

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
        let now = Date()
        answeredSubject.send(Set(bySerial.filter {
            $0.value.sources.contains(.discover)
                && now.timeIntervalSince($0.value.lastSeen) <= WiFiTuning.discoverAnswerFreshness
        }.keys))
    }

    /// Re-read the adoption records and tokens, after an adoption or a forget.
    func recordsChanged() { reconcile() }

    /// A path keeps the token it was made with, so it is replaced, live or not:
    /// the device drops its controller when the token changes.
    private func tokenChanged(serial: String) {
        drop(serial)
        reconcile()
    }

    // MARK: - Private

    private func reconcile() {
        var wanted: [String: (host: String, port: UInt16, open: Bool)] = [:]
        for record in records.all where hasToken(record.serial) {
            if let seen = sightings[record.serial] {
                wanted[record.serial] = (seen.host, seen.port, false)
                if record.lastHost != seen.host || record.port != seen.port {
                    records.update(serial: record.serial) { $0.lastHost = seen.host; $0.port = seen.port }
                }
            } else if let host = record.lastHost {
                wanted[record.serial] = (host, record.port, false)
            }
        }
        // Open mode needs no token; nothing is recorded for such a device.
        for (serial, seen) in sightings where wanted[serial] == nil && seen.control?.openMode == true {
            wanted[serial] = (seen.host, seen.port, true)
        }

        for (serial, entry) in entries {
            // An open path in use outlives its advert; the device answers AUTH if open mode went off.
            guard let want = wanted[serial] else {
                if !(entry.open && Self.isLive(entry.path.liveness)) { drop(serial) }
                continue
            }
            // A path that still answers is kept even if discovery reports a
            // new address; it is replaced once it has gone quiet.
            if (want.host != entry.host || want.port != entry.port), !Self.isLive(entry.path.liveness) {
                drop(serial)
            }
        }
        for (serial, want) in wanted where entries[serial] == nil {
            guard let token = want.open ? Data(count: WiFiWire.tokenLength) : token(serial) else { continue }
            let path = makePath(serial, want.host, want.port, token)
            let liveness = path.livenessPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.publishReachable() }
            entries[serial] = Entry(path: path, host: want.host, port: want.port, open: want.open, watch: liveness)
        }
        publishReachable()
    }

    /// The hub's refusal of a path changed: the list shows who holds it.
    func accessChanged() { publishReachable() }

    private func drop(_ serial: String) {
        guard let entry = entries.removeValue(forKey: serial) else { return }
        removedSubject.send(serial)
        entry.path.wantsNotifications = false
        entry.path.stop()
    }

    private static func isLive(_ l: WiFiLiveness) -> Bool { l == .online || l == .degraded }

    /// A device held by another controller stays listed, marked, so it can be
    /// taken over; one that refused this Mac's token or is switched off does not.
    private func publishReachable() {
        let list = entries.compactMap { serial, entry -> WiFiReachableDevice? in
            let problem = entry.path.accessProblem
            guard problem == nil || problem?.isHeldElsewhere == true,
                  sightings[serial] != nil || Self.isLive(entry.path.liveness) else { return nil }
            // DISCOVER is the live view; without it (older firmware, no reply yet) the refusal stands.
            var held: WiFiHolder?
            if sightings[serial]?.control != nil {
                held = holder(forSerial: serial)
            } else if let problem, problem.isHeldElsewhere {
                held = WiFiHolder(clientID: Data(count: WiFiWire.clientIDLength), name: problem.holderName ?? "")
            }
            return WiFiReachableDevice(serial: serial, name: sightings[serial]?.name, heldBy: held,
                                       openMode: entry.open)
        }.sorted { $0.serial < $1.serial }
        if list != reachableSubject.value { reachableSubject.send(list) }
    }
}
