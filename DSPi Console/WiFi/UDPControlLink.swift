//
//  UDPControlLink.swift
//  DSPi Console
//
//  The datagram engine for one device's control protocol: a reliable lane
//  (one request in flight, resends on the same seq) and a disposable lane for
//  display polls (one send, short deadline, never resent), access refusals,
//  notification datagrams, liveness, and this Mac's claim on the device's one
//  network controller.  Framing lives in WiFiWire.swift; the device side is
//  the firmware's radio/ctrl_wire.c.  Delivery classes: wifi_device_support_plan.md.
//  A ControlCarrier moves the datagrams: a UDP socket, or BLE (BLE/BLECarrier.swift).
//

import Foundation
import Combine
import os

/// Timings of one link.  Defaults are `WiFiTuning`; tests shrink them.
struct UDPControlTuning {
    /// Waits before each resend of a reliable request; its count is the sends.
    var resendSchedule: [TimeInterval] = WiFiTuning.resendSchedule
    /// How long a disposable poll waits for its one reply.
    var pollDeadline: TimeInterval = WiFiTuning.pollDeadline
    var helloInterval: TimeInterval = WiFiTuning.helloInterval
    var degradedAfter: TimeInterval = WiFiTuning.degradedAfter
    var offlineAfter: TimeInterval = WiFiTuning.offlineAfter
    /// Silence after which the next request is preceded by HELLO (device lapse: 10 s).
    var reclaimAfter: TimeInterval = WiFiTuning.reclaimAfter
    var reliableBudget: TimeInterval { resendSchedule.reduce(0, +) }
    /// How often liveness is re-evaluated from the last reply's age.
    var livenessCheckInterval: TimeInterval = 0.5
    /// Pause and window for a bulk chunk the device answered busy.
    var busyRetryDelay: TimeInterval = 0.05
    var busyRetryWindow: TimeInterval = 3
    /// Telemetry push (WiFiTelemetry).  `telemetryEnabled` false keeps every display read a poll.
    var telemetryEnabled = true
    var telemetryInterval: TimeInterval = WiFiTuning.telemetryInterval
    var telemetrySlowDivider: UInt8 = WiFiTuning.telemetrySlowDivider
    var telemetryStallAfter: TimeInterval = WiFiTuning.telemetryStallAfter
    var telemetryKeepalive: TimeInterval = WiFiTuning.telemetryKeepalive
    var telemetryRetryBackoff: [TimeInterval] = WiFiTuning.telemetryRetryBackoff
    /// How often the subscription is compared with what the display reads.
    var telemetryEvaluateInterval: TimeInterval = 0.25
    /// One request on the air at a time across both lanes (BLE: the device has
    /// one message buffer, and a second request is dropped or cuts the reply off).
    var singleFlight = false
    /// STORE.ALL_PARAMS chunk size; it must fit the carrier's largest message.
    var chunkSize = WiFiTuning.chunkSize
    /// A display poll repeated sooner than this is answered from the last reply.
    var pollFloor: TimeInterval = 0
    /// Single flight only: after a reliable answer, polls wait this long so the
    /// caller's next write (queued a moment later) goes first.  A poll waiting
    /// `pollDeadline` already is not held, so meters still move during a drag.
    var pollHoldAfterReliable: TimeInterval = 0
}

/// How a request is delivered over Wi-Fi.
enum UDPDelivery: Equatable {
    /// Resent on the same seq until answered or the schedule runs out.  SETs
    /// stay one at a time on this lane: the device keeps one SET dedupe record.
    case reliable
    /// A display poll (GET only): sent once, dropped silently after the poll
    /// deadline.  Its own lane, so it never waits behind a reliable resend.
    case disposable
}

/// One answered request.
struct UDPControlReply {
    var status: UInt8
    var payload: Data
    /// Datagrams sent for it, the first included.
    var sends: Int
}

final class UDPControlLink {
    /// The UDP address, empty when another carrier moves the datagrams.
    let host: String
    let port: UInt16
    let tuning: UDPControlTuning
    private let carrier: ControlCarrier
    private static let log = Logger(subsystem: "WeebLabs.DSPi-Console", category: "wifi")
    /// The UDP host, or the BLE peripheral, to name this link in the log.
    private var logName: String {
        (carrier as? BLECarrier).map { "ble \($0.peripheralID.uuidString.prefix(8))" } ?? host
    }

    /// v2 notification packets, on the engine's queue.
    var onNotification: ((Data) -> Void)? {
        get { locked { notificationHandler } }
        set { locked { notificationHandler = newValue } }
    }

