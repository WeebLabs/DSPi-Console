//
//  WiFiTelemetry.swift
//  DSPi Console
//
//  Telemetry push over Wi-Fi: one RADIO.TELEMETRY subscription per held
//  link, and a cache of the latest push that answers the display polls it
//  covers.  Each section is byte for byte the GET reply it replaces, so the
//  pollers and their decoders run unchanged.  Wire format and lifetime:
//  firmware current_architecture.md "Telemetry push".
//

import Foundation

final class WiFiTelemetry {
    /// One display read: a command and its wValue (the channel for RTA_BANDS).
    struct Key: Hashable {
        var command: VendorCommand
        var value: UInt16
    }

    /// Section id per command, as the firmware numbers them.
    static let sectionOf: [VendorCommand: UInt8] = [
        VC.MEAS.LEVELS: 1, VC.MEAS.RTA_BANDS: 2, VC.MEAS.RTA_STATUS: 3, VC.DYN.LIMITER_METERS: 4,
        VC.FX.SUBHARM_METER: 5, VC.FX.UPMIX_STATUS: 6, VC.SYS.SYSTEM_STATUS: 7, VC.MEAS.SIGGEN_STATUS: 8,
    ]
    static let commandOf: [UInt8: VendorCommand] = Dictionary(uniqueKeysWithValues: sectionOf.map { ($1, $0) })
    /// Status reads polled at 0.3 s or slower ride the slow divider.
    static let slowSections: UInt16 = 1 << 3 | 1 << 7 | 1 << 8
    static let rtaSection: UInt8 = 2
    static let rtaStatusSection: UInt8 = 3

    /// The RADIO.TELEMETRY SET payload.
    struct Subscription: Equatable {
        var intervalMs: UInt16
        var sectionMask: UInt16
        var rtaChannelMask: UInt16
        var slowMask: UInt16
        var slowDivider: UInt8

        static let off = Subscription(intervalMs: 0, sectionMask: 0, rtaChannelMask: 0, slowMask: 0, slowDivider: 0)

        func encode() -> Data {
            var d = Data()
            for v in [intervalMs, sectionMask, rtaChannelMask, slowMask] {
                d.append(UInt8(truncatingIfNeeded: v))
                d.append(UInt8(truncatingIfNeeded: v >> 8))
            }
            d.append(slowDivider)
            d.append(0)
            return d
        }
    }

    /// Within one epoch the sequence only moves forward; a repeat or a step
    /// back is a duplicate or a late datagram.  u16 wrap aware.
    struct Sequencer {
        private var last: UInt16?

        mutating func reset() { last = nil }

        /// The device's next sequence (GET bytes 12-13) is behind what was taken:
        /// it restarted at 0 under an epoch value that happens to match.
        func restarted(deviceNext next: UInt16) -> Bool {
            guard let l = last else { return false }
            // Strictly behind: a push sent after the GET may already have been taken.
            return Int16(bitPattern: next &- l) < 0
        }

        mutating func accept(seq: UInt16) -> Bool {
            if let l = last, Int16(bitPattern: seq &- l) <= 0 { return false }
            last = seq
            return true
        }
    }

    /// Which subscription's datagrams are taken.  The epoch is a u8 that wraps,
    /// so it is never compared for order: it is learned from an anchor instead.
    enum EpochState: Equatable {
        /// No subscription of ours: every push is dropped.
        case none
        /// A new subscription's SET is unanswered: anything arriving is older.
        case awaitingReply
        /// Answered: the first push after the reply names the epoch, which the
        /// RADIO.TELEMETRY GET that follows confirms or corrects.
        case awaitingFirst
        case known(UInt8)
    }

    struct Stats: Equatable {
        var pushes = 0
        /// Duplicate or out-of-order datagrams dropped within the epoch.
        var stale = 0
        /// Datagrams of another epoch (an earlier subscription) dropped.
        var otherEpoch = 0
        /// Times the GET showed the device under another epoch than assumed.
        var epochCorrections = 0
        /// Display polls answered from a push instead of the network.
        var served = 0
        var subscribes = 0
        var unsubscribes = 0
        var failures = 0
        /// Subscriptions that went quiet and fell back to polling.
        var stalls = 0
    }

    private struct Demand {
        var last: Date
        var period: TimeInterval?
    }

    private struct Entry {
        var payload: Data
        var at: Date
    }

