//
//  WiFiDiscovery.swift
//  DSPi Console
//
//  Finds DSPi devices on the local network: a periodic DISCOVER broadcast
//  round plus a `_dspi._udp` Bonjour browse, merged into one entry per device.
//  Nothing starts it yet; the integrator owns construction and start().
//  Plan: Documentation/wifi_device_support_plan.md.
//

import Foundation
import Network
import Combine
import Darwin
import os

// MARK: - Directed broadcasts

/// One IPv4 interface address as getifaddrs reports it.  Addresses are in
/// host byte order so the arithmetic below reads naturally.
struct WiFiInterfaceRecord: Equatable {
    var name: String
    var flags: UInt32
    var address: UInt32
    var netmask: UInt32?
    /// The kernel's broadcast address (ifa_dstaddr on a broadcast interface).
    var broadcast: UInt32?
}

enum WiFiBroadcast {
    static let limited = "255.255.255.255"

    /// Directed broadcast address of each usable interface, in order and
    /// without repeats.  utun VPNs are point-to-point and are skipped, as is
    /// any /31 or /32, which has no broadcast address.
    static func directedBroadcasts(_ records: [WiFiInterfaceRecord]) -> [String] {
        var out: [String] = []
        for r in records {
            guard r.flags & UInt32(IFF_UP) != 0,
                  r.flags & UInt32(IFF_LOOPBACK) == 0,
                  r.flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }
            if let mask = r.netmask, mask.nonzeroBitCount >= 31 { continue }
            var bcast: UInt32?
            if r.flags & UInt32(IFF_BROADCAST) != 0, let b = r.broadcast, b != 0, b != UInt32.max {
                bcast = b
            } else if let mask = r.netmask, mask != 0 {
                bcast = r.address | ~mask
            }
            guard let b = bcast else { continue }
            let text = dotted(b)
            if !out.contains(text) { out.append(text) }
        }
        return out
    }

    /// The machine's IPv4 interfaces.  Empty when getifaddrs fails.
    static func systemInterfaces() -> [WiFiInterfaceRecord] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        func v4(_ sa: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            guard let sa = sa else { return nil }
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        var out: [WiFiInterfaceRecord] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let address = v4(addr) else { continue }
            // The netmask's family field is often left 0, so it is not checked.
            let dst = ifa.ifa_dstaddr.flatMap { $0.pointee.sa_family == sa_family_t(AF_INET) ? v4($0) : nil }
            out.append(WiFiInterfaceRecord(name: String(cString: ifa.ifa_name), flags: ifa.ifa_flags,
                                           address: address, netmask: v4(ifa.ifa_netmask), broadcast: dst))
        }
        return out
    }

    static func dotted(_ v: UInt32) -> String {
        "\(v >> 24 & 0xFF).\(v >> 16 & 0xFF).\(v >> 8 & 0xFF).\(v & 0xFF)"
    }

    /// A dotted quad in host byte order; nil for anything else, names included.
    static func parseIPv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard let octet = UInt8(p) else { return nil }
            v = v << 8 | UInt32(octet)
        }
        return v
    }
}

// MARK: - DISCOVER round

/// A UDP destination.
struct WiFiAddress: Hashable {
    var host: String
    var port: UInt16
}

/// The socket a DISCOVER round uses.  Injected so tests see the destinations
/// without anything leaving the machine.
protocol WiFiDiscoverSocket: AnyObject {
    /// Deliver each datagram with its source IPv4 address, on any queue.
    func startReceiving(_ handler: @escaping (_ datagram: Data, _ sourceHost: String) -> Void)
    func send(_ datagram: Data, to destination: WiFiAddress)
    func close()
}

/// One DISCOVER: the same datagram to every destination, replies gathered for
/// `listen` seconds, one advert per source IP (the first reply wins).
@MainActor
final class WiFiDiscoverRound {
    private let socket: WiFiDiscoverSocket
    private let destinations: [WiFiAddress]
    private let listen: TimeInterval
    private let seq: UInt16
    private var completion: (([WiFiAdvert]) -> Void)?
    private var replies: [WiFiAdvert] = []
    private var seenHosts = Set<String>()
    /// Each reply as it arrives, so a board is listed without waiting out the listen.
    var onReply: ((WiFiAdvert) -> Void)?