    /// Telemetry pushes, on the engine's queue, only while this Mac holds control.
    var onTelemetry: ((WiFiWire.Telemetry) -> Void)? {
        get { locked { telemetryHandler } }
        set { locked { telemetryHandler = newValue } }
    }

    /// A HELLO that may have changed the holder was answered OK (connect, reclaim,
    /// take, or one after a silence).  The device then has no subscription for us.
    var onClaim: (() -> Void)? {
        get { locked { claimHandler } }
        set { locked { claimHandler = newValue } }
    }

    var liveness: WiFiLiveness { livenessSubject.value }
    var livenessPublisher: AnyPublisher<WiFiLiveness, Never> { livenessSubject.removeDuplicates().eraseToAnyPublisher() }
    var accessProblem: WiFiAccessProblem? { accessSubject.value }
    var accessProblemPublisher: AnyPublisher<WiFiAccessProblem?, Never> { accessSubject.removeDuplicates().eraseToAnyPublisher() }

    /// Datagrams put on the wire since creation, resends included.
    var datagramsSent: Int { locked { sentCount } }
    /// Disposable polls that met their deadline unanswered.
    var pollsDropped: Int { locked { droppedPolls } }
    /// Replies whose seq matched nothing in flight (late, duplicate or stray).
    var staleReplies: Int { locked { staleCount } }
    /// Time since the last reply, nil before the first.
    var timeSinceLastReply: TimeInterval? { locked { lastReply.map { Date().timeIntervalSince($0) } } }
    var isRunning: Bool { locked { running } }
    /// True once a HELLO was answered OK and until BYE, a stop or a displacement.
    var holdsControl: Bool { locked { holding } }

    private struct Pending {
        var type: WiFiWire.PacketType
        var bRequest: UInt8, wValue: UInt16, wIndex: UInt16, wLength: UInt16
        var payload: Data
        var completion: (Result<UDPControlReply, LinkStatus>) -> Void
        /// A HELLO the engine put ahead of a request; its failure fails that request.
        var guardHello = false
        var delivery: UDPDelivery = .reliable
        /// A HELLO sent when the device may not count us as holder (see `onClaim`).
        var claims = false
        var queuedAt = Date()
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
    /// nil: a client from before the one-controller rule (HELLO with no payload, no HELLO first).
    private let identity: WiFiClientIdentity?
    /// The next request goes after a HELLO: a fresh socket has a new source port.
    private var helloDue = true
    /// The next HELLO carries the take flag (a person pressed Take Control).
    private var takeNext = false
    /// Held control since the last connect or take: IN_USE then means displaced, not in use.
    private var everHeld = false
    private var holding = false
    /// The carrier reported its path gone; cleared when it opens again.
    private var carrierDown = false
    private var running = false
    private var seq: UInt16
    private var queue: [Pending] = []
    private var inFlight: InFlight?
    private var resendTimer: DispatchSourceTimer?
    private var polls: [Pending] = []
    private var pollInFlight: InFlight?
    private var pollTimer: DispatchSourceTimer?
    private var droppedPolls = 0
    private var pollHoldUntil: Date?
    private var staleCount = 0
    private var livenessTimer: DispatchSourceTimer?
    private var lastReply: Date?
    private var startedAt = Date()
    private var sentCount = 0
    private var notificationHandler: ((Data) -> Void)?
    private var telemetryHandler: ((WiFiWire.Telemetry) -> Void)?
    private var claimHandler: (() -> Void)?
    /// Pushes prove the device alive for liveness, but are not replies: the
    /// device lapses a holder that sends no requests, so `needsHello` ignores them.
    private var lastPush: Date?
    private let livenessSubject = CurrentValueSubject<WiFiLiveness, Never>(.idle)
    private let accessSubject = CurrentValueSubject<WiFiAccessProblem?, Never>(nil)

    convenience init(host: String, port: UInt16 = WiFiTuning.defaultPort, token: Data,
                     identity: WiFiClientIdentity? = nil, tuning: UDPControlTuning = UDPControlTuning()) {
        self.init(carrier: UDPCarrier(host: host, port: port), host: host, port: port, token: token,
                  identity: identity, tuning: tuning)
    }

    init(carrier: ControlCarrier, host: String = "", port: UInt16 = 0, token: Data,
         identity: WiFiClientIdentity? = nil, tuning: UDPControlTuning = UDPControlTuning()) {
        self.carrier = carrier
        self.host = host
        self.port = port
        self.token = token
        self.identity = identity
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
        carrier.close()
        resendTimer?.cancel()
        pollTimer?.cancel()
        livenessTimer?.cancel()
    }