    private weak var engine: UDPControlLink?
    private let tuning: UDPControlTuning
    private let generation: () -> UInt64
    private let queue = DispatchQueue(label: "dspi.wifi.telemetry")
    private let lock = NSLock()

    // Under `lock`.
    private var demand: [Key: Demand] = [:]
    private var cache: [Key: Entry] = [:]
    private var sequencer = Sequencer()
    private var epochState = EpochState.none
    /// The last part 0 taken, to tell whether a refresh carried any band frame.
    private var lastPart0: (seq: UInt16, hadBands: Bool)?
    private var lastPush: Date?
    private var gen: UInt64?
    /// RADIO.TELEMETRY in the board's SYS.PAGE_COMMANDS; nil until read.
    private var supported: Bool?
    private var busy = false
    /// What the device holds for us as far as we know; nil means nothing.
    private var active: Subscription?
    private var subscribedAt: Date?
    private var lastSetAt: Date?
    private var failures = 0
    private var retryAt = Date.distantPast
    private var timer: DispatchSourceTimer?
    private var counters = Stats()

    init(engine: UDPControlLink, tuning: UDPControlTuning, generation: @escaping () -> UInt64) {
        self.engine = engine
        self.tuning = tuning
        self.generation = generation
    }

    deinit { timer?.cancel() }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var stats: Stats { locked { counters } }
    var subscription: Subscription? { locked { active } }
    var epoch: EpochState { locked { epochState } }
    /// Pushes are arriving for the current subscription.
    var isFlowing: Bool {
        guard engine?.holdsControl == true else { return false }
        return locked { liveLocked(Date()) }
    }

    // MARK: Display polls

    /// The latest pushed reply for a display poll, or nil to poll the device.
    /// Every call counts as demand, so the subscription follows what is read.
    func serve(_ command: VendorCommand, value: UInt16, length: UInt16) -> Data? {
        guard tuning.telemetryEnabled, let section = Self.sectionOf[command],
              section != Self.rtaSection || value < 16 else { return nil }
        let key = Key(command: command, value: value)
        let now = Date()
        // A displaced or released link never answers from what it was sent before.
        let holding = engine?.holdsControl == true
        let (payload, isNew): (Data?, Bool) = locked {
            let before = demand[key]
            demand[key] = Demand(last: now, period: before.map { now.timeIntervalSince($0.last) })
            let isNew = before.map { !wantedLocked($0, now: now) } ?? true
            guard holding, liveLocked(now), let e = cache[key], now.timeIntervalSince(e.at) < maxAge(section) else {
                return (nil, isNew)
            }
            counters.served += 1
            return (length > 0 ? e.payload.prefix(Int(length)) : e.payload, isNew)
        }
        if isNew { kick() }
        return payload
    }

    private func liveLocked(_ now: Date) -> Bool {
        guard active != nil, let p = lastPush else { return false }
        return now.timeIntervalSince(p) < tuning.telemetryStallAfter
    }

    private func maxAge(_ section: UInt8) -> TimeInterval {
        let slow = Self.slowSections & (1 << section) != 0
        return tuning.telemetryStallAfter
            + (slow ? tuning.telemetryInterval * Double(tuning.telemetrySlowDivider) : 0)
    }

    /// A read keeps its section wanted for three of its periods, at least 1 s.
    private func wantedLocked(_ d: Demand, now: Date) -> Bool {
        let window = max(1.0, min(10, 3 * (d.period ?? 1)))
        return now.timeIntervalSince(d.last) < window
    }

    // MARK: Pushes

    /// A push from the engine's queue.
    func receive(_ t: WiFiWire.Telemetry) {
        guard tuning.telemetryEnabled else { return }
        let now = Date()
        locked {
            switch epochState {
            case .none, .awaitingReply:
                counters.otherEpoch += 1
                return
            case .awaitingFirst:
                epochState = .known(t.epoch)
                sequencer.reset()
                lastPart0 = nil
            case .known(let e):
                guard t.epoch == e else { counters.otherEpoch += 1; return }
            }
            guard sequencer.accept(seq: t.seq) else { counters.stale += 1; return }
            counters.pushes += 1
            lastPush = now
            failures = 0
            var hasBands = false, hasStatus = false
            for s in t.sections {
                guard let command = Self.commandOf[s.id] else { continue }
                var value: UInt16 = 0
                if s.id == Self.rtaSection {
                    // An RtaBandFrame names its channel in byte 1.
                    guard s.payload.count >= 2 else { continue }
                    value = UInt16(s.payload[s.payload.startIndex + 1])
                    hasBands = true
                }
                if s.id == Self.rtaStatusSection { hasStatus = true }
                cache[Key(command: command, value: value)] = Entry(payload: s.payload, at: now)
            }
            noteAnalyserLocked(t, hasBands: hasBands, hasStatus: hasStatus)
        }
    }

