//
//  CommandRouter.swift
//  DSPi Console
//
//  Serialises tunnelled vendor commands per device across every session,
//  enforces role authorization and exclusive locks, caps in-flight work per
//  session, times the device out, and attributes each completed SET to the
//  session that issued it so notifications can be de-echoed.  Pure logic over
//  a HubDevice; no sockets, no IOKit.  See dspi_link_protocol_spec.md section
//  8.2 and networking_plan.md Phase 2.
//

import Foundation
import os

/// What the caller must know about a session to route its command.  The hub
/// supplies the live role (it can change mid-session) and the session id.
struct RouterSession {
    let id: LinkSessionID
    var role: LinkRole
    /// The local UI issues fire-and-forget writes in bursts (a preset apply is
    /// dozens) and cannot retry a rejection, so it is never capped.  Remote
    /// sessions are, since they can and must retry RATE_LIMITED.
    var exemptFromInflightCap: Bool = false
    /// A session across the network.  Its requests cannot say which GETs are
    /// polls, so the router treats its display-telemetry reads as polls.
    var isRemote: Bool = false
}

/// Outcome of a completed command plus the attribution the notify relay needs.
struct RoutedResult {
    let response: LinkCmdResponse
    /// The session a successful SET should be attributed to for echo
    /// suppression, or 0 for a GET, a failure, or a command that changes
    /// nothing observable.
    let attributedTo: LinkSessionID
}

final class CommandRouter {
    /// Per-device serial queue: commands for one device run in submission
    /// order across all sessions; different devices run concurrently.
    private let handle: UInt8
    private weak var device: HubDevice?
    private let policy: LinkPolicy
    private let queue: DispatchQueue

    /// Live lock holder for this device, or nil.  Guarded by `stateLock`.
    private var lockHolder: LinkSessionID?
    private var lockDeadline: Date?
    /// In-flight command count per session, for the max-inflight cap.
    private var inflight: [LinkSessionID: Int] = [:]
    /// Recent writers in dispatch order, for notification attribution.  Each
    /// record is appended before its device call runs (commands are serialised
    /// per device, so the resulting notification cannot arrive first) and is
    /// consumed by the next host-sourced notification, oldest first.  A queue
    /// rather than "latest writer" so that B's write landing before A's
    /// notification is read does not steal A's attribution.  Best effort: the
    /// firmware coalesces repeated writes to one parameter, so the queue can
    /// run ahead; expired entries are dropped.
    private struct WriterEntry {
        let token: UInt64
        let session: LinkSessionID
        let command: UInt16
        let param: UInt32
        let at: Date
    }

    /// Which parameter a write targets, so repeats merge exactly where the
    /// firmware coalesces.  Every paged command carries its address in
    /// wValue (FILTER.BAND included), so the address is the key.
    static func parameterKey(_ request: LinkCmdRequest) -> UInt32 {
        UInt32(request.wValue)
    }
    private var recentWriters: [WriterEntry] = []

    /// Repeated value writes from one session to one parameter: only the newest
    /// waiting one reaches the device (see `coalescesRepeats`).  Guarded by `stateLock`.
    private struct WriteKey: Hashable {
        let session: LinkSessionID
        let command: UInt16
        let address: UInt16
    }
    private var newestWaiting: [WriteKey: UInt64] = [:]
    /// Completions of superseded writes, answered with the write that replaced them.
    private var heldCompletions: [WriteKey: [(tag: UInt16, completion: (RoutedResult) -> Void)]] = [:]
    private var nextWriteToken: UInt64 = 0
    /// Commands queued and not yet started, for the queue log line.
    private var waiting = 0
    private var window = QueueWindow()
    private var nextWriterToken: UInt64 = 0
    /// Set by `shutdown()`: every command still queued, and any submitted
    /// later, answers NO_DEVICE without touching the device.
    private var isShutDown = false
    private let stateLock = NSLock()