    // MARK: Lifecycle

    /// Open the socket.  Returns true when it was not already running.
    @discardableResult
    func start() -> Bool {
        onQueue {
            guard !running else { return false }
            locked { running = true; lastReply = nil; lastPush = nil }
            startedAt = Date()
            carrierDown = false
            carrier.open(on: q, events: ControlCarrierEvents(
                opened: { [weak self] in self?.carrierOpened() },
                received: { [weak self] in self?.handle($0) },
                lost: { [weak self] in self?.carrierLost() }))
            startLivenessTimer()
            evaluateLiveness()
            return true
        }
    }

    /// Close the socket and answer everything outstanding NO_DEVICE.  While
    /// holding control it says BYE first, so the next client needs no takeover;
    /// `releaseWait` blocks that long for the BYE to leave (app quit).
    func stop(releaseWait: TimeInterval = 0) {
        let sent = DispatchSemaphore(value: 0)
        let waiting: Bool = onQueue {
            guard running else { return false }
            locked { running = false }
            let byeSent = sendBye(then: { sent.signal() })
            livenessTimer?.cancel()
            livenessTimer = nil
            failAll(.noDevice)
            livenessSubject.send(.idle)
            return byeSent
        }
        if waiting, releaseWait > 0, DispatchQueue.getSpecific(key: qKey) != true {
            _ = sent.wait(timeout: .now() + releaseWait)
        }
    }

    /// BYE straight onto the socket, once, unacknowledged: a lost one only
    /// costs the next client the 10 s lapse, and firmware without BYE drops it.
    /// The socket closes once it has gone.  Engine queue only.
    private func sendBye(then done: @escaping () -> Void) -> Bool {
        let wasHolding = holding
        locked { holding = false }
        guard wasHolding, identity != nil, !carrierDown else { carrier.close(); return false }
        seq &+= 1
        let bye = WiFiWire.Request(type: .bye, seq: seq, token: token).encode()
        locked { sentCount += 1 }
        carrier.sendFinal(bye, then: done)
        return true
    }

    /// A person pressed Take Control: clear a displacement and make the next
    /// HELLO carry the take flag.  Nothing is sent until a request is.
    func takeControl() {
        onQueue {
            if accessProblem?.isHeldElsewhere == true { accessSubject.send(nil) }
            takeNext = true
            helloDue = true
            everHeld = false
        }
    }