    /// The device leaves section 2 out while the analyser is idle, so a band
    /// read must reach the device as a GET, which arms it exactly as polling
    /// did.  Section 3 follows every section 2 of its refresh, so a refresh
    /// that reaches it with no band frame says idle: the band copies go at once.
    private func noteAnalyserLocked(_ t: WiFiWire.Telemetry, hasBands: Bool, hasStatus: Bool) {
        if t.part == 0 { lastPart0 = (t.seq, hasBands) }
        guard hasStatus, let a = active, a.sectionMask & (1 << Self.rtaSection) != 0 else { return }
        var bands = hasBands
        if t.part == 1 {
            // Without its part 0 the refresh is not known whole.
            guard let p0 = lastPart0, p0.seq == t.seq &- 1 else { return }
            bands = bands || p0.hadBands
        }
        if !bands { cache = cache.filter { $0.key.command != VC.MEAS.RTA_BANDS } }
    }

    /// The device counts us as a new holder, which starts unsubscribed.
    func claimed() {
        locked { forgetSubscriptionLocked() }
        kick()
    }

    /// The link stopped: nothing is subscribed and nothing cached.
    func reset() {
        locked {
            forgetSubscriptionLocked()
            demand.removeAll()
            supported = nil
            timer?.cancel()
            timer = nil
        }
    }

    private func forgetSubscriptionLocked() {
        active = nil
        subscribedAt = nil
        lastPush = nil
        cache.removeAll()
        sequencer.reset()
        epochState = .none
        lastPart0 = nil
        failures = 0
        retryAt = .distantPast
    }

    // MARK: Subscription

