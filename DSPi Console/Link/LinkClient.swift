//
//  LinkClient.swift
//  DSPi Console
//
//  The client half of DSPi Link: one URLSessionWebSocketTask to one hub, the
//  session lifecycle of spec section 5, the JSON control plane of section 7
//  and the binary data plane of section 8.  It owns no reconnect policy - the
//  transport above decides when to call connect again - but it is reusable, so
//  a connect after a failure starts a clean session on the same object.
//
//  Threading: every callback, publisher and state change is delivered on the
//  main thread; requests may be issued from any thread.  Internal state lives
//  behind one recursive lock, and completions are always invoked outside it.
//

import Foundation
import Combine

final class LinkClient: LinkClientProtocol {

    // MARK: - Tunables

    /// Sub-protocol the hub requires and echoes (spec 4).
    private static let subProtocol = "dspi-link-1"
    /// PIN sent by the `none`-mode probe.  The hub ignores its value there.
    private static let openAccessPIN = "000000"

    private static let requestTimeout: TimeInterval = 10
    /// How long a sent command waits for its answer; a test shortens it.
    var commandTimeout: TimeInterval = LinkClient.requestTimeout
    /// Bulk transfers get longer: the hub itself waits 5 s for the device and
    /// the blob is thousands of bytes on the wire behind that.
    private static let bulkTimeout: TimeInterval = 15
    /// Keepalive (spec 4).  The hub pings every 10 s and drops a session
    /// silent for 30 s; a pong missing for `pongTimeout` means the hub, or
    /// the path to it, has gone, and the session fails so it reconnects.
    /// Settable before connect so a test need not wait a minute.
    var pingInterval: TimeInterval = 15
    var pongTimeout: TimeInterval = 10
    /// A hub close frame and the receive failure it provokes race each other;
    /// when the failure wins, wait this long for the close code to land so the
    /// reason says "revoked" rather than "connection lost".
    private static let closeCodeGrace: TimeInterval = 0.3

    // MARK: - Published state

    private let stateSubject = CurrentValueSubject<LinkClientState, Never>(.disconnected)
    private let devicesSubject = CurrentValueSubject<[LinkDeviceInfo], Never>([])

    var state: LinkClientState { stateSubject.value }
    var statePublisher: AnyPublisher<LinkClientState, Never> { stateSubject.eraseToAnyPublisher() }
    /// The authoritative inventory, read under the lock; the subject behind
    /// `devicesPublisher` is a main-thread mirror of it.
    var devices: [LinkDeviceInfo] { sync { inventory } }
    var devicesPublisher: AnyPublisher<[LinkDeviceInfo], Never> { devicesSubject.eraseToAnyPublisher() }

    // MARK: - Guarded state

    /// Recursive so a handler that already holds the lock can call a helper
    /// that takes it; completions still run outside.
    private let lock = NSRecursiveLock()
    /// Timeout work items and the ping timer run here, never on the caller.
    private let queue = DispatchQueue(label: "com.foxdac.link.client")
    private let urlSession = URLSession.shared

    /// Where this connection is in the lifecycle.  Kept separately from the
    /// published state, which lags by one main-thread hop.
    private enum Phase { case idle, connecting, awaitingAuth, ready, closed }
    private var phase: Phase = .idle

    /// Bumped on every connect and teardown, so callbacks belonging to a
    /// previous socket (a late receive, a pending timeout) do nothing.
    private var generation = 0
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?

    private var clientName = "DSPi Console"
    /// Looks up the token to offer, by the hub id the hello reports, when the
    /// hello says `auth: pin`.  Cleared once used, so a re-auth on the same
    /// socket cannot replay it.
    private var tokenForHub: ((String) -> String?)?

    /// Device inventory, updated on the socket's callback thread from
    /// device.list and the device.* events.  Lock held; every change publishes
    /// a snapshot, so a burst of events cannot overwrite one another.
    private var inventory: [LinkDeviceInfo] = []

    private var _hubInfo: LinkHubInfo?
    private var _hubProto: LinkProtoVersion?
    private var _capabilities: [String] = []
    private var _limits: LinkLimits?
    private var _pinSource: LinkPinSource = .window
    private var _lastCloseCode: Int?
    private var _sessionID: LinkSessionID = 0
    private var _role: LinkRole?