    init(socket: WiFiDiscoverSocket, destinations: [WiFiAddress], listen: TimeInterval = WiFiTuning.discoverListen,
         seq: UInt16, completion: @escaping ([WiFiAdvert]) -> Void) {
        self.socket = socket
        self.destinations = destinations
        self.listen = listen
        self.seq = seq
        self.completion = completion
    }

    /// The limited broadcast first, since it needs no interface list, then
    /// each directed broadcast (macOS routes the limited one into a VPN tunnel
    /// when one is up), then addresses already known.
    nonisolated static func destinations(directedBroadcasts: [String], known: [WiFiAddress],
                                         port: UInt16 = WiFiTuning.defaultPort) -> [WiFiAddress] {
        var out: [WiFiAddress] = []
        for d in [WiFiAddress(host: WiFiBroadcast.limited, port: port)]
            + directedBroadcasts.map({ WiFiAddress(host: $0, port: port) }) + known where !out.contains(d) {
            out.append(d)
        }
        return out
    }

    nonisolated static func request(seq: UInt16) -> Data {
        WiFiWire.Request(type: .discover, seq: seq, token: Data()).encode()
    }

    func start() {
        socket.startReceiving { [weak self] data, host in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data, from: host) } }
        }
        let datagram = Self.request(seq: seq)
        for d in destinations { socket.send(datagram, to: d) }
        DispatchQueue.main.asyncAfter(deadline: .now() + listen) { [weak self] in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    func receive(_ datagram: Data, from host: String) {
        guard completion != nil, !seenHosts.contains(host),
              let advert = WiFiWire.parseDiscoverReply(datagram, host: host) else { return }
        seenHosts.insert(host)
        replies.append(advert)
        onReply?(advert)
    }

    /// Close the socket and report.  Later calls do nothing.
    func finish() {
        guard let done = completion else { return }
        completion = nil
        socket.close()
        done(replies)
    }

    /// Close the socket without reporting.
    func cancel() {
        guard completion != nil else { return }
        completion = nil
        socket.close()
    }
}

/// The real socket: IPv4 UDP with SO_BROADCAST on an ephemeral port.
final class WiFiUDPSocket: WiFiDiscoverSocket, @unchecked Sendable {
    private let fd: Int32
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "WeebLabs.DSPi-Console.wifi-discover")
    private let lock = NSLock()
    private var closed = false

    private init(fd: Int32) { self.fd = fd }

    static func make() -> WiFiDiscoverSocket? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            return nil
        }
        // Bound now so replies to the first send are not missed.
        var any = sockaddr_in()
        any.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        any.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &any) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { Darwin.close(fd); return nil }
        return WiFiUDPSocket(fd: fd)
    }

    func startReceiving(_ handler: @escaping (Data, String) -> Void) {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let fd = self.fd
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 2048)
            while true {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { fp in
                    fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
                }
                guard n > 0 else { return }
                handler(Data(buf[0..<n]), WiFiBroadcast.dotted(UInt32(bigEndian: from.sin_addr.s_addr)))
            }
        }
        src.setCancelHandler { Darwin.close(fd) }
        lock.lock()
        if closed { lock.unlock(); return }
        source = src
        lock.unlock()
        src.resume()
    }

    /// Only dotted IPv4 destinations; a host name would need a blocking lookup.
    func send(_ datagram: Data, to destination: WiFiAddress) {
        guard let ip = WiFiBroadcast.parseIPv4(destination.host) else { return }
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = destination.port.bigEndian
        to.sin_addr.s_addr = ip.bigEndian
        // A failed send (no route on one interface) only loses that destination.
        _ = datagram.withUnsafeBytes { bytes in
            withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let src = source
        lock.unlock()
        if let src = src { src.cancel() } else { Darwin.close(fd) }
    }

    deinit { close() }
}

// MARK: - Bonjour

