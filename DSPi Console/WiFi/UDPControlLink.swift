//
//  UDPControlLink.swift
//  DSPi Console
//
//  The datagram engine for one device's UDP control port: one request in
//  flight, resends on the same seq, access refusals, notification datagrams
//  and liveness.  Framing lives in WiFiWire.swift; the device side is the
//  firmware's radio/ctrl_wire.c and DSPi-Link spec 9.1.2.
//

import Foundation
import Network
import Combine

/// Timings of one link.  Defaults are `WiFiTuning`; tests shrink them.
struct UDPControlTuning {
    var resendInterval: TimeInterval = WiFiTuning.resendInterval
    var sendsPerRequest: Int = WiFiTuning.sendsPerRequest
    var helloInterval: TimeInterval = WiFiTuning.helloInterval
    var degradedAfter: TimeInterval = WiFiTuning.degradedAfter
    var offlineAfter: TimeInterval = WiFiTuning.offlineAfter
    /// How often liveness is re-evaluated from the last reply's age.
    var livenessCheckInterval: TimeInterval = 0.5
    /// Pause and window for a bulk chunk the device answered busy.
    var busyRetryDelay: TimeInterval = 0.05
    var busyRetryWindow: TimeInterval = 3
}

/// One answered request.
struct UDPControlReply {
    var status: UInt8
    var payload: Data
    /// Datagrams sent for it, the first included.
    var sends: Int
}

final class UDPControlLink {
    let host: String
    let port: UInt16
    let tuning: UDPControlTuning

    /// v2 notification packets, on the engine's queue.
    var onNotification: ((Data) -> Void)? {
        get { locked { notificationHandler } }
        set { locked { notificationHandler = newValue } }
    }

    var liveness: WiFiLiveness { livenessSubject.value }
    var livenessPublisher: AnyPublisher<WiFiLiveness, Never> { livenessSubject.removeDuplicates().eraseToAnyPublisher() }
    var accessProblem: WiFiAccessProblem? { accessSubject.value }
    var accessProblemPublisher: AnyPublisher<WiFiAccessProblem?, Never> { accessSubject.removeDuplicates().eraseToAnyPublisher() }

    /// Datagrams put on the wire since creation, resends included.
    var datagramsSent: Int { locked { sentCount } }
    /// Time since the last reply, nil before the first.
    var timeSinceLastReply: TimeInterval? { locked { lastReply.map { Date().timeIntervalSince($0) } } }
    var isRunning: Bool { locked { running } }

    private struct Pending {
        var type: WiFiWire.PacketType
        var bRequest: UInt8, wValue: UInt16, wIndex: UInt16, wLength: UInt16
        var payload: Data
        var completion: (Result<UDPControlReply, LinkStatus>) -> Void
    }

    private struct InFlight {
        var pending: Pending
        var seq: UInt16
        var datagram: Data
        var sends: Int
    }

    private let q = DispatchQueue(label: "dspi.wifi.udp")
    private let qKey = DispatchSpecificKey<Bool>()
    /// Guards the fields read from other threads; they are written on `q` only.
    private let lock = NSLock()
    // Memory only: never logged, described or persisted.
    private var token: Data
    private var connection: NWConnection?
    private var running = false
    private var seq: UInt16
    private var queue: [Pending] = []
    private var inFlight: InFlight?
    private var resendTimer: DispatchSourceTimer?
    private var livenessTimer: DispatchSourceTimer?
    private var lastReply: Date?
    private var startedAt = Date()
    private var sentCount = 0
    private var notificationHandler: ((Data) -> Void)?
    private let livenessSubject = CurrentValueSubject<WiFiLiveness, Never>(.idle)
    private let accessSubject = CurrentValueSubject<WiFiAccessProblem?, Never>(nil)