    /// Last time each session read analyser bands or bins or sent RTA START
    /// (spec 7.15).  STOP is per session: it reaches the device only when no
    /// other session watched within `rtaWatchWindow`.  Guarded by `stateLock`.
    private var rtaWatchers: [LinkSessionID: Date] = [:]
    /// The firmware's own idle timeout, so a swallowed STOP never keeps the
    /// analyser running longer than an unread one would.
    static let rtaWatchWindow: TimeInterval = 5.0
    static let rtaWatchCodes: Set<UInt16> = [VC.MEAS.RTA_BANDS.id, VC.MEAS.RTA_BINS.id, VC.MEAS.RTA_BANDS_ALL.id]
    /// Whether a session other than the given one holds a poll subscription
    /// for one of the codes.  Scheduler polls bypass the router, so the hub
    /// wires this to its PollScheduler.
    var otherSessionPolls: ((_ commands: Set<UInt16>, _ excluding: LinkSessionID) -> Bool)?
    /// Injected so tests can age a watcher past the window without sleeping.
    var now: () -> Date = Date.init

    /// How long to wait for the device before giving up.  Bulk gets longer.
    /// Over Wi-Fi it must outlast a reliable request's whole resend schedule.
    var commandTimeout: TimeInterval = 2.0
    var wifiCommandTimeout: TimeInterval = WiFiTuning.reliableBudget + 0.5
    var bleCommandTimeout: TimeInterval = BLETuning.reliableBudget + 0.5
    var bulkTimeout: TimeInterval = 5.0
    /// STORE.ALL_PARAMS over BLE: some 30 chunks of 256 bytes, one at a time, at about 60 ms each.
    var bleBulkTimeout: TimeInterval = 15.0
    var maxInflightPerSession: Int = 8

    /// A SET that only says "hold this value", so a newer one to the same command,
    /// address and session makes a waiting one pointless.  Pages of values only:
    /// structure, pins, storage, radio, measurement and diagnostics keep every write.
    static func coalescesRepeats(_ request: LinkCmdRequest) -> Bool {
        guard request.direction == .set, !request.payload.isEmpty,
              coalescingPages.contains(UInt8(truncatingIfNeeded: request.commandID >> 8))
                || coalescingLinkCommands.contains(request.commandID),
              let info = VendorCommandRegistry.info(for: VendorCommand(request.commandID)) else { return false }
        return info.flags.isDisjoint(with: [.bulk, .flash, .restart, .keepalive, .usbOnly, .setUsbOnly, .wiredOnly])
    }
    static let coalescingPages: Set<UInt8> = [VC.ROUTE.page, VC.FILTER.page, VC.DYN.page, VC.FX.page, VC.CS.page]
    /// The LINK page's values.  Its other commands edit the link table, where order matters.
    static let coalescingLinkCommands: Set<UInt16> = [VC.LINK.CHANNEL_GAIN.id, VC.LINK.CHANNEL_DELAY.id]

    /// Bulk commands (the registry's BULK flag) get the longer timeout and,
    /// for a full set or get, are the ones a lock is really meant to protect.
    private static func isBulk(_ request: LinkCmdRequest) -> Bool {
        VendorCommandRegistry.info(for: VendorCommand(request.commandID))?.flags.contains(.bulk) ?? false
    }

    init(handle: UInt8, device: HubDevice, policy: LinkPolicy) {
        self.handle = handle
        self.device = device
        self.policy = policy
        self.queue = DispatchQueue(label: "com.foxdac.link.router.\(handle)")
        self.execQueue = DispatchQueue(label: "com.foxdac.link.exec.\(handle)")
    }

    /// One persistent queue runs the blocking device call, off the router's
    /// ordering queue, so the timeout guard does not create a queue per
    /// command on the high-rate local poll path.
    private let execQueue: DispatchQueue