/// Browses `_dspi._udp` and resolves each instance to an IPv4 host and port.
/// The current set of adverts goes to `onChange`; an instance that leaves the
/// browse is withdrawn.
@MainActor
final class WiFiBonjourBrowser {
    /// Same contract as HubBrowser.Resolver: nil is a failure to retry.
    typealias Resolver = HubBrowser.Resolver

    var onChange: (([WiFiAdvert]) -> Void)?
    private(set) var adverts: [String: WiFiAdvert] = [:]
    /// False in tests: start() builds no browser and services come from `ingest`.
    var usesSystemBrowser = true
    var resolveRetryBase: TimeInterval = 1
    var browserRestartDelay: TimeInterval = 1

    private let resolver: Resolver
    private var browser: NWBrowser?
    private var wantBrowsing = false
    private var restartWork: DispatchWorkItem?
    private var txts: [String: [String: String]] = [:]
    private var endpoints: [String: NWEndpoint] = [:]
    private var addresses: [String: (host: String, port: Int)] = [:]
    private var resolvers: [String: (token: UUID, attempt: AnyCancellable)] = [:]
    private var retries: [String: DispatchWorkItem] = [:]
    private var failures: [String: Int] = [:]
    private static let log = Logger(subsystem: "WeebLabs.DSPi-Console", category: "wifi")

    init(resolver: @escaping Resolver = WiFiBonjourBrowser.resolveOverUDP) {
        self.resolver = resolver
    }

    func start() {
        wantBrowsing = true
        startBrowser()
    }

    func stop() {
        wantBrowsing = false
        restartWork?.cancel(); restartWork = nil
        browser?.cancel(); browser = nil
        resolvers.values.forEach { $0.attempt.cancel() }
        resolvers.removeAll()
        retries.values.forEach { $0.cancel() }
        retries.removeAll()
        failures.removeAll()
        txts.removeAll(); endpoints.removeAll(); addresses.removeAll()
        publish()
    }