    /// A person picked the device again: one more plain HELLO is allowed, so a
    /// device that became free connects and a held one reports IN_USE again.
    func prepareToConnect() {
        onQueue {
            if accessProblem?.isHeldElsewhere == true { accessSubject.send(nil) }
            takeNext = false
            helloDue = true
            everHeld = false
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

    /// Queue one request.  `completion` runs once, on the engine's queue.  Only
    /// a GET may be disposable; anything else is sent reliably.
    func send(_ type: WiFiWire.PacketType, bRequest: UInt8 = 0, wValue: UInt16 = 0, wIndex: UInt16 = 0,
              wLength: UInt16 = 0, payload: Data = Data(), delivery: UDPDelivery = .reliable,
              completion: @escaping (Result<UDPControlReply, LinkStatus>) -> Void) {
        var p = Pending(type: type, bRequest: bRequest, wValue: wValue, wIndex: wIndex, wLength: wLength,
                        payload: payload, completion: completion)
        p.delivery = type == .get ? delivery : .reliable
        q.async {
            // After AUTH the device mutes bad-token replies, and after IN_USE this
            // Mac is not the controller: nothing more is sent until a person acts.
            guard self.running, !self.carrierDown, self.accessProblem?.isTerminal != true else {
                completion(.failure(.noDevice))
                return
            }
            if p.delivery == .disposable {
                self.polls.append(p)
                self.pumpPoll()
            } else {
                self.queue.append(p)
                self.pump()
            }
        }
    }

    /// The disposable lane.  A poll never says HELLO itself: while one is due
    /// the polls are dropped and the reliable lane is given a HELLO to send.
    private func pumpPoll() {
        guard pollInFlight == nil, running, !polls.isEmpty else { return }
        if let until = pollHoldUntil, Date() < until { return }
        // One on the air: a waiting reliable request goes first.
        if tuning.singleFlight, inFlight != nil || !queue.isEmpty { return }
        if identity != nil, needsHello {
            let helloQueued = inFlight?.pending.type == .hello || queue.contains { $0.type == .hello }
            if !helloQueued {
                queue.append(Pending(type: .hello, bRequest: 0, wValue: 0, wIndex: 0, wLength: 0,
                                     payload: Data(), completion: { _ in }))
                pump()
            }
            let dropped = polls
            polls.removeAll()
            locked { droppedPolls += dropped.count }
            dropped.forEach { $0.completion(.failure(.timeout)) }
            return
        }
        let p = polls.removeFirst()
        seq &+= 1
        let datagram = WiFiWire.Request(type: p.type, seq: seq, token: token, bRequest: p.bRequest,
                                        wValue: p.wValue, wIndex: p.wIndex, wLength: p.wLength).encode()
        pollInFlight = InFlight(pending: p, seq: seq, datagram: datagram, sends: 1)
        locked { sentCount += 1 }
        carrier.send(datagram)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + tuning.pollDeadline)
        let sent = seq
        t.setEventHandler { [weak self] in
            guard let self, self.pollInFlight?.seq == sent else { return }
            self.locked { self.droppedPolls += 1 }
            self.finishPoll(.failure(.timeout))
        }
        pollTimer?.cancel()
        pollTimer = t
        t.resume()
    }

    private func finishPoll(_ result: Result<UDPControlReply, LinkStatus>) {
        guard let f = pollInFlight else { return }
        pollTimer?.cancel()
        pollTimer = nil
        pollInFlight = nil
        f.pending.completion(result)
        pump()
        pumpPoll()
    }

    private func pump() {
        guard inFlight == nil, running, !queue.isEmpty else { return }
        if tuning.singleFlight, pollInFlight != nil { return }
        if identity != nil, needsHello, let first = queue.first, first.type != .hello, first.type != .bye {
            queue.insert(guardHello(), at: 0)
        }
        var p = queue.removeFirst()
        if p.type == .hello {
            p.claims = needsHello || takeNext || !locked({ holding })
        }
        if p.type == .hello, let identity {
            p.payload = WiFiWire.helloPayload(clientID: identity.clientID, name: identity.name, take: takeNext)
            p.wLength = UInt16(p.payload.count)
        }
        seq &+= 1
        let datagram = WiFiWire.Request(type: p.type, seq: seq, token: token, bRequest: p.bRequest,
                                        wValue: p.wValue, wIndex: p.wIndex, wLength: p.wLength,
                                        payload: p.payload).encode()
        inFlight = InFlight(pending: p, seq: seq, datagram: datagram, sends: 0)
        transmit()
    }

    /// A HELLO is due on a new socket and after a silence the device may have
    /// lapsed us in; without it a GET from a new port would meet IN_USE, or claim
    /// control anonymously when free.
    private var needsHello: Bool {
        if helloDue { return true }
        guard let last = locked({ lastReply }) else { return true }
        return Date().timeIntervalSince(last) >= tuning.reclaimAfter
    }

    private func guardHello() -> Pending {
        Pending(type: .hello, bRequest: 0, wValue: 0, wIndex: 0, wLength: 0, payload: Data(),
                completion: { [weak self] result in
                    guard let self, case .failure(let status) = result, !self.queue.isEmpty else { return }
                    // The device did not answer the HELLO: the request it guarded fails the same way.
                    self.queue.removeFirst().completion(.failure(status))
                }, guardHello: true)
    }

    /// The device refused this Mac for good: answer everything, go offline.
    private func becomeTerminal(_ problem: WiFiAccessProblem) {
        Self.log.notice("control \(self.logName, privacy: .public): refused, \(String(describing: problem), privacy: .public)")
        locked { holding = false }
        takeNext = false
        accessSubject.send(problem)
        livenessSubject.send(.offline)
        failAll(.noDevice)
    }

    private func transmit() {
        guard var f = inFlight else { return }
        f.sends += 1
        inFlight = f
        locked { sentCount += 1 }
        carrier.send(f.datagram)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + tuning.resendSchedule[min(f.sends, tuning.resendSchedule.count) - 1])
        let seq = f.seq
        t.setEventHandler { [weak self] in self?.resendDue(seq: seq) }
        resendTimer?.cancel()
        resendTimer = t
        t.resume()
    }