    init(host: String, port: UInt16 = WiFiTuning.defaultPort, token: Data,
         tuning: UDPControlTuning = UDPControlTuning()) {
        self.host = host
        self.port = port
        self.token = token
        self.tuning = tuning
        var rng = SystemRandomNumberGenerator()
        // A random start keeps a seq from an earlier run from reading as a resend.
        self.seq = UInt16.random(in: .min ... .max, using: &rng)
        q.setSpecific(key: qKey, value: true)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Runs inline when already on the engine queue, so a completion may call back in.
    private func onQueue<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: qKey) == true ? body() : q.sync(execute: body)
    }

    deinit {
        connection?.cancel()
        resendTimer?.cancel()
        livenessTimer?.cancel()
    }

    // MARK: Lifecycle

    /// Open the socket.  Returns true when it was not already running.
    @discardableResult
    func start() -> Bool {
        onQueue {
            guard !running else { return false }
            locked { running = true; lastReply = nil }
            startedAt = Date()
            openConnection()
            startLivenessTimer()
            evaluateLiveness()
            return true
        }
    }

    /// Close the socket and answer everything outstanding NO_DEVICE.
    func stop() {
        onQueue {
            guard running else { return }
            locked { running = false }
            connection?.cancel()
            connection = nil
            livenessTimer?.cancel()
            livenessTimer = nil
            failAll(.noDevice)
            livenessSubject.send(.idle)
        }
    }

    /// Take a new token and clear any access refusal.  The engine restarts.
    func reset(token: Data) {
        stop()
        onQueue {
            self.token = token
            accessSubject.send(nil)
        }
        start()
    }

    // MARK: Requests

    /// Queue one request.  `completion` runs once, on the engine's queue.
    func send(_ type: WiFiWire.PacketType, bRequest: UInt8 = 0, wValue: UInt16 = 0, wIndex: UInt16 = 0,
              wLength: UInt16 = 0, payload: Data = Data(),
              completion: @escaping (Result<UDPControlReply, LinkStatus>) -> Void) {
        let p = Pending(type: type, bRequest: bRequest, wValue: wValue, wIndex: wIndex, wLength: wLength,
                        payload: payload, completion: completion)
        q.async {
            // After AUTH the device mutes bad-token replies, so nothing more is sent.
            guard self.running, self.accessProblem != .tokenRejected else {
                completion(.failure(.noDevice))
                return
            }
            self.queue.append(p)
            self.pump()
        }
    }

    private func pump() {
        guard inFlight == nil, running, !queue.isEmpty else { return }
        let p = queue.removeFirst()
        seq &+= 1
        let datagram = WiFiWire.Request(type: p.type, seq: seq, token: token, bRequest: p.bRequest,
                                        wValue: p.wValue, wIndex: p.wIndex, wLength: p.wLength,
                                        payload: p.payload).encode()
        inFlight = InFlight(pending: p, seq: seq, datagram: datagram, sends: 0)
        transmit()
    }

    private func transmit() {
        guard var f = inFlight else { return }
        f.sends += 1
        inFlight = f
        locked { sentCount += 1 }
        connection?.send(content: f.datagram, completion: .idempotent)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + tuning.resendInterval)
        let seq = f.seq
        t.setEventHandler { [weak self] in self?.resendDue(seq: seq) }
        resendTimer?.cancel()
        resendTimer = t
        t.resume()
    }

    private func resendDue(seq: UInt16) {
        guard let f = inFlight, f.seq == seq else { return }
        if f.sends < tuning.sendsPerRequest {
            transmit()
        } else {
            finish(.failure(.timeout))
        }
    }

    private func finish(_ result: Result<UDPControlReply, LinkStatus>) {
        guard let f = inFlight else { return }
        resendTimer?.cancel()
        resendTimer = nil
        inFlight = nil
        f.pending.completion(result)
        pump()
    }

    private func failAll(_ status: LinkStatus) {
        resendTimer?.cancel()
        resendTimer = nil
        let waiting = (inFlight.map { [$0.pending] } ?? []) + queue
        inFlight = nil
        queue.removeAll()
        waiting.forEach { $0.completion(.failure(status)) }
    }

    // MARK: Socket

    private func openConnection() {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            if case .failed = state { self.connectionFailed(c) }
        }
        c.start(queue: q)
        receive(on: c)
        // A request queued while the socket was down goes out now.
        if inFlight != nil { transmit() }
    }

    /// A failed socket is replaced while running; the in-flight request resends on the new one.
    private func connectionFailed(_ c: NWConnection) {
        guard running, connection === c else { return }
        c.cancel()
        connection = nil
        q.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.running, self.connection == nil else { return }
            self.openConnection()
        }
    }

    private func receive(on c: NWConnection) {
        c.receiveMessage { [weak self, weak c] data, _, _, error in
            guard let self, let c, self.connection === c else { return }
            if let data, !data.isEmpty { self.handle(data) }
            if error != nil {
                // ICMP unreachable and the like: wait a little rather than spin.
                self.q.asyncAfter(deadline: .now() + 0.05) { self.receive(on: c) }
            } else {
                self.receive(on: c)
            }
        }
    }

    private func handle(_ data: Data) {
        guard running, let datagram = WiFiWire.decode(data) else { return }
        switch datagram {
        case .notification(let packet):
            guard packet.first == 0x02 else { return }
            locked { notificationHandler }?(packet)
        case .reply(let r):
            guard let f = inFlight, r.seq == f.seq, r.type == f.pending.type else { return }
            switch WiFiWire.AccessStatus(rawValue: r.status) {
            case .auth?:
                accessSubject.send(.tokenRejected)
                livenessSubject.send(.offline)
                failAll(.noDevice)
                return
            case .disabled?:
                accessSubject.send(.controlDisabled)
                livenessSubject.send(.offline)
            case nil:
                if accessProblem == .controlDisabled { accessSubject.send(nil) }
                locked { lastReply = Date() }
                evaluateLiveness()
            }
            finish(.success(UDPControlReply(status: r.status, payload: r.payload, sends: f.sends)))
        }
    }

    // MARK: Liveness

    private func startLivenessTimer() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + tuning.livenessCheckInterval, repeating: tuning.livenessCheckInterval)
        t.setEventHandler { [weak self] in self?.evaluateLiveness() }
        livenessTimer = t
        t.resume()
    }

    /// Before the first reply the link is idle, and offline once `offlineAfter` passes.
    private func evaluateLiveness() {
        guard running else { return }
        if accessProblem != nil {
            livenessSubject.send(.offline)
            return
        }
        let now = Date()
        let next: WiFiLiveness
        if let last = locked({ lastReply }) {
            let age = now.timeIntervalSince(last)
            next = age < tuning.degradedAfter ? .online : age < tuning.offlineAfter ? .degraded : .offline
        } else {
            next = now.timeIntervalSince(startedAt) < tuning.offlineAfter ? .idle : .offline
        }
        if livenessSubject.value != next { livenessSubject.send(next) }
    }
}