    private func startBrowser() {
        guard browser == nil, usesSystemBrowser else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: WiFiTuning.bonjourServiceType, domain: nil), using: params)
        // A cancelled browser can still call back after its replacement started.
        b.stateUpdateHandler = { [weak self, weak b] state in
            Task { @MainActor in
                guard let self = self, let b = b, self.browser === b else { return }
                self.stateChanged(state)
            }
        }
        b.browseResultsChangedHandler = { [weak self, weak b] results, changes in
            Task { @MainActor in
                guard let self = self, let b = b, self.browser === b else { return }
                self.apply(results, changes: changes)
            }
        }
        b.start(queue: .global(qos: .utility))
        browser = b
    }

    /// A failed browser never recovers by itself, so it is rebuilt.  A waiting
    /// one (Local Network permission denied) keeps trying on its own.
    private func stateChanged(_ state: NWBrowser.State) {
        switch state {
        case .waiting(let error):
            Self.log.notice("wifi browser waiting: \(error.localizedDescription, privacy: .public)")
        case .failed(let error):
            Self.log.notice("wifi browser failed, rebuilding: \(error.localizedDescription, privacy: .public)")
            browser?.cancel(); browser = nil
            restartWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.wantBrowsing else { return }
                self.restartWork = nil
                self.startBrowser()
            }
            restartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + browserRestartDelay, execute: work)
        default:
            break
        }
    }

    private func apply(_ results: Set<NWBrowser.Result>, changes: Set<NWBrowser.Result.Change>) {
        var changed = Set<String>()
        for change in changes {
            switch change {
            case .added(let r), .changed(_, let r, _):
                if case let .service(name, _, _, _) = r.endpoint { changed.insert(name) }
            default:
                break
            }
        }
        ingest(results.compactMap { r in
            guard case let .service(name, _, _, _) = r.endpoint else { return nil }
            if case let .bonjour(txt) = r.metadata { return (name, txt.dictionary, r.endpoint) }
            return (name, nil, r.endpoint)
        }, changed: changed)
    }

    /// One browse snapshot.  A nil TXT keeps what is known for that name.  A
    /// name in `changed` (default all) is resolved again, since a device on a
    /// new lease re-announces under the same name.
    func ingest(_ services: [(name: String, txt: [String: String]?, endpoint: NWEndpoint)],
                changed: Set<String>? = nil) {
        var seen = Set<String>()
        for (name, txt, endpoint) in services {
            seen.insert(name)
            if let txt = txt { txts[name] = txt }
            endpoints[name] = endpoint
            if case let .hostPort(host, port) = endpoint {
                addresses[name] = (HubBrowser.hostText(host), Int(port.rawValue))
                continue
            }
            if addresses[name] == nil || (changed?.contains(name) ?? true) { resolve(name) }
        }
        for name in endpoints.keys where !seen.contains(name) { forget(name) }
        publish()
    }

    private func forget(_ name: String) {
        Self.log.notice("wifi device \(name, privacy: .private) left the browse")
        txts[name] = nil; endpoints[name] = nil; addresses[name] = nil
        resolvers[name]?.attempt.cancel(); resolvers[name] = nil
        retries[name]?.cancel(); retries[name] = nil
        failures[name] = nil
    }

    private func resolve(_ name: String) {
        guard resolvers[name] == nil, let endpoint = endpoints[name] else { return }
        retries[name]?.cancel(); retries[name] = nil
        let token = UUID()
        let attempt = resolver(endpoint) { [weak self] result in
            Task { @MainActor in self?.resolved(name, token: token, result) }
        }
        // The result hops to the main actor, so it lands after this is recorded.
        resolvers[name] = (token, attempt)
    }

    private func resolved(_ name: String, token: UUID, _ result: (host: String, port: Int)?) {
        guard resolvers[name]?.token == token else { return }
        resolvers[name] = nil
        guard endpoints[name] != nil else { return }
        guard let result = result else {
            let n = (failures[name] ?? 0) + 1
            failures[name] = n
            if n >= HubBrowser.reconfirmAfterFailures, let e = endpoints[name] { HubBrowser.reconfirm(e) }
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.retries[name] = nil
                self.resolve(name)
            }
            retries[name] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + min(30, resolveRetryBase * pow(2, Double(n - 1))),
                                          execute: work)
            return
        }
        failures[name] = nil
        if let old = addresses[name], old.host == result.host, old.port == result.port { return }
        addresses[name] = result
        publish()
    }

    private func publish() {
        var next: [String: WiFiAdvert] = [:]
        for (name, addr) in addresses {
            guard let port = UInt16(exactly: addr.port),
                  let advert = WiFiWire.parseBonjour(instance: name, host: addr.host, port: port,
                                                     txt: txts[name] ?? [:]) else { continue }
            next[name] = advert
        }
        guard next != adverts else { return }
        adverts = next
        onChange?(Array(next.values))
    }

    /// A UDP connection goes ready once the name resolves, without sending a
    /// byte, and its path then names the address.  IPv4 only: the device has
    /// no IPv6 stack.
    nonisolated static func resolveOverUDP(_ endpoint: NWEndpoint,
                                           _ completion: @escaping ((host: String, port: Int)?) -> Void)
        -> AnyCancellable {
        let params = NWParameters.udp
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let attempt = UDPResolve(connection: NWConnection(to: endpoint, using: params), completion: completion)
        attempt.start()
        return AnyCancellable { attempt.abandon() }
    }

    /// Completes exactly once, or not at all when abandoned.
    private final class UDPResolve: @unchecked Sendable {
        private let connection: NWConnection
        private let completion: ((host: String, port: Int)?) -> Void
        private let lock = NSLock()
        private var settled = false
        private let queue = DispatchQueue.global(qos: .utility)

        init(connection: NWConnection, completion: @escaping ((host: String, port: Int)?) -> Void) {
            self.connection = connection
            self.completion = completion
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    guard case let .hostPort(host, port)? = self.connection.currentPath?.remoteEndpoint,
                          case .ipv4 = host else { return self.finish(nil) }
                    self.finish((HubBrowser.hostText(host), Int(port.rawValue)))
                case .failed, .cancelled:
                    self.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish(nil) }
        }

        private func finish(_ result: (host: String, port: Int)?) {
            guard settle() else { return }
            connection.cancel()
            completion(result)
        }

        func abandon() {
            guard settle() else { return }
            connection.cancel()
        }

        private func settle() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !settled else { return false }
            settled = true
            return true
        }
    }
}