    private func resendDue(seq: UInt16) {
        guard let f = inFlight, f.seq == seq else { return }
        if f.sends < tuning.resendSchedule.count {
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
        let starved = polls.first.map { Date().timeIntervalSince($0.queuedAt) >= tuning.pollDeadline } ?? false
        if tuning.singleFlight, tuning.pollHoldAfterReliable > 0, !starved {
            pollHoldUntil = Date().addingTimeInterval(tuning.pollHoldAfterReliable)
            q.asyncAfter(deadline: .now() + tuning.pollHoldAfterReliable) { [weak self] in self?.pumpPoll() }
        }
        f.pending.completion(result)
        pump()
        pumpPoll()
    }

    private func failAll(_ status: LinkStatus) {
        resendTimer?.cancel()
        resendTimer = nil
        pollTimer?.cancel()
        pollTimer = nil
        let waiting = (inFlight.map { [$0.pending] } ?? []) + queue
            + (pollInFlight.map { [$0.pending] } ?? []) + polls
        inFlight = nil
        queue.removeAll()
        pollInFlight = nil
        polls.removeAll()
        waiting.forEach { $0.completion(.failure(status)) }
    }

    // MARK: Carrier

    /// A new path: the device may not know this Mac on it.  A request queued
    /// while the path was down goes out now.
    private func carrierOpened() {
        guard running else { return }
        carrierDown = false
        helloDue = true
        if inFlight != nil { transmit() }
        pumpPoll()
    }

    /// The path is gone (a BLE disconnect): answer everything and read offline
    /// at once, rather than after `offlineAfter` of silence.
    private func carrierLost() {
        guard running else { return }
        carrierDown = true
        locked { holding = false }
        helloDue = true
        failAll(.noDevice)
        evaluateLiveness()
    }

    private func handle(_ data: Data) {
        guard running, let datagram = WiFiWire.decode(data) else { return }
        switch datagram {
        case .notification(let packet):
            guard packet.first == 0x02 else { return }
            locked { notificationHandler }?(packet)
        case .telemetry(let t):
            guard locked({ holding }), accessProblem == nil else { return }
            locked { lastPush = Date() }
            locked { telemetryHandler }?(t)
        case .controlTaken(let name):
            // A notice racing this Mac's own take is from before it.
            let taking = inFlight.map { $0.pending.type == .hello && takeNext } ?? false
            guard locked({ holding }), !taking else { return }
            becomeTerminal(.controlTaken(by: name))
        case .reply(let r):
            // Seqs are never reused across requests, so a late reply to a dropped
            // poll matches nothing and cannot answer a later request.
            let lane: UDPDelivery
            let f: InFlight
            if let x = inFlight, r.seq == x.seq, r.type == x.pending.type {
                lane = .reliable; f = x
            } else if let x = pollInFlight, r.seq == x.seq, r.type == x.pending.type {
                lane = .disposable; f = x
            } else {
                locked { staleCount += 1 }
                return
            }
            switch WiFiWire.AccessStatus(rawValue: r.status) {
            case .auth?:
                becomeTerminal(token.allSatisfy { $0 == 0 } ? .openModeOff : .tokenRejected)
                return
            case .disabled?:
                if accessProblem != .controlDisabled {
                    Self.log.notice("control \(self.logName, privacy: .public): control is off on the device")
                }
                accessSubject.send(.controlDisabled)
                livenessSubject.send(.offline)
            case .inUse?:
                // Only a HELLO's IN_USE names the holder.
                let name = r.type == .hello ? WiFiWire.holderName([UInt8](r.payload)) : nil
                becomeTerminal(everHeld ? .controlTaken(by: name) : .inUse(holder: name))
                return
            case nil:
                if accessProblem == .controlDisabled { accessSubject.send(nil) }
                locked { lastReply = Date() }
                if r.type == .hello, r.status == 0 {
                    helloDue = false
                    takeNext = false
                    everHeld = true
                    locked { holding = true }
                    if f.pending.claims { locked { claimHandler }?() }
                }
                evaluateLiveness()
            }
            let reply = UDPControlReply(status: r.status, payload: r.payload, sends: f.sends)
            if lane == .reliable { finish(.success(reply)) } else { finishPoll(.success(reply)) }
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
        if accessProblem != nil || carrierDown {
            livenessSubject.send(.offline)
            return
        }
        let now = Date()
        let next: WiFiLiveness
        let heard = locked { [lastReply, lastPush].compactMap { $0 }.max() }
        if let last = heard {
            let age = now.timeIntervalSince(last)
            next = age < tuning.degradedAfter ? .online : age < tuning.offlineAfter ? .degraded : .offline
        } else {
            next = now.timeIntervalSince(startedAt) < tuning.offlineAfter ? .idle : .offline
        }
        if livenessSubject.value != next { livenessSubject.send(next) }
    }
}