    /// The last NOTIFY tag and, per handle, the firmware `seq` of the last
    /// packet, for spotting missed notifications (spec 8.3).  nil or absent
    /// until the first one, which sets the baseline.
    private var lastNotifyTag: UInt16?
    private var lastFirmwareSeq: [UInt8: UInt8] = [:]

    private var _onNotify: ((LinkNotifyFrame) -> Void)?
    private var _onPoll: ((LinkPollFrame) -> Void)?
    private var _onResync: ((LinkResyncFrame) -> Void)?

    private var nextRequestID = 1
    /// Tags are ours to assign (spec 8.2); 0 is skipped so a zero tag in a log
    /// always means "unset" rather than "the first command".
    private var nextTag: UInt16 = 1

    private struct PendingJSON {
        let completion: (Result<LinkOk, LinkClientError>) -> Void
        let timeout: DispatchWorkItem
    }
    private struct PendingCommand {
        let tag: UInt16
        let completion: (LinkCmdResponse) -> Void
        /// Scheduled when the command is sent, not while it waits for a slot.
        let timeout: DispatchWorkItem
    }
    /// A command waiting for an in-flight slot.
    private struct QueuedCommand {
        let request: LinkCmdRequest   // carries its tag
        let frame: Data
        let wait: TimeInterval
    }
    private var pendingJSON: [Int: PendingJSON] = [:]
    /// Every command awaiting its answer, sent or still queued.
    private var pendingCommands: [UInt16: PendingCommand] = [:]
    /// Commands held back until the hub has a free in-flight slot, in the
    /// order they were issued (spec 7.2 `max_inflight`, 8.2 ordering).
    private var unsentCommands: [QueuedCommand] = []

    // MARK: - Protocol properties

    var hubInfo: LinkHubInfo? { sync { _hubInfo } }
    /// The spec version the hub's hello announced; nil before hello.
    var hubProto: LinkProtoVersion? { sync { _hubProto } }
    var capabilities: [String] { sync { _capabilities } }
    var limits: LinkLimits? { sync { _limits } }
    var pinSource: LinkPinSource { sync { _pinSource } }
    var lastCloseCode: Int? { sync { _lastCloseCode } }
    var sessionID: LinkSessionID { sync { _sessionID } }
    var role: LinkRole? { sync { _role } }

    var onNotify: ((LinkNotifyFrame) -> Void)? {
        get { sync { _onNotify } }
        set { sync { _onNotify = newValue } }
    }
    var onPoll: ((LinkPollFrame) -> Void)? {
        get { sync { _onPoll } }
        set { sync { _onPoll = newValue } }
    }
    var onResync: ((LinkResyncFrame) -> Void)? {
        get { sync { _onResync } }
        set { sync { _onResync = newValue } }
    }

    // MARK: - Connect