// MARK: - Merging

/// One device on the network, from every sighting of it.
struct WiFiDiscoveredDevice: Identifiable, Equatable {
    /// "sn:<serial>", else "mac:<mac>", else "host:<ip>".  It changes when a
    /// later sighting brings a serial, so key long-lived state on `serial`.
    var id: String
    var serial: String?
    var mac: String?
    var host: String
    var port: UInt16
    var name: String?
    var platform: UInt8?
    var firmware: FirmwareVersion?
    var vendorMajor: UInt8?
    var wireVersion: UInt8?
    var tokenProvisioned: Bool?
    var bonjourInstance: String?
    var sources: Set<WiFiAdvert.Source>
    var lastSeen: Date
    /// Open mode and the holder from the freshest DISCOVER reply; nil from older firmware.
    var control: WiFiControlAdvert? = nil
}

struct WiFiSighting: Equatable {
    var advert: WiFiAdvert
    var lastSeen: Date
}

enum WiFiDiscoveryMerger {
    /// Two serials, or else two MACs, decide on their own.  Otherwise the same
    /// host joins them, which is how a Bonjour record without `sn` finds its
    /// DISCOVER reply.
    static func sameDevice(_ a: WiFiAdvert, _ b: WiFiAdvert) -> Bool {
        if let sa = a.serial, let sb = b.serial { return sa == sb }
        if let ma = a.mac, let mb = b.mac { return ma == mb }
        return a.host == b.host
    }

    static func merge(_ sightings: [WiFiSighting]) -> [WiFiDiscoveredDevice] {
        var parent = Array(sightings.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { i = parent[i] }; return i }
        for i in sightings.indices {
            for j in sightings.indices where j > i && sameDevice(sightings[i].advert, sightings[j].advert) {
                parent[root(j)] = root(i)
            }
        }
        var groups: [Int: [WiFiSighting]] = [:]
        for i in sightings.indices { groups[root(i), default: []].append(sightings[i]) }
        return groups.values.map(device).sorted {
            let a = sortKey($0), b = sortKey($1)
            return a != b ? a < b : $0.id < $1.id
        }
    }

    /// Freshest first, DISCOVER ahead of Bonjour on a tie, so the freshest
    /// address wins and the other fields come from whichever has them.
    private static func device(_ group: [WiFiSighting]) -> WiFiDiscoveredDevice {
        let s = group.sorted {
            $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen
                : ($0.advert.source == .discover && $1.advert.source == .bonjour)
        }
        let ads = s.map(\.advert)
        let serial = ads.lazy.compactMap(\.serial).first
        let mac = ads.lazy.compactMap(\.mac).first
        let instance = ads.lazy.compactMap(\.instance).first
        let id = serial.map { "sn:\($0)" } ?? mac.map { "mac:\($0)" } ?? "host:\(ads[0].host)"
        return WiFiDiscoveredDevice(
            id: id, serial: serial, mac: mac, host: ads[0].host, port: ads[0].port,
            name: ads.lazy.filter { $0.source == .discover }.compactMap(\.name).first ?? instance,
            platform: ads.lazy.compactMap(\.platform).first,
            firmware: ads.lazy.compactMap(\.firmware).first,
            vendorMajor: ads.lazy.compactMap(\.vendorMajor).first,
            wireVersion: ads.lazy.compactMap(\.wireVersion).first,
            tokenProvisioned: ads.lazy.compactMap(\.tokenProvisioned).first,
            bonjourInstance: instance,
            sources: Set(ads.map(\.source)),
            lastSeen: s[0].lastSeen,
            control: ads.lazy.compactMap(\.control).first)
    }

    private static func sortKey(_ d: WiFiDiscoveredDevice) -> String {
        (d.name ?? d.host).lowercased()
    }
}