    private func kick() {
        locked {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + tuning.telemetryEvaluateInterval, repeating: tuning.telemetryEvaluateInterval)
            t.setEventHandler { [weak self] in self?.evaluate() }
            timer = t
            t.resume()
        }
        queue.async { [weak self] in self?.evaluate() }
    }

    private enum Action {
        case none
        case readCapability
        case send(Subscription, fresh: Bool)
    }

    private func evaluate() {
        guard let engine else { return }
        let now = Date()
        let g = generation()
        let holding = engine.isRunning && engine.holdsControl && engine.accessProblem == nil
        let action: Action = locked {
            if gen != g {
                gen = g
                forgetSubscriptionLocked()
                supported = nil
            }
            demand = demand.filter { wantedLocked($0.value, now: now) }
            guard holding else {
                // Any holder change already ended it on the device.
                if active != nil { forgetSubscriptionLocked() }
                return .none
            }
            guard !busy, supported != false, now >= retryAt else { return .none }
            let want = desiredLocked()
            guard let want else {
                if active != nil {
                    busy = true
                    return .send(.off, fresh: false)
                }
                return .none
            }
            guard supported == true else {
                busy = true
                return .readCapability
            }
            if active == nil || active != want {
                busy = true
                return .send(want, fresh: active == nil)
            }
            let quietSince = [lastPush, subscribedAt].compactMap { $0 }.max() ?? now
            if now.timeIntervalSince(quietSince) >= tuning.telemetryStallAfter {
                counters.stalls += 1
                backOffLocked(now)
                active = nil
                return .none
            }
            if now.timeIntervalSince(lastSetAt ?? .distantPast) >= tuning.telemetryKeepalive {
                busy = true
                return .send(want, fresh: false)
            }
            return .none
        }
        switch action {
        case .none: break
        case .readCapability: readCapability(engine)
        case .send(let sub, let fresh): send(sub, fresh: fresh, engine)
        }
    }

    /// The sections and channels read lately, nil when none.
    private func desiredLocked() -> Subscription? {
        var mask: UInt16 = 0, rta: UInt16 = 0
        for key in demand.keys {
            guard let s = Self.sectionOf[key.command] else { continue }
            mask |= 1 << s
            if s == Self.rtaSection { rta |= 1 << key.value }
        }
        guard mask != 0 else { return nil }
        let slow = mask & Self.slowSections
        let ms = UInt16(max(33, min(5000, (tuning.telemetryInterval * 1000).rounded())))
        return Subscription(intervalMs: ms, sectionMask: mask, rtaChannelMask: rta, slowMask: slow,
                            slowDivider: slow == 0 ? 0 : tuning.telemetrySlowDivider)
    }

    private func backOffLocked(_ now: Date) {
        let steps = tuning.telemetryRetryBackoff
        let wait = steps.isEmpty ? 1 : steps[min(failures, steps.count - 1)]
        failures += 1
        retryAt = now.addingTimeInterval(wait)
    }

    private func readCapability(_ engine: UDPControlLink) {
        let cmd = VC.SYS.PAGE_COMMANDS
        let page = VC.RADIO.TELEMETRY.page
        engine.send(.get, bRequest: cmd.number, wValue: UInt16(page), wIndex: WiFiWire.wireIndex(cmd.usbIndex),
                    wLength: 64) { [weak self] result in
            guard let self else { return }
            self.locked {
                self.busy = false
                var set = DeviceCommandSet()
                switch result {
                case .success(let r) where r.status == 0:
                    set.record(page: page, bitmap: r.payload)
                    self.supported = set.implements(VC.RADIO.TELEMETRY, set: true) ?? false
                case .success(let r) where [.vcAddress, .vcUnknown].contains(WiFiWire.linkStatus(r.status)):
                    self.supported = false
                default:
                    self.backOffLocked(Date())
                }
            }
            if self.locked({ self.supported == true }) { self.queue.async { self.evaluate() } }
        }
    }

    private func send(_ sub: Subscription, fresh: Bool, _ engine: UDPControlLink) {
        let cmd = VC.RADIO.TELEMETRY
        let payload = sub.encode()
        // A new subscription starts a new epoch; nothing is taken until it is answered.
        if fresh { locked { epochState = .awaitingReply } }
        engine.send(.set, bRequest: cmd.number, wIndex: WiFiWire.wireIndex(cmd.usbIndex),
                    wLength: UInt16(payload.count), payload: payload) { [weak self] result in
            guard let self else { return }
            let now = Date()
            self.locked {
                self.busy = false
                self.lastSetAt = now
                let status: LinkStatus
                switch result {
                case .success(let r): status = WiFiWire.linkStatus(r.status)
                case .failure(let s): status = s
                }
                switch status {
                case .ok:
                    if sub == .off {
                        self.active = nil
                        self.epochState = .none
                        self.counters.unsubscribes += 1
                        return
                    }
                    if self.active == nil { self.subscribedAt = now }
                    self.active = sub
                    self.counters.subscribes += 1
                    if self.epochState == .awaitingReply { self.epochState = .awaitingFirst }
                case .vcUnknown, .vcDirection, .vcAddress, .vcBlocked, .unsupported:
                    // This board cannot push to us: poll for the rest of the connection.
                    self.supported = false
                    self.active = nil
                default:
                    self.counters.failures += 1
                    // A lost unsubscribe is retried; a lost subscribe starts over.
                    if sub != .off { self.active = nil }
                    self.backOffLocked(now)
                }
            }
            if sub != .off, self.locked({ self.active == sub }) { self.readEpoch(engine) }
        }
    }

    /// After every subscribing SET: the GET's epoch (byte 11) is the device's
    /// own word.  It also catches a subscription the device restarted unseen,
    /// such as a keepalive SET that met a rebooted device.
    private func readEpoch(_ engine: UDPControlLink) {
        let cmd = VC.RADIO.TELEMETRY
        engine.send(.get, bRequest: cmd.number, wIndex: WiFiWire.wireIndex(cmd.usbIndex),
                    wLength: 24) { [weak self] result in
            guard let self, case .success(let r) = result, r.status == 0, r.payload.count >= 12 else { return }
            let b = [UInt8](r.payload)
            let flags = b[0], e = b[11]
            let next = b.count >= 14 ? UInt16(b[12]) | UInt16(b[13]) << 8 : nil
            self.locked {
                guard self.active != nil else { return }
                guard flags & 1 != 0 else {
                    // Ended between the SET and this read: subscribe again.
                    self.forgetSubscriptionLocked()
                    return
                }
                if self.epochState != .known(e) || next.map({ self.sequencer.restarted(deviceNext: $0) }) == true {
                    if case .known = self.epochState { self.counters.epochCorrections += 1 }
                    self.epochState = .known(e)
                    self.sequencer.reset()
                    self.lastPart0 = nil
                    self.cache.removeAll()
                }
            }
        }
    }
}