    /// Submit one command.  The completion runs on an arbitrary queue with the
    /// routed result.  Rejections (auth, lock, rate) complete synchronously
    /// before the device is ever touched, so they can overtake the session's
    /// earlier queued commands; LinkSessionHandler puts a remote session's
    /// replies back in the order it sent them (spec 8.2).
    func submit(_ request: LinkCmdRequest,
                session: RouterSession,
                completion answer: @escaping (RoutedResult) -> Void) {
        let completion: (RoutedResult) -> Void = { [weak self] result in
            self?.count(result.response.status)
            answer(result)
        }
        let direction: LinkCommandDirection = request.direction == .set ? .set : .get

        // 1. Authorization: the role must permit this command.  Fails safe:
        // an unclassified command is config, admin-only.
        guard policy.isAllowed(role: session.role, id: request.commandID, direction: direction) else {
            return completion(reject(request, .denied))
        }

        // 2. Lock: while another session holds the device, only that session's
        // commands run.  An expired lock is treated as released.
        stateLock.lock()
        if isShutDown {
            stateLock.unlock()
            return completion(reject(request, .noDevice))
        }
        if let holder = lockHolder, holder != session.id {
            if let dl = lockDeadline, dl < Date() {
                lockHolder = nil; lockDeadline = nil
            } else {
                stateLock.unlock()
                return completion(reject(request, .locked))
            }
        }

        // 3. In-flight cap per session (remote sessions only).
        let count = inflight[session.id, default: 0]
        if !session.exemptFromInflightCap, count >= maxInflightPerSession {
            stateLock.unlock()
            return completion(reject(request, .rateLimited))
        }
        inflight[session.id] = count + 1
        stateLock.unlock()

        let link = device?.info.link
        let onWiFi = link?.isWireless == true
        let timeout: TimeInterval
        switch (Self.isBulk(request), link) {
        case (true, .ble?): timeout = bleBulkTimeout
        case (true, _): timeout = bulkTimeout
        case (false, .ble?): timeout = bleCommandTimeout
        case (false, .wifi?): timeout = wifiCommandTimeout
        default: timeout = commandTimeout
        }

        // Over Wi-Fi a display poll skips the ordered queue: it must not wait
        // behind a reliable request's resends, nor hold up a SET behind it.
        if onWiFi, request.direction == .get,
           request.disposable || (session.isRemote && WiFiPollClass.isDisplayTelemetry(VendorCommand(request.commandID))) {
            return submitPoll(request, session: session, completion: completion)
        }

        // Bind the command to the attachment that is current now, as USBDevice
        // binds its own transfers: a switch (close/open) landing before the
        // queue reaches this command fails it instead of delivering it to the
        // board that replaced the one it was issued for.
        let gen = device?.generation

        let writeKey = Self.coalescesRepeats(request)
            ? WriteKey(session: session.id, command: request.commandID, address: request.wValue) : nil
        stateLock.lock()
        var writeToken: UInt64 = 0
        if let writeKey {
            writeToken = nextWriteToken
            nextWriteToken &+= 1
            if newestWaiting[writeKey] != nil { window.superseded += 1 }
            newestWaiting[writeKey] = writeToken
        }
        waiting += 1
        window.maxDepth = max(window.maxDepth, waiting)
        if request.direction == .set { window.writes += 1 }
        stateLock.unlock()

        // The block holds the router: a caller blocked on `completion` (the
        // local transport's synchronous GET) must hear back even if the hub has
        // already dropped the router, so a queued command can never be
        // discarded unanswered.
        queue.async {
            var superseded = false
            defer { if !superseded { self.endInflight(session.id) } }

            // A superseded write leaves its completion with the newest, and stays in
            // flight for the cap until the newest answers it with its own outcome.
            self.stateLock.lock()
            self.waiting -= 1
            var held: [(tag: UInt16, completion: (RoutedResult) -> Void)] = []
            if let writeKey {
                if self.newestWaiting[writeKey] != writeToken {
                    superseded = true
                    self.heldCompletions[writeKey, default: []].append((request.tag, { result in
                        self.endInflight(session.id)
                        completion(result)
                    }))
                    self.stateLock.unlock()
                    return
                }
                self.newestWaiting[writeKey] = nil
                held = self.heldCompletions.removeValue(forKey: writeKey) ?? []
            }
            self.stateLock.unlock()
            let completion: (RoutedResult) -> Void = held.isEmpty ? completion : { result in
                completion(result)
                let r = result.response
                for h in held {
                    h.completion(RoutedResult(response: LinkCmdResponse(tag: h.tag, status: r.status,
                                                                        rawStatus: r.rawStatus),
                                              attributedTo: 0))
                }
            }

            self.stateLock.lock(); let shutDown = self.isShutDown; self.stateLock.unlock()
            guard !shutDown, let device = self.device, device.isConnected, device.generation == gen else {
                return completion(self.reject(request, .noDevice))
            }

            // Decided here, in queue order, so a band read queued ahead of a
            // STOP counts as watching.
            if self.rtaStopIsSwallowed(request, session: session.id) {
                // MEAS.RTA_STOP is a zero-length SET, so its ACK carries nothing.
                return completion(RoutedResult(response: LinkCmdResponse(tag: request.tag, status: .ok),
                                               attributedTo: 0))
            }

            // Every SET is a write for attribution and every GET a read
            // (spec 1.3: firmware 1.1.7 has no write-as-reads).
            var writerToken: UInt64?
            var previousWriter: WriterEntry?
            if direction == .set {
                let param = Self.parameterKey(request)
                self.stateLock.lock()
                // A repeat of the same parameter by the same session is one entry,
                // merged in place wherever it sits, as the firmware coalesces into
                // any unsent ring slot; a drag alternating linked bands stays aligned.
                if let i = self.recentWriters.lastIndex(where: {
                    $0.session == session.id && $0.command == request.commandID && $0.param == param }) {
                    let last = self.recentWriters[i]
                    previousWriter = last
                    self.recentWriters[i] = WriterEntry(token: last.token, session: last.session,
                                                        command: last.command, param: last.param, at: Date())
                    writerToken = last.token
                } else {
                    let token = self.nextWriterToken; self.nextWriterToken &+= 1
                    self.recentWriters.append(WriterEntry(token: token, session: session.id,
                                                          command: request.commandID,
                                                          param: param, at: Date()))
                    if self.recentWriters.count > 64 { self.recentWriters.removeFirst() }
                    writerToken = token
                }
                self.stateLock.unlock()
            }
            let response = self.runWithTimeout(request, on: device, timeout: timeout)

            // Roll back only this write's attribution. A failed repeat must
            // preserve the earlier successful write and its original expiry.
            // If its notification already consumed the entry during execute,
            // leave it consumed rather than resurrecting it.
            if let token = writerToken, response.status != .ok {
                self.stateLock.lock()
                if let index = self.recentWriters.firstIndex(where: { $0.token == token }) {
                    if let previous = previousWriter {
                        self.recentWriters[index] = previous
                    } else {
                        self.recentWriters.remove(at: index)
                    }
                }
                self.stateLock.unlock()
            }

            // A device that was replaced while the command ran cannot have its
            // result attributed to this session; treat as a soft failure the
            // client will re-read past.
            guard device.generation == gen else {
                return completion(RoutedResult(response: LinkCmdResponse(tag: request.tag, status: .noDevice),
                                               attributedTo: 0))
            }

            let attributed: LinkSessionID =
                (request.direction == .set && response.status == .ok) ? session.id : 0
            completion(RoutedResult(response: response, attributedTo: attributed))
        }
    }