/// Every live sighting.  DISCOVER sightings are keyed by source IP and expire
/// after `maxMissedRounds` rounds without a reply once `minMissedAge` has
/// passed (so faster rounds do not drop a board sooner), or after `maxAge`.
/// Bonjour sightings are keyed by instance and last until the browse
/// withdraws them.
struct WiFiSightingTable {
    var maxMissedRounds = 3
    var minMissedAge: TimeInterval = 10
    var maxAge: TimeInterval = 30

    struct Entry: Equatable {
        var advert: WiFiAdvert
        var lastSeen: Date
        var missedRounds = 0
    }
    private(set) var discovered: [String: Entry] = [:]
    private(set) var browsed: [String: Entry] = [:]

    mutating func applyRound(_ replies: [WiFiAdvert], at now: Date) {
        var replied = Set<String>()
        for r in replies where r.source == .discover {
            replied.insert(r.host)
            discovered[r.host] = Entry(advert: r, lastSeen: now)
        }
        for host in discovered.keys where !replied.contains(host) { discovered[host]?.missedRounds += 1 }
        expire(now: now)
    }

    /// One DISCOVER reply, applied as it arrives; the round's end still counts misses.
    mutating func applyReply(_ reply: WiFiAdvert, at now: Date) {
        guard reply.source == .discover else { return }
        discovered[reply.host] = Entry(advert: reply, lastSeen: now)
    }

    /// Replace the Bonjour sightings with the browse's current set.  An
    /// unchanged advert keeps its time.  Returns whether any advert is new or changed.
    @discardableResult
    mutating func setBonjour(_ adverts: [WiFiAdvert], at now: Date) -> Bool {
        var next: [String: Entry] = [:]
        var arrived = false
        for a in adverts {
            guard let name = a.instance else { continue }
            if let old = browsed[name], old.advert == a {
                next[name] = old
            } else {
                next[name] = Entry(advert: a, lastSeen: now)
                arrived = true
            }
        }
        browsed = next
        return arrived
    }

    mutating func expire(now: Date) {
        discovered = discovered.filter {
            let age = now.timeIntervalSince($0.value.lastSeen)
            return age < maxAge && ($0.value.missedRounds < maxMissedRounds || age < minMissedAge)
        }
    }

    mutating func removeAll() {
        discovered.removeAll()
        browsed.removeAll()
    }

    var devices: [WiFiDiscoveredDevice] {
        WiFiDiscoveryMerger.merge((discovered.values.map { WiFiSighting(advert: $0.advert, lastSeen: $0.lastSeen) })
            + browsed.values.map { WiFiSighting(advert: $0.advert, lastSeen: $0.lastSeen) })
    }
}

// MARK: - Coordinator

/// Runs DISCOVER rounds every `roundInterval` and the Bonjour browse while
/// started, and publishes the merged list on the main thread.
@MainActor
final class WiFiDiscovery: ObservableObject {
    nonisolated static let defaultRoundInterval: TimeInterval = 5
    /// Round interval while the Console has no device, so a board that comes
    /// up is listed and connected about a second after it can answer.
    nonisolated static let idleRoundInterval: TimeInterval = 1

    @Published private(set) var devices: [WiFiDiscoveredDevice] = []
    var devicesPublisher: AnyPublisher<[WiFiDiscoveredDevice], Never> { $devices.eraseToAnyPublisher() }
    private(set) var isRunning = false
    /// Rounds that ran to the end, for tests.
    private(set) var roundsCompleted = 0

    /// Devices recorded at an address, DISCOVERed by unicast too in case the
    /// broadcast does not reach them or they listen on another port.
    var knownAddresses: [WiFiAddress] = []
    var roundInterval: TimeInterval
    var listenTime: TimeInterval = WiFiTuning.discoverListen
    /// The interval and listen given at start, restored when fast rounds end.
    private var baseRoundInterval: TimeInterval?
    private var baseListenTime: TimeInterval?
    private(set) var fastRounds = false
    var table = WiFiSightingTable()