    func connect(to url: URL, clientName: String, tokenForHub: @escaping (String) -> String?) {
        let generation: Int = sync {
            // Reuse: whatever a previous session left behind goes now, with its
            // pending requests failed, before the new socket exists.
            resetLocked()
            self.generation &+= 1
            self.clientName = clientName
            // Stored before the socket exists: the hub's hello can arrive
            // before connect returns, and that is when the token is offered.
            self.tokenForHub = tokenForHub
            phase = .connecting
            return self.generation
        }
        publishState(.connecting)
        replaceDevices([])

        var request = URLRequest(url: url)
        // URLSession offers a protocols: argument too, but the header is the
        // form that survives a caller-supplied URLRequest, and the hub refuses
        // an upgrade that does not ask for the sub-protocol.
        request.setValue(Self.subProtocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let task = urlSession.webSocketTask(with: request)
        sync { self.task = task }
        task.resume()
        receiveNext(task: task, generation: generation)
        startPing(task: task, generation: generation)

        let hello = LinkHelloClient(client: LinkClientInfo(name: clientName,
                                                           app: "DSPi Console",
                                                           version: Self.appVersion))
        send(.helloClient(hello), generation: generation)
    }

    func disconnect() {
        shutdown(generation: sync { generation }, newState: .disconnected, closeNormally: true)
    }

    // MARK: - Pairing

    func pair(pin: String, clientName: String, role: LinkRole,
              completion: @escaping (Result<String, LinkClientError>) -> Void) {
        sendRequest({ id in .authPair(LinkAuthPair(id: id, pin: pin, name: clientName, role: role)) },
                    requiresReady: false) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let ok):
                guard let body = try? ok.decodeBody(LinkAuthOkBody.self) else {
                    return completion(.failure(.protocolError("auth.pair reply had no session")))
                }
                self.becameReady(session: body.session, role: body.role)
                // A `none`-mode hub grants the session without issuing a
                // token; there is nothing to store, so the string is empty.
                completion(.success(body.token ?? ""))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    // MARK: - Commands

    func command(_ request: LinkCmdRequest, completion: @escaping (LinkCmdResponse) -> Void) {
        var outbound = request

        let refusal: LinkStatus? = sync {
            // Before the session is ready there is no device the hub could
            // reach on our behalf, and NO_DEVICE is the status the data plane
            // has for exactly that (spec 8.1); it is also what the hub itself
            // answers with when nothing is attached, so callers need no second
            // code path.
            guard phase == .ready, task != nil else { return .noDevice }
            // The hub would refuse it anyway; say so without the round trip.
            if Self.exceedsPayloadLimit(request, _limits) { return .tooLarge }

            let tag = nextTag
            nextTag = nextTag == UInt16.max ? 1 : nextTag &+ 1
            outbound.tag = tag
            let generation = self.generation

            // The registry's BULK flag, by command ID (STORE.ALL_PARAMS and its
            // chunked form); every page reuses the same command numbers.
            let isBulk = VendorCommandRegistry.info(for: VendorCommand(request.commandID))?
                .flags.contains(.bulk) ?? false
            let work = DispatchWorkItem { [weak self] in
                self?.timeOutCommand(tag: tag, generation: generation)
            }
            var completion = completion
            if !isBulk, let superseded = takeSupersededLocked(by: outbound) {
                let own = completion
                completion = { response in
                    superseded(response)
                    own(response)
                }
            }
            pendingCommands[tag] = PendingCommand(tag: tag, completion: completion, timeout: work)

            // Queued behind anything already waiting, so the hub still sees
            // the commands in the order they were issued.
            unsentCommands.append(QueuedCommand(request: outbound, frame: LinkFrame.cmdRequest(outbound).encode(),
                                                wait: isBulk ? Self.bulkTimeout : commandTimeout))
            pumpCommandsLocked()
            return nil
        }

        if let refusal = refusal {
            main { completion(LinkCmdResponse(tag: request.tag, status: refusal)) }
        }
    }

    /// A write still waiting for a slot is dropped when a newer write to the
    /// same command and address arrives, as `DeviceTransport.set` drops a
    /// retry a newer write has overtaken: during a drag only the latest value
    /// matters, and sending each would lag the control.  The dropped write's
    /// completion then answers with the newer one's status.  Writes with no
    /// payload are actions, each of which counts, so they are never dropped.
    /// Lock held.
    private func takeSupersededLocked(by request: LinkCmdRequest) -> ((LinkCmdResponse) -> Void)? {
        guard request.direction == .set, !request.payload.isEmpty,
              let index = unsentCommands.firstIndex(where: {
                  $0.request.direction == .set && $0.request.handle == request.handle
                      && $0.request.commandID == request.commandID && $0.request.wValue == request.wValue
                      && !$0.request.payload.isEmpty
              }) else { return nil }
        let old = unsentCommands.remove(at: index)
        guard let pending = pendingCommands.removeValue(forKey: old.request.tag) else { return nil }
        return { response in
            pending.completion(LinkCmdResponse(tag: pending.tag, status: response.status,
                                               rawStatus: response.rawStatus))
        }
    }

    /// True when the hub's `max_payload` (spec 7.2) rules the request out: a
    /// SET's payload, or the bytes a GET asks for, since the limit applies to
    /// either direction.
    static func exceedsPayloadLimit(_ request: LinkCmdRequest, _ limits: LinkLimits?) -> Bool {
        guard let max = limits?.maxPayload, max > 0 else { return false }
        let size = request.direction == .set ? request.payload.count : Int(request.wLength)
        return size > max
    }

    /// Send queued commands while the hub has in-flight slots free (spec 7.2
    /// `max_inflight`): the excess waits here rather than going out to be
    /// refused RATE_LIMITED.  The frames are handed to the client's serial
    /// queue in order, from under the lock, so two callers cannot reorder
    /// them; the socket itself is written outside the lock.  A command's
    /// timeout starts as it leaves, so time spent waiting for a slot does not
    /// count against it.  Lock held.
    private func pumpCommandsLocked() {
        guard phase == .ready, let task = task else { return }
        let cap = max(1, _limits?.maxInflight ?? Int.max)
        let generation = self.generation
        while !unsentCommands.isEmpty, pendingCommands.count - unsentCommands.count < cap {
            let next = unsentCommands.removeFirst()
            if let pending = pendingCommands[next.request.tag] {
                queue.asyncAfter(deadline: .now() + next.wait, execute: pending.timeout)
            }
            queue.async { [weak self] in
                guard let self = self, self.sync({ self.generation == generation }) else { return }
                task.send(.data(next.frame)) { [weak self] error in
                    if error != nil { self?.socketFailed(generation: generation, error: error) }
                }
            }
        }
    }

    /// Commands sent and not yet answered, for tests.
    var commandsInFlight: Int { sync { pendingCommands.count - unsentCommands.count } }

    // MARK: - Snapshot, polls and locks

    func snapshot(handle: UInt8,
                  completion: @escaping (Result<LinkSnapshotBody, LinkClientError>) -> Void) {
        sendRequest({ id in .deviceSnapshot(LinkDeviceSnapshotRequest(id: id, handle: Int(handle))) }) { result in
            completion(result.flatMap { ok in
                guard let body = try? ok.decodeBody(LinkSnapshotBody.self) else {
                    return .failure(.protocolError("device.snapshot reply was not a snapshot"))
                }
                return .success(body)
            })
        }
    }

    func subscribePolls(handle: UInt8, polls: [LinkPollSpec],
                        completion: @escaping (Result<[LinkPollGrant], LinkClientError>) -> Void) {
        sendRequest({ id in .pollSubscribe(LinkPollSubscribe(id: id, handle: Int(handle), polls: polls)) }) { result in
            completion(result.flatMap { ok in
                guard let body = try? ok.decodeBody(LinkPollSubscribeBody.self) else {
                    return .failure(.protocolError("poll.subscribe reply had no grants"))
                }
                return .success(body.granted)
            })
        }
    }

    func unsubscribePolls(handle: UInt8, slots: [Int]) {
        sendRequest({ id in .pollUnsubscribe(LinkPollUnsubscribe(id: id, handle: Int(handle), slots: slots)) },
                    completion: { _ in })
    }

    func acquireLock(handle: UInt8, reason: String?, timeoutMs: Int?,
                     completion: @escaping (Result<Void, LinkClientError>) -> Void) {
        sendRequest({ id in
            .lockAcquire(LinkLockAcquire(id: id, handle: Int(handle), reason: reason, timeoutMs: timeoutMs))
        }) { result in
            completion(result.map { _ in () })
        }
    }

    func releaseLock(handle: UInt8) {
        sendRequest({ id in .lockRelease(LinkLockRelease(id: id, handle: Int(handle))) },
                    completion: { _ in })
    }

    // MARK: - Request plumbing

    /// Send one JSON request and route its reply back by `id`.  `requiresReady`
    /// is false only for the auth exchange, which by definition runs before the
    /// session is ready.
    private func sendRequest(_ make: (Int) -> LinkMessage,
                             requiresReady: Bool = true,
                             completion: @escaping (Result<LinkOk, LinkClientError>) -> Void) {
        var generation = 0
        var message: LinkMessage?

        sync {
            let usable = requiresReady ? phase == .ready : (phase == .connecting || phase == .awaitingAuth || phase == .ready)
            guard usable, task != nil else { return }
            let id = nextRequestID
            nextRequestID += 1
            generation = self.generation
            message = make(id)

            let work = DispatchWorkItem { [weak self] in
                self?.timeOutRequest(id: id, generation: generation)
            }
            pendingJSON[id] = PendingJSON(completion: completion, timeout: work)
            queue.asyncAfter(deadline: .now() + Self.requestTimeout, execute: work)
        }

        guard let message = message else {
            return main { completion(.failure(.notConnected)) }
        }
        send(message, generation: generation)
    }

    private func send(_ message: LinkMessage, generation: Int) {
        guard let data = try? message.encoded() else { return }
        let task: URLSessionWebSocketTask? = sync {
            guard generation == self.generation else { return nil }
            return self.task
        }
        guard let task = task else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            if error != nil { self?.socketFailed(generation: generation, error: error) }
        }
    }