    private func endInflight(_ session: LinkSessionID) {
        stateLock.lock()
        inflight[session, default: 1] -= 1
        if inflight[session] == 0 { inflight[session] = nil }
        stateLock.unlock()
    }

    /// A display poll over Wi-Fi, on its own queue so it overtakes nothing it
    /// could disturb: GETs of telemetry change no state and need no ordering.
    private func submitPoll(_ request: LinkCmdRequest, session: RouterSession,
                            completion: @escaping (RoutedResult) -> Void) {
        let gen = device?.generation
        // Recorded now, as the ordered queue would, so a STOP sent later sees it.
        _ = rtaStopIsSwallowed(request, session: session.id)
        pollQueue.async {
            defer {
                self.stateLock.lock()
                self.inflight[session.id, default: 1] -= 1
                if self.inflight[session.id] == 0 { self.inflight[session.id] = nil }
                self.stateLock.unlock()
            }
            self.stateLock.lock(); let shutDown = self.isShutDown; self.stateLock.unlock()
            guard !shutDown, let device = self.device, device.isConnected, device.generation == gen else {
                return completion(self.reject(request, .noDevice))
            }
            let response = device.executePoll(request)
            guard device.generation == gen else {
                return completion(RoutedResult(response: LinkCmdResponse(tag: request.tag, status: .noDevice),
                                               attributedTo: 0))
            }
            completion(RoutedResult(response: response, attributedTo: 0))
        }
    }