    private let socketFactory: () -> WiFiDiscoverSocket?
    private let interfaces: () -> [WiFiInterfaceRecord]
    private let bonjour: WiFiBonjourBrowser?
    private let now: () -> Date
    private var round: WiFiDiscoverRound?
    private var nextRound: DispatchWorkItem?
    private var refreshPending = false
    private var seq: UInt16 = 0
    private static let log = Logger(subsystem: "WeebLabs.DSPi-Console", category: "wifi")

    init(socketFactory: @escaping () -> WiFiDiscoverSocket? = WiFiUDPSocket.make,
         interfaces: @escaping () -> [WiFiInterfaceRecord] = WiFiBroadcast.systemInterfaces,
         bonjour makeBonjour: @MainActor () -> WiFiBonjourBrowser? = { WiFiBonjourBrowser() },
         roundInterval: TimeInterval = WiFiDiscovery.defaultRoundInterval,
         now: @escaping () -> Date = Date.init) {
        self.socketFactory = socketFactory
        self.interfaces = interfaces
        self.bonjour = makeBonjour()
        self.roundInterval = roundInterval
        self.now = now
        self.bonjour?.onChange = { [weak self] adverts in self?.bonjourChanged(adverts) }
    }

    /// Start the browse and a DISCOVER round now, then one every `roundInterval`.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        bonjour?.start()
        runRound()
    }

    /// Stop everything and forget every sighting.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        nextRound?.cancel(); nextRound = nil
        round?.cancel(); round = nil
        refreshPending = false
        bonjour?.stop()
        table.removeAll()
        publish()
    }

    /// Rounds every `idleRoundInterval` while the Console has no device, the
    /// normal pace otherwise.  The listen is kept inside the shorter interval.
    func setFastRounds(_ fast: Bool) {
        guard fast != fastRounds else { return }
        fastRounds = fast
        if fast {
            baseRoundInterval = roundInterval
            baseListenTime = listenTime
            roundInterval = min(roundInterval, Self.idleRoundInterval)
            listenTime = min(listenTime, roundInterval * 0.8)
            refresh()   // reschedules at the new pace
        } else {
            roundInterval = baseRoundInterval ?? roundInterval
            listenTime = baseListenTime ?? listenTime
        }
    }

    /// A DISCOVER round now, or straight after the one in flight.
    func refresh() {
        guard isRunning else { return }
        if round != nil { refreshPending = true; return }
        runRound()
    }

    private func runRound() {
        nextRound?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isRunning else { return }
            self.nextRound = nil
            // A round still listening runs the next one when it ends.
            if self.round == nil { self.runRound() } else { self.refreshPending = true }
        }
        nextRound = work
        DispatchQueue.main.asyncAfter(deadline: .now() + roundInterval, execute: work)

        guard let socket = socketFactory() else {
            Self.log.notice("wifi discover: no UDP socket")
            return
        }
        let dests = WiFiDiscoverRound.destinations(
            directedBroadcasts: WiFiBroadcast.directedBroadcasts(interfaces()), known: knownAddresses)
        seq &+= 1
        let r = WiFiDiscoverRound(socket: socket, destinations: dests, listen: listenTime, seq: seq) { [weak self] replies in
            self?.roundFinished(replies)
        }
        r.onReply = { [weak self] advert in self?.replyArrived(advert) }
        round = r
        r.start()
    }

    private func roundFinished(_ replies: [WiFiAdvert]) {
        round = nil
        guard isRunning else { return }
        roundsCompleted += 1
        table.applyRound(replies, at: now())
        publish()
        if refreshPending {
            refreshPending = false
            runRound()
        }
    }

    private func replyArrived(_ advert: WiFiAdvert) {
        guard isRunning else { return }
        table.applyReply(advert, at: now())
        publish()
    }

    /// A new or changed advert is often a board that just booted: ask it at once.
    private func bonjourChanged(_ adverts: [WiFiAdvert]) {
        guard isRunning else { return }
        let t = now()
        let arrived = table.setBonjour(adverts, at: t)
        table.expire(now: t)
        publish()
        if arrived { refresh() }
    }

    private func publish() {
        let next = table.devices
        if next != devices { devices = next }
    }
}