    private func timeOutRequest(id: Int, generation: Int) {
        let pending: PendingJSON? = sync {
            guard generation == self.generation else { return nil }
            return pendingJSON.removeValue(forKey: id)
        }
        guard let pending = pending else { return }
        main { pending.completion(.failure(.timeout)) }
    }

    /// Only a sent command times out; it gives up its slot so the queue keeps
    /// moving.
    private func timeOutCommand(tag: UInt16, generation: Int) {
        let pending: PendingCommand? = sync {
            guard generation == self.generation,
                  let pending = takePendingCommandLocked(tag) else { return nil }
            return pending
        }
        guard let pending = pending else { return }
        main { pending.completion(LinkCmdResponse(tag: tag, status: .timeout)) }
    }

    /// Forget a command, queued or sent, and let the next one out.  Lock held.
    private func takePendingCommandLocked(_ tag: UInt16) -> PendingCommand? {
        guard let pending = pendingCommands.removeValue(forKey: tag) else { return nil }
        pending.timeout.cancel()
        unsentCommands.removeAll { $0.request.tag == tag }
        pumpCommandsLocked()
        return pending
    }

    // MARK: - Receive loop

    private func receiveNext(task: URLSessionWebSocketTask, generation: Int) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            guard self.sync({ generation == self.generation }) else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text): self.handleText(Data(text.utf8))
                case .data(let data):   self.handleBinary(data)
                @unknown default:       break
                }
                self.receiveNext(task: task, generation: generation)
            case .failure(let error):
                self.socketFailed(generation: generation, error: error)
            }
        }
    }

    /// One control-plane message from the hub.  Internal so a test can feed
    /// events without a socket.
    func handleText(_ data: Data) {
        guard let message = try? LinkMessage.decode(data) else { return }
        switch message {
        case .helloHub(let hello):
            handleHubHello(hello)

        case .ok(let ok):
            guard let id = ok.id, let pending = takePendingJSON(id) else { return }
            main { pending.completion(.success(ok)) }

        case .err(let err):
            guard let id = err.id, let pending = takePendingJSON(id) else { return }
            main { pending.completion(.failure(.rejected(code: err.code, message: err.msg))) }

        case .deviceAdded(let event), .deviceChanged(let event):
            upsertDevice(event.device)

        case .deviceRemoved(let event):
            removeDevice(handle: event.handle)

        default:
            break   // events this build does not act on; spec 7.1 says ignore
        }
    }

    private func takePendingJSON(_ id: Int) -> PendingJSON? {
        sync {
            guard let pending = pendingJSON.removeValue(forKey: id) else { return nil }
            pending.timeout.cancel()
            return pending
        }
    }

    private func handleBinary(_ data: Data) {
        guard let frame = try? LinkFrame.decode(data) else { return }
        switch frame {
        case .cmdResponse(let response):
            // An answer for a tag still queued (a confused hub) also takes it
            // off the queue, so it is neither sent later nor counted twice.
            let pending: PendingCommand? = sync { takePendingCommandLocked(response.tag) }
            guard let pending = pending else { return }
            main { pending.completion(response) }

        case .notify(let frame):
            let (handler, resync, missed) = sync { (_onNotify, _onResync, checkNotifySequenceLocked(frame)) }
            // A missed notification is handled as a RESYNC (reason 0) would
            // be: the transport re-reads the device, then takes this packet.
            if let resync = resync {
                for handle in missed { main { resync(LinkResyncFrame(handle: handle, reason: 0)) } }
            }
            if let handler = handler { main { handler(frame) } }

        case .poll(let frame):
            let handler = sync { _onPoll }
            if let handler = handler { main { handler(frame) } }

        case .resync(let frame):
            // A reattached device restarts its firmware `seq`; its next packet
            // is a fresh baseline, not a gap.
            let handler: ((LinkResyncFrame) -> Void)? = sync {
                lastFirmwareSeq[frame.handle] = nil
                return _onResync
            }
            if let handler = handler { main { handler(frame) } }

        default:
            break   // frames only a hub receives, or ones this build ignores
        }
    }

    /// The handles this frame shows notifications were missed for (spec 8.3,
    /// 12): a gap in the session's NOTIFY tags could have been any device's,
    /// a gap in the firmware's 8-bit `seq` only this one's.  The first frame
    /// of a session, and of a device, only sets the baseline.  Lock held.
    private func checkNotifySequenceLocked(_ frame: LinkNotifyFrame) -> [UInt8] {
        var stale = Set<UInt8>()
        if let last = lastNotifyTag, frame.tag != last &+ 1 {
            stale.formUnion(inventory.map { UInt8(truncatingIfNeeded: $0.handle) })
            stale.insert(frame.handle)
        }
        lastNotifyTag = frame.tag

        let packet = frame.packet
        // A v2 packet: version byte 0x02, `seq` at byte 3.
        if packet.count > 3, packet[packet.startIndex] == 0x02 {
            let seq = packet[packet.startIndex + 3]
            if let last = lastFirmwareSeq[frame.handle], seq != last &+ 1 { stale.insert(frame.handle) }
            lastFirmwareSeq[frame.handle] = seq
        }
        return stale.sorted()
    }

    // MARK: - Session lifecycle

    private func handleHubHello(_ hello: LinkHelloHub) {
        sync {
            _hubInfo = hello.hub
            _hubProto = hello.proto
            _capabilities = hello.caps
            _limits = hello.limits
            _pinSource = hello.pinSource ?? .window
        }

        switch hello.auth {
        case .none:
            // Open access: the hub opened the session the moment it answered
            // hello and expects no auth message.  Ask anyway with any PIN,
            // which is how spec 6.1 says a client learns its session id - it
            // needs that id to recognise its own writes in NOTIFY origins.
            let name = sync { clientName }
            sendRequest({ id in
                .authPair(LinkAuthPair(id: id, pin: Self.openAccessPIN, name: name, role: nil))
            }, requiresReady: false) { [weak self] result in
                guard let self = self else { return }
                if case .success(let ok) = result, let body = try? ok.decodeBody(LinkAuthOkBody.self) {
                    self.becameReady(session: body.session, role: body.role)
                } else {
                    // The courtesy pair failed, but the session is open and
                    // admin all the same (spec 6.1).  Carry on without an id:
                    // session 0 matches no NOTIFY origin, so nothing is taken
                    // for our own echo and only echo suppression is lost.
                    self.becameReady(session: 0, role: .admin)
                }
            }

        case .pin:
            let (lookup, generation): (((String) -> String?)?, Int) = sync {
                let lookup = tokenForHub
                tokenForHub = nil
                phase = .awaitingAuth
                return (lookup, self.generation)
            }
            // A keychain read, which can block on a system prompt: never under
            // the lock, which every state read and command takes.
            let token = lookup?(hello.hub.id)
            guard sync({ generation == self.generation }) else { return }
            guard let token = token else {
                return publishState(.awaitingAuth(needsPairing: true))
            }
            sendRequest({ id in .authToken(LinkAuthToken(id: id, token: token)) },
                        requiresReady: false) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let ok):
                    guard let body = try? ok.decodeBody(LinkAuthOkBody.self) else {
                        return self.publishState(.awaitingAuth(needsPairing: true))
                    }
                    self.becameReady(session: body.session, role: body.role)
                case .failure:
                    // A refused or expired token is indistinguishable from
                    // having none: the user pairs again.
                    self.publishState(.awaitingAuth(needsPairing: true))
                }
            }
        }
    }

    private func becameReady(session: Int, role: LinkRole) {
        let changed: Bool = sync {
            guard phase == .connecting || phase == .awaitingAuth else { return false }
            _sessionID = LinkSessionID(truncatingIfNeeded: session)
            _role = role
            phase = .ready
            // The session the hub opened at hello may be replaced by the one
            // auth opens, whose NOTIFY tags start again; sequence checking
            // starts afresh from here.
            lastNotifyTag = nil
            lastFirmwareSeq = [:]
            return true
        }
        guard changed else { return }
        publishState(.ready)
        requestDeviceList()
    }

    private func requestDeviceList() {
        sendRequest({ id in .deviceList(LinkDeviceListRequest(id: id)) }) { [weak self] result in
            guard let self = self,
                  case .success(let ok) = result,
                  let body = try? ok.decodeBody(LinkDeviceListBody.self) else { return }
            self.replaceDevices(body.devices)
        }
    }

    // MARK: - Device inventory

    private func replaceDevices(_ list: [LinkDeviceInfo]) {
        let snapshot: [LinkDeviceInfo] = sync { inventory = list; return inventory }
        publishDevices(snapshot)
    }

    /// A device that is new, or back online, has restarted its firmware
    /// `seq`, so its next packet sets a fresh baseline instead of a gap.
    private func upsertDevice(_ device: LinkDeviceInfo) {
        let snapshot: [LinkDeviceInfo] = sync {
            let handle = UInt8(truncatingIfNeeded: device.handle)
            if let index = inventory.firstIndex(where: { $0.handle == device.handle }) {
                if inventory[index].state != .online, device.state == .online {
                    lastFirmwareSeq[handle] = nil
                }
                inventory[index] = device
            } else {
                lastFirmwareSeq[handle] = nil
                inventory.append(device)
            }
            return inventory
        }
        publishDevices(snapshot)
    }

    private func removeDevice(handle: Int) {
        let snapshot: [LinkDeviceInfo] = sync {
            inventory.removeAll { $0.handle == handle }
            lastFirmwareSeq[UInt8(truncatingIfNeeded: handle)] = nil
            return inventory
        }
        publishDevices(snapshot)
    }

    // MARK: - Keepalive

    private func startPing(task: URLSessionWebSocketTask, generation: Int) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = pingInterval
        let pongTimeout = self.pongTimeout
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self, weak task] in
            guard let self = self, let task = task else { return }
            // An unanswered ping means the hub or the path to it is gone even
            // though the socket has not said so (spec 4): fail the session so
            // the transport reconnects.  A ping that cannot be written is the
            // earliest evidence of all.  URLSession answers the hub's pings.
            let deadline = DispatchWorkItem { [weak self] in
                self?.shutdown(generation: generation,
                               newState: .failed("the hub stopped answering"),
                               closeNormally: false)
            }
            self.queue.asyncAfter(deadline: .now() + pongTimeout, execute: deadline)
            task.sendPing { error in
                deadline.cancel()
                if let error = error { self.socketFailed(generation: generation, error: error) }
            }
        }
        sync {
            pingTimer?.cancel()
            pingTimer = timer
        }
        timer.resume()
    }

    // MARK: - Failure and teardown

    /// The socket failed or the hub closed it.  The close code, when the hub
    /// sent one, names the reason; it arrives on the task rather than in the
    /// error, and may land a moment after the failed receive.
    private func socketFailed(generation: Int, error: Error?) {
        let task: URLSessionWebSocketTask? = sync {
            guard generation == self.generation, phase != .closed else { return nil }
            return self.task
        }
        guard let task = task else { return }

        if let code = closeCode(of: task), code != 0 {
            return closed(generation: generation, code: code)
        }
        queue.asyncAfter(deadline: .now() + Self.closeCodeGrace) { [weak self] in
            guard let self = self else { return }
            let late = self.closeCode(of: task) ?? 0
            if late != 0 { return self.closed(generation: generation, code: late) }
            self.shutdown(generation: generation,
                          newState: .failed(error?.localizedDescription ?? "connection lost"),
                          closeNormally: false)
        }
    }

    /// The hub closed with `code`; kept for the transport, whose next step
    /// depends on it (spec 5), before the failed state is published.
    private func closed(generation: Int, code: Int) {
        sync { if generation == self.generation { _lastCloseCode = code } }
        shutdown(generation: generation, newState: .failed(Self.reason(forCloseCode: code)),
                 closeNormally: false)
    }

    /// URLSessionWebSocketTask.CloseCode has no cases for the protocol's
    /// 4001-4003, so the raw NSInteger is read through KVC rather than
    /// converted into the enum.
    private func closeCode(of task: URLSessionWebSocketTask) -> Int? {
        let object = task as NSObject
        guard object.responds(to: Selector(("closeCode"))) else { return nil }
        return object.value(forKey: "closeCode") as? Int
    }

    private static func reason(forCloseCode code: Int) -> String {
        switch code {
        case 1000: return "hub closed the connection"
        case 1001: return "the hub lost contact with this console"
        case 1011, 1013: return "the hub could not keep up with this console"
        case 4000: return "protocol error"
        case 4001: return "authentication timed out"
        case 4002: return "access revoked"
        case 4003: return "hub shutting down"
        default:   return "connection closed (\(code))"
        }
    }

    private func shutdown(generation: Int, newState: LinkClientState, closeNormally: Bool) {
        var jsonPending: [PendingJSON] = []
        var cmdPending: [PendingCommand] = []

        let proceed: Bool = sync {
            guard generation == self.generation, phase != .closed else { return false }
            phase = .closed
            pingTimer?.cancel()
            pingTimer = nil
            if closeNormally {
                task?.cancel(with: .normalClosure, reason: nil)
            } else {
                task?.cancel()
            }
            task = nil
            jsonPending = Array(pendingJSON.values)
            cmdPending = Array(pendingCommands.values)
            pendingJSON.removeAll()
            pendingCommands.removeAll()
            unsentCommands.removeAll()
            _sessionID = 0
            _role = nil
            tokenForHub = nil
            return true
        }
        guard proceed else { return }

        for pending in jsonPending { pending.timeout.cancel() }
        for pending in cmdPending { pending.timeout.cancel() }
        main {
            for pending in jsonPending { pending.completion(.failure(.notConnected)) }
            // The data plane has no "not connected"; NO_DEVICE is the status
            // for a command the hub could not put on a device (spec 8.1).
            for pending in cmdPending {
                pending.completion(LinkCmdResponse(tag: pending.tag, status: .noDevice))
            }
        }
        publishState(newState)
    }

    /// Drop everything a previous connection left, without publishing a state:
    /// the caller is about to publish its own.  Lock held.
    private func resetLocked() {
        let jsonPending = Array(pendingJSON.values)
        let cmdPending = Array(pendingCommands.values)
        pendingJSON.removeAll()
        pendingCommands.removeAll()
        unsentCommands.removeAll()
        pingTimer?.cancel()
        pingTimer = nil
        task?.cancel()
        task = nil
        _hubInfo = nil
        _hubProto = nil
        _capabilities = []
        _limits = nil
        _pinSource = .window
        _lastCloseCode = nil
        _sessionID = 0
        _role = nil
        tokenForHub = nil
        lastNotifyTag = nil
        lastFirmwareSeq = [:]
        phase = .idle

        for pending in jsonPending { pending.timeout.cancel() }
        for pending in cmdPending { pending.timeout.cancel() }
        main {
            for pending in jsonPending { pending.completion(.failure(.notConnected)) }
            for pending in cmdPending {
                pending.completion(LinkCmdResponse(tag: pending.tag, status: .noDevice))
            }
        }
    }

    deinit {
        task?.cancel()
        pingTimer?.cancel()
    }

    // MARK: - Helpers

    @discardableResult
    private func sync<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func main(_ body: @escaping () -> Void) {
        DispatchQueue.main.async(execute: body)
    }

    private func publishState(_ newState: LinkClientState) {
        main { [weak self] in
            guard let self = self, self.stateSubject.value != newState else { return }
            self.stateSubject.send(newState)
        }
    }

    private func publishDevices(_ list: [LinkDeviceInfo]) {
        main { [weak self] in self?.devicesSubject.send(list) }
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}