    /// Display polls over Wi-Fi run here, beside the ordered queue.
    private let pollQueue = DispatchQueue(label: "com.foxdac.link.poll")

    /// Record analyser watching, and answer whether this request is an RTA
    /// STOP that must not reach the device because another session watches.
    /// Call on the router queue.
    private func rtaStopIsSwallowed(_ request: LinkCmdRequest, session: LinkSessionID) -> Bool {
        let id = request.commandID
        let isStart = id == VC.MEAS.RTA_START.id, isStop = id == VC.MEAS.RTA_STOP.id
        guard Self.rtaWatchCodes.contains(id) || isStart || isStop else { return false }
        let t = now()
        if !isStop {
            stateLock.lock(); rtaWatchers[session] = t; stateLock.unlock()
            return false
        }

        stateLock.lock()
        rtaWatchers[session] = nil
        rtaWatchers = rtaWatchers.filter { t.timeIntervalSince($0.value) <= Self.rtaWatchWindow }
        let othersWatching = !rtaWatchers.isEmpty
        stateLock.unlock()
        // Queried outside stateLock: the scheduler holds its own lock across
        // blocking device reads.
        return othersWatching || (otherSessionPolls?(Self.rtaWatchCodes, session) ?? false)
    }

    /// Run the blocking device call but do not let it wedge the queue past the
    /// timeout: the device call itself is bounded (USBDevice's control transfer
    /// has its own completion timeout), so this guards the pathological case by
    /// running the call on a helper and abandoning a late reply.
    private func runWithTimeout(_ request: LinkCmdRequest, on device: HubDevice,
                                timeout: TimeInterval) -> LinkCmdResponse {
        let sem = DispatchSemaphore(value: 0)
        var result: LinkCmdResponse?
        execQueue.async {
            let started = Date()
            let r = device.execute(request)
            let elapsed = Date().timeIntervalSince(started)
            self.stateLock.lock()
            self.statsStore.executed += 1
            self.statsStore.totalExecTime += elapsed
            self.window.note(exec: elapsed)
            let report = self.window.due(now: started) ? self.window.take(since: started) : nil
            self.stateLock.unlock()
            if let report, device.info.link.isWireless { Self.log(report, link: device.info.link) }
            result = r
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            return LinkCmdResponse(tag: request.tag, status: .timeout)
        }
        return result ?? LinkCmdResponse(tag: request.tag, status: .error)
    }

    // MARK: - Stats

    /// `hub.stats` counters (spec 7.9): every answered command, those that
    /// were not OK, and the device time of the ones that reached it.
    struct Stats {
        var commands = 0
        var errors = 0
        var executed = 0
        var totalExecTime: TimeInterval = 0
    }
    private var statsStore = Stats()   // guarded by stateLock

    var stats: Stats {
        stateLock.lock(); defer { stateLock.unlock() }
        return statsStore
    }

    private func count(_ status: LinkStatus) {
        stateLock.lock()
        statsStore.commands += 1
        if status != .ok { statsStore.errors += 1 }
        stateLock.unlock()
    }

    private func reject(_ request: LinkCmdRequest, _ status: LinkStatus) -> RoutedResult {
        RoutedResult(response: LinkCmdResponse(tag: request.tag, status: status), attributedTo: 0)
    }

    /// Tear the router down: commands still queued complete with NO_DEVICE
    /// instead of running against a device that is gone (or replaced), and so
    /// does anything submitted afterwards.  A command already inside the
    /// device finishes on its own; its result is reported as usual.
    func shutdown() {
        stateLock.lock(); isShutDown = true; stateLock.unlock()
    }

    // MARK: - Locks

    /// Try to take the device lock.  Fails if another session holds a live one.
    @discardableResult
    func acquireLock(session: LinkSessionID, timeout: TimeInterval) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if let holder = lockHolder, holder != session {
            if let dl = lockDeadline, dl >= Date() { return false }
        }
        lockHolder = session
        lockDeadline = Date().addingTimeInterval(timeout)
        return true
    }

    /// Release the lock if this session holds it.
    func releaseLock(session: LinkSessionID) {
        stateLock.lock(); defer { stateLock.unlock() }
        if lockHolder == session { lockHolder = nil; lockDeadline = nil }
    }

    /// Drop a session entirely (it disconnected): release its lock and clear
    /// its in-flight count.
    func sessionDidClose(_ session: LinkSessionID) {
        stateLock.lock(); defer { stateLock.unlock() }
        if lockHolder == session { lockHolder = nil; lockDeadline = nil }
        inflight[session] = nil
        // Stops watching at once; nothing is sent, the firmware idles itself.
        rtaWatchers[session] = nil
    }

    /// Consume the oldest writer that wrote within `window`, for attributing
    /// one host-originated notification.  0 when nobody did.
    func consumeAttribution(within window: TimeInterval, now: Date = Date()) -> LinkSessionID {
        stateLock.lock(); defer { stateLock.unlock() }
        recentWriters.removeAll { now.timeIntervalSince($0.at) > window }
        guard !recentWriters.isEmpty else { return 0 }
        return recentWriters.removeFirst().session
    }

    var currentLockHolder: LinkSessionID? {
        stateLock.lock(); defer { stateLock.unlock() }
        if let dl = lockDeadline, dl < Date() { return nil }
        return lockHolder
    }
}

/// One window of a device's command queue, for a rate-limited log line.
private struct QueueWindow {
    var start = Date()
    var writes = 0
    var superseded = 0
    var maxDepth = 0
    var execs = 0
    var execTotal: TimeInterval = 0
    var execMax: TimeInterval = 0

    static let length: TimeInterval = 5

    mutating func note(exec: TimeInterval) {
        execs += 1
        execTotal += exec
        execMax = max(execMax, exec)
    }

    /// Logged only after a write, at most once a window.
    func due(now: Date) -> Bool { writes > 0 && now.timeIntervalSince(start) >= Self.length }

    mutating func take(since now: Date) -> QueueWindow {
        let w = self
        self = QueueWindow(start: now)
        return w
    }
}

extension CommandRouter {
    private static let bleLog = Logger(subsystem: "WeebLabs.DSPi-Console", category: "ble")
    private static let wifiLog = Logger(subsystem: "WeebLabs.DSPi-Console", category: "wifi")

    /// Queue depth and device time per request, so a lagging control can be checked on hardware.
    fileprivate static func log(_ w: QueueWindow, link: LinkDeviceLink) {
        let mean = w.execs > 0 ? w.execTotal / Double(w.execs) * 1000 : 0
        let line = "\(w.writes) writes (\(w.superseded) superseded), queue depth max \(w.maxDepth), "
            + "\(w.execs) requests, round trip mean \(Int(mean)) ms, max \(Int(w.execMax * 1000)) ms"
        let log = link == .ble ? bleLog : wifiLog
        log.info("command queue: \(line, privacy: .public)")
    }
}
