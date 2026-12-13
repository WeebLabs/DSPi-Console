//
//  LinkSessionHandler.swift
//  DSPi Console
//
//  The server-side protocol brain for one connection.  It takes the frames a
//  transport hands it (a WebSocket text frame carrying JSON, or a binary frame
//  carrying a data-plane frame), authenticates, then drives the LinkHub as one
//  session and turns hub events back into outbound frames.  It has no socket
//  and no NIO in it, so it is fully unit-testable: feed it decoded input and
//  assert the bytes it emits.  The NIO server (LinkServer) is a thin adapter
//  that moves bytes in and out of one of these.  See spec sections 5-8.
//

import Foundation

/// One outbound message the handler wants sent on the wire.
enum LinkOutbound: Equatable {
    case text(Data)      // a JSON control-plane message
    case binary(Data)    // a data-plane frame
    case close(UInt16)   // close the connection with this code
}

final class LinkSessionHandler {
    private let hub: LinkHub
    private let auth: LinkAuthStore
    private let policy: LinkPolicy
    /// The peer address, for auth rate-limiting.
    private let peer: String
    /// Every outbound message goes here; the adapter writes it to the socket.
    private let emit: (LinkOutbound) -> Void
    /// Runs a block on the connection's event loop.  Hub callbacks that change
    /// handler state arrive on other threads (a revocation from the main
    /// actor) and must go through this.  Inline by default, for tests.
    private let perform: (@escaping () -> Void) -> Void

    private var helloReceived = false
    private var session: LinkHubSession?
    /// The live role, read from the hub session so a re-role takes effect at
    /// once.  Viewer until a session exists.
    private var role: LinkRole { session?.role ?? .viewer }

    /// The largest command payload the hub accepts, and the largest WebSocket
    /// message (after reassembly) the server will buffer; both are advertised
    /// in hello and enforced.
    static let maxPayload = 8192
    static let maxFrame = 65536

    init(hub: LinkHub, auth: LinkAuthStore, policy: LinkPolicy,
         peer: String, perform: @escaping (@escaping () -> Void) -> Void = { $0() },
         emit: @escaping (LinkOutbound) -> Void) {
        self.hub = hub
        self.auth = auth
        self.policy = policy
        self.peer = peer
        self.perform = perform
        self.emit = emit
    }

    var isAuthenticated: Bool { session != nil }

    // MARK: - Inbound

    /// A text (JSON) frame arrived.  Malformed JSON closes the connection with
    /// a protocol-error code.
    func receiveText(_ data: Data) {
        guard let message = try? LinkMessage.decode(data) else {
            return emit(.close(4000))
        }
        dispatch(message)
    }

    /// A binary (data-plane) frame arrived.  Only CMD requests are handled in
    /// this phase; unknown or unsupported frames answer where they can.
    func receiveBinary(_ data: Data) {
        guard isAuthenticated, let session = session else {
            return   // no data-plane traffic before auth; drop silently
        }
        let frame: LinkFrame
        do {
            frame = try LinkFrame.decode(data)
        } catch LinkFrameError.unknownType(let type) {
            // Spec 8: an unknown request type (below 0x80) gets UNSUPPORTED
            // under its own tag, so the client is not left waiting on it.
            if type < 0x80, let tag = Self.tag(of: data), let slot = reserveReply() {
                reply(slot, LinkCmdResponse(tag: tag, status: .unsupported))
            }
            return
        } catch {
            // A CMD whose header is readable but whose body is not gets
            // BAD_FRAME under its tag (spec 8.1); anything else is dropped.
            if data.first == LinkFrameType.cmdRequest.rawValue, let tag = Self.tag(of: data),
               let slot = reserveReply() {
                reply(slot, LinkCmdResponse(tag: tag, status: .badFrame))
            }
            return
        }
        switch frame {
        case .cmdRequest(let req):
            guard let slot = reserveReply() else { return }
            handleCommand(req, session: session, slot: slot)
        case .fwData(let chunk):
            // fw.install is not implemented, so no transfer can be open.  The
            // spec has no "no transfer" status; UNSUPPORTED says the feature.
            emitFrame(.fwDataAck(LinkFwDataAck(tag: chunk.tag, offset: chunk.offset, status: .unsupported)))
        default:
            break   // hub-to-client types from a client: ignored
        }
    }

    private func emitFrame(_ frame: LinkFrame) { emit(.binary(frame.encode())) }

    /// The header `tag` of a binary frame, when the header is all there.
    private static func tag(of data: Data) -> UInt16? {
        guard data.count >= 4 else { return nil }
        return UInt16(data[data.startIndex + 2]) | UInt16(data[data.startIndex + 3]) << 8
    }

    // MARK: - Reply order

    /// CMD replies leave in the order their requests arrived (spec 8.2),
    /// whichever path answers them: a rejection decided at once must not
    /// overtake an earlier command still queued for the device.  Completions
    /// arrive on router queues, hence the lock; emitting under it keeps two
    /// completing threads from reordering the flush.
    private let replyLock = NSLock()
    private var nextReplySlot: UInt64 = 0
    private var nextReplyToSend: UInt64 = 0
    private var heldReplies: [UInt64: LinkCmdResponse] = [:]
    private var closedForFlooding = false

    /// Unanswered commands a connection may have before it is closed with
    /// 1013.  It counts replies already decided (RATE_LIMITED and the like)
    /// that wait behind a slow command, not only router work, so it is set
    /// far above max_inflight: a client without an in-flight limiter (older
    /// Consoles) streaming an import through a 5 s bulk timeout must survive.
    /// Each held reply is a few bytes, so 4096 bounds memory to well under
    /// 1 MB while still stopping a client that never waits.
    static let maxHeldReplies = 4096

    /// Take the next reply slot, or nil once the client has outrun the hub.
    private func reserveReply() -> UInt64? {
        replyLock.lock()
        if closedForFlooding { replyLock.unlock(); return nil }
        if nextReplySlot - nextReplyToSend >= UInt64(Self.maxHeldReplies) {
            closedForFlooding = true
            replyLock.unlock()
            emit(.close(1013))
            return nil
        }
        let slot = nextReplySlot
        nextReplySlot += 1
        replyLock.unlock()
        return slot
    }

    private func reply(_ slot: UInt64, _ response: LinkCmdResponse) {
        replyLock.lock(); defer { replyLock.unlock() }
        heldReplies[slot] = response
        while let next = heldReplies.removeValue(forKey: nextReplyToSend) {
            nextReplyToSend += 1
            emit(.binary(LinkFrame.cmdResponse(next).encode()))
        }
    }

    /// The connection closed.  Release the hub session and its resources.
    func connectionClosed() {
        if let s = session { hub.closeSession(s.id) }
        session = nil
    }

    // MARK: - Dispatch

    private func dispatch(_ message: LinkMessage) {
        // hello must come first, and nothing but hello/auth runs before auth.
        switch message {
        case .helloClient(let hello):
            handleHello(hello)
        case .authToken(let m):
            handleAuthToken(m)
        case .authPair(let m):
            handleAuthPair(m)
        default:
            guard isAuthenticated else {
                return emit(err(idOf(message), LinkErrorCode.unauthenticated))
            }
            dispatchAuthenticated(message)
        }
    }

    private func handleHello(_ hello: LinkHelloClient) {
        helloReceived = true
        let info = LinkHubInfo(id: auth.hubID.uuidString.lowercased(),
                               name: auth.hubName, kind: .console,
                               version: Self.appVersion)
        let limits = LinkLimits(maxFrame: Self.maxFrame, maxPayload: Self.maxPayload,
                                maxInflight: 8, pollMaxHz: 20, pollBudgetBps: 200000)
        let reply = LinkHelloHub(hub: info, auth: auth.authMode,
                                 caps: Self.capabilities, limits: limits)
        send(.helloHub(reply))
        // Open access: every connection is an admin session and the auth step
        // is skipped (spec 5, 6.1).  A client that wants its session id may
        // still send auth.pair and gets the usual ok.  Under the gate, so a
        // switch to pairing cannot miss the tokenless session opened here.
        hub.withAuthModeGate { mode in
            if mode == .none, session == nil {
                openSession(cid: nil, role: .admin, reply: nil, token: nil)
            }
        }
    }

    private func dispatchAuthenticated(_ message: LinkMessage) {
        switch message {
        case .deviceList(let m):        handleDeviceList(m)
        case .deviceSnapshot(let m):    handleSnapshot(m)
        case .deviceRename(let m):      handleRename(m)
        case .pollSubscribe(let m):     handlePollSubscribe(m)
        case .pollUnsubscribe(let m):   handlePollUnsubscribe(m)
        case .lockAcquire(let m):       handleLockAcquire(m)
        case .lockRelease(let m):       handleLockRelease(m)
        case .authList(let m):          handleAuthList(m)
        case .authRevoke(let m):        handleAuthRevoke(m)
        case .authSetRole(let m):       handleAuthSetRole(m)
        case .hubStats(let m):          handleHubStats(m)
        case .hubRename(let m):         handleHubRename(m)
        case .fwInstall(let m) where isWiFiDevice(m.handle):
            // The firmware refuses bootloader entry over Wi-Fi (spec 7.8).
            emit(err(m.id, LinkErrorCode.unsupported))
        case .unknown(_, let id):       emit(err(id, LinkErrorCode.unknownType))
        default:                        emit(err(idOf(message), LinkErrorCode.unknownType))
        }
    }

    // MARK: - Auth

    // Both auth paths read the mode and open or elevate the session under the
    // hub's auth-mode gate: a mode switch on the main thread then either sees
    // the result or is seen by it, never neither (spec 7.12).

    private func handleAuthToken(_ m: LinkAuthToken) {
        hub.withAuthModeGate { mode in authenticate(m, mode: mode) }
        closeReplacedSession()
    }

    /// The session a re-authentication replaced, closed once the gate is free.
    private var replacedSession: LinkHubSession?

    private func closeReplacedSession() {
        guard let old = replacedSession else { return }
        replacedSession = nil
        hub.closeSession(old.id)
    }

    private func authenticate(_ m: LinkAuthToken, mode: LinkAuthMode) {
        if mode == .none { return confirmOpenAccess(reply: m.id) }
        switch auth.authenticate(token: m.token, from: peer) {
        case .success(let client):
            // The same client again keeps its session, polls and lock included.
            if let s = session, s.clientID == client.id {
                return sendAuthOk(s, role: s.role, reply: m.id, token: nil)
            }
            openSession(cid: client.id, role: client.role, reply: m.id, token: nil)
        case .failure(let e):
            emit(err(m.id, authErrorCode(e)))
        }
    }

    private func handleAuthPair(_ m: LinkAuthPair) {
        hub.withAuthModeGate { mode in pair(m, mode: mode) }
        closeReplacedSession()
    }

    private func pair(_ m: LinkAuthPair, mode: LinkAuthMode) {
        if mode == .none { return confirmOpenAccess(reply: m.id) }
        switch auth.pair(pin: m.pin, clientName: m.name,
                         requestedRole: m.role ?? .control, from: peer) {
        case .success(let result):
            openSession(cid: result.client.id, role: result.client.role, reply: m.id, token: result.token)
        case .failure(let e):
            emit(err(m.id, authErrorCode(e)))
        }
    }

    /// `none` mode: every connection is admin and needs no PIN or token
    /// (spec 6.1).  An auth message there is a courtesy for learning the
    /// session id, so it answers with the session opened at hello, still
    /// admin, rather than replacing it and dropping its polls and lock.
    private func confirmOpenAccess(reply: Int) {
        guard let s = session else {
            return openSession(cid: nil, role: .admin, reply: reply, token: nil)
        }
        s.role = .admin
        sendAuthOk(s, role: .admin, reply: reply, token: nil)
    }

    /// Open the hub session this connection will drive.  A second successful
    /// authentication as another client closes the first session, so its
    /// subscriptions, locks and callbacks do not outlive it; that close waits
    /// for `closeReplacedSession`, outside the auth-mode gate, since releasing
    /// polls can wait on a device read.  `reply` is the request id to answer
    /// with an ok, or nil when the session opens silently (open access on hello).
    private func openSession(cid: Int?, role: LinkRole, reply: Int?, token: String?) {
        if let old = session { replacedSession = old }
        let s = hub.openSession(role: role, clientID: cid)
        self.session = s
        wireSessionCallbacks(s)
        if let id = reply { sendAuthOk(s, role: role, reply: id, token: token) }
    }

    private func sendAuthOk(_ s: LinkHubSession, role: LinkRole, reply id: Int, token: String?) {
        // 1.3: denied_ids carries command IDs; denied ([bRequest, dir]) is
        // always empty, since a bRequest cannot name a paged command.
        let descriptor = LinkPolicyDescriptor(
            denied: [],
            deniedIDs: policy.denied(for: role).map { [Int($0.id), Int($0.direction == .set ? 0 : 1)] })
        let body = LinkAuthOkBody(session: Int(s.id), role: role, token: token, policy: descriptor)
        sendOk(id: id, body: body)
    }

    private func wireSessionCallbacks(_ s: LinkHubSession) {
        // Revoked while connected: the hub has already closed the session;
        // drop our reference so nothing routes, and close with code 4002.
        // The revocation comes from the main actor, so hop to our loop.
        s.onClosedByHub = { [weak self, weak s] in
            self?.perform { [weak self, weak s] in
                guard let self = self, let s = s, self.session === s else { return }
                self.session = nil
                self.emit(.close(4002))
            }
        }
        s.onNotify = { [weak self] frame in self?.emit(.binary(LinkFrame.notify(frame).encode())) }
        s.onResync = { [weak self] frame in self?.emit(.binary(LinkFrame.resync(frame).encode())) }
        s.onPoll = { [weak self] frame in self?.emit(.binary(LinkFrame.poll(frame).encode())) }
        s.onPollError = { [weak self] event in self?.send(.pollError(event)) }
        s.onDeviceEvent = { [weak self] event in self?.handleDeviceEvent(event) }
    }

    // MARK: - Commands

    private func handleCommand(_ req: LinkCmdRequest, session: LinkHubSession, slot: UInt64) {
        guard req.payload.count <= Self.maxPayload, req.wLength <= UInt16(Self.maxPayload) else {
            return reply(slot, LinkCmdResponse(tag: req.tag, status: .tooLarge))
        }
        hub.submit(req, from: session.id) { [weak self] response in
            self?.reply(slot, response)
        }
    }

    // MARK: - Device inventory

    private func handleDeviceList(_ m: LinkDeviceListRequest) {
        let devices = hub.registry.devices.map { linkDeviceInfo($0) }
        sendOk(id: m.id, body: LinkDeviceListBody(devices: devices))
    }

    private func handleSnapshot(_ m: LinkDeviceSnapshotRequest) {
        guard let session, let handle = Self.deviceHandle(m.handle) else {
            return emit(err(m.id, LinkErrorCode.noDevice))
        }
        hub.snapshot(handle: handle, for: session.id) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let snap):
                let ageMs = max(0, Int(Date().timeIntervalSince(snap.updatedAt) * 1000))
                let body = LinkSnapshotBody(handle: m.handle, wireVersion: snap.wireVersion, ageMs: ageMs,
                                            bulkB64: snap.bulk.base64EncodedString(),
                                            statusB64: snap.status?.base64EncodedString())
                self.sendOk(id: m.id, body: body)
            case .failure(let status):
                self.emit(self.err(m.id, LinkHub.pollErrorCode(status)))
            }
        }
    }

    /// A handle from JSON as the byte binary frames carry, or nil when it is
    /// outside that range and so names no device.
    private static func deviceHandle(_ handle: Int) -> UInt8? {
        (0...255).contains(handle) ? UInt8(handle) : nil
    }

    private func handleRename(_ m: LinkDeviceRename) {
        guard role != .viewer, let session else { return emit(err(m.id, LinkErrorCode.denied)) }
        hub.renameDevice(handle: UInt8(truncatingIfNeeded: m.handle), to: m.name,
                         from: session.id) { [weak self] status in
            guard let self else { return }
            switch status {
            case .ok:       self.sendOk(id: m.id, body: [String: JSONValue]())
            case .locked:   self.emit(self.err(m.id, LinkErrorCode.locked))
            case .noDevice: self.emit(self.err(m.id, LinkErrorCode.noDevice))
            case .denied:   self.emit(self.err(m.id, LinkErrorCode.denied))
            case .busy, .rateLimited: self.emit(self.err(m.id, LinkErrorCode.busy))
            default:        self.emit(self.err(m.id, LinkErrorCode.internalError))
            }
        }
    }

    private func handleDeviceEvent(_ event: DeviceRegistryEvent) {
        switch event {
        case .added(let d):   send(.deviceAdded(LinkDeviceEvent(device: linkDeviceInfo(d))))
        case .changed(let d): send(.deviceChanged(LinkDeviceEvent(device: linkDeviceInfo(d))))
        case .removed(let h, let s):
            send(.deviceRemoved(LinkDeviceRemoved(handle: Int(h), serial: s)))
        }
    }

    // MARK: - Polls

    private func handlePollSubscribe(_ m: LinkPollSubscribe) {
        guard let session = session else { return }
        // Spec 7.6: `len` must not be 0 (a GET of nothing) and must fit a GET.
        if let bad = m.polls.first(where: { $0.len <= 0 || $0.len > Self.maxPayload }) {
            return emit(err(m.id, LinkErrorCode.badRequest, "slot \(bad.slot): len must be 1 to \(Self.maxPayload)"))
        }
        guard let handle = Self.deviceHandle(m.handle) else {
            return emit(err(m.id, LinkErrorCode.noDevice))
        }
        // A legacy board takes no paged command, polls included (spec 7.4).
        guard !hub.isLegacy(handle: handle) else {
            return emit(err(m.id, LinkErrorCode.unsupported))
        }
        let requests = m.polls.map { p in
            (slot: p.slot,
             spec: PollScheduler.PollSpec(handle: handle,
                                          req: UInt8(truncatingIfNeeded: p.req),
                                          wValue: UInt16(truncatingIfNeeded: p.val),
                                          wIndex: UInt16(truncatingIfNeeded: p.idx),
                                          len: UInt16(p.len)),
             hz: Double(p.hz))
        }
        guard let granted = hub.subscribePolls(session: session.id, handle: handle, requests: requests) else {
            return emit(err(m.id, LinkErrorCode.noDevice))
        }
        sendOk(id: m.id, body: LinkPollSubscribeBody(
            granted: granted.map { LinkPollGrant(slot: $0.slot, hz: Int($0.grantedHz.rounded())) }))
    }

    private func handlePollUnsubscribe(_ m: LinkPollUnsubscribe) {
        guard let session = session else { return }
        hub.unsubscribePolls(session: session.id, slots: m.slots)
        sendOk(id: m.id, body: [String: JSONValue]())
    }

    // MARK: - Locks

    /// Longest lock a client may take.  The local UI is not exempt from
    /// locks, so an uncapped timeout would let any client freeze it for days.
    static let maxLockTimeoutMs = 60_000

    private func handleLockAcquire(_ m: LinkLockAcquire) {
        guard let session = session else { return }
        // A viewer cannot write, so a lock would only block everyone else.
        guard role != .viewer else { return emit(err(m.id, LinkErrorCode.denied)) }
        let requested = m.timeoutMs ?? 10000
        guard requested >= 0 else {
            return emit(err(m.id, LinkErrorCode.badRequest, "timeout_ms must not be negative"))
        }
        let granted = min(requested, Self.maxLockTimeoutMs)
        guard let handle = Self.deviceHandle(m.handle) else {
            return emit(err(m.id, LinkErrorCode.noDevice))
        }
        let status = hub.acquireLock(session: session.id, handle: handle,
                                     timeout: Double(granted) / 1000.0)
        if status == .ok {
            sendOk(id: m.id, body: ["timeout_ms": .number(Double(granted))])
        } else {
            emit(err(m.id, LinkHub.pollErrorCode(status)))
        }
    }

    private func handleLockRelease(_ m: LinkLockRelease) {
        guard let session = session else { return }
        guard let handle = Self.deviceHandle(m.handle) else {
            return emit(err(m.id, LinkErrorCode.noDevice))
        }
        let status = hub.releaseLock(session: session.id, handle: handle)
        if status == .ok {
            sendOk(id: m.id, body: [String: JSONValue]())
        } else {
            emit(err(m.id, LinkHub.pollErrorCode(status)))
        }
    }

    // MARK: - Admin: client and hub management

    private func handleAuthList(_ m: LinkAuthList) {
        guard role == .admin else { return emit(err(m.id, LinkErrorCode.denied)) }
        let online = hub.onlineClientIDs
        let clients = auth.clients.map {
            LinkAuthClient(cid: $0.id, name: $0.name, role: $0.role,
                           created: $0.created, lastSeen: $0.lastSeen, online: online.contains($0.id))
        }
        sendOk(id: m.id, body: LinkAuthListBody(clients: clients))
    }

    private func handleAuthRevoke(_ m: LinkAuthRevoke) {
        guard role == .admin else { return emit(err(m.id, LinkErrorCode.denied)) }
        auth.revoke(cid: m.cid)
        sendOk(id: m.id, body: [String: JSONValue]())
    }

    private func handleAuthSetRole(_ m: LinkAuthSetRole) {
        guard role == .admin else { return emit(err(m.id, LinkErrorCode.denied)) }
        auth.setRole(cid: m.cid, role: m.role)
        sendOk(id: m.id, body: [String: JSONValue]())
    }

    private func handleHubStats(_ m: LinkHubStatsRequest) {
        guard role == .admin else { return emit(err(m.id, LinkErrorCode.denied)) }
        sendOk(id: m.id, body: LinkHubStatsBody(sessions: hub.remoteSessionCount, uptimeS: Int(hub.uptime),
                                                devices: hub.deviceStats()))
    }

    private func handleHubRename(_ m: LinkHubRename) {
        guard role == .admin else { return emit(err(m.id, LinkErrorCode.denied)) }
        auth.hubName = m.name
        sendOk(id: m.id, body: [String: JSONValue]())
    }

    // MARK: - Helpers

    private func isWiFiDevice(_ handle: Int) -> Bool {
        guard let h = Self.deviceHandle(handle) else { return false }
        return hub.registry.device(handle: h)?.info.link.isWireless == true
    }

    private func linkDeviceInfo(_ d: RegisteredDevice) -> LinkDeviceInfo {
        LinkDeviceInfo(handle: Int(d.handle), serial: d.info.serial, name: d.name,
                       platform: Int(d.info.platform), fw: d.info.firmware,
                       fwBeta: d.info.firmwareBeta, outputs: d.info.outputs, inputs: d.info.inputs,
                       wireVersion: d.info.wireVersion,
                       state: d.state, link: LinkDeviceLinkKind(rawValue: d.info.link.rawValue) ?? .usb,
                       lockedBy: d.lockedBy.map { Int($0) },
                       protocolVersion: d.info.protocolVersion,
                       offlineReason: d.offlineReason?.code, offlineHolder: d.offlineReason?.holder)
    }

    private func send(_ message: LinkMessage) {
        guard let data = try? message.encoded() else { return }
        emit(.text(data))
    }

    private func sendOk<Body: Encodable>(id: Int?, body: Body) {
        guard let ok = try? LinkOk(id: id, body: body) else {
            return emit(err(id, LinkErrorCode.internalError))
        }
        send(.ok(ok))
    }

    private func sendOk(id: Int?, body: [String: JSONValue]) {
        send(.ok(LinkOk(id: id, body: body)))
    }

    private func err(_ id: Int?, _ code: String, _ msg: String? = nil) -> LinkOutbound {
        guard let data = try? LinkMessage.err(LinkErr(id: id, code: code, msg: msg)).encoded() else {
            return .close(4000)
        }
        return .text(data)
    }

    private func authErrorCode(_ e: LinkAuthError) -> String {
        switch e {
        case .rateLimited: return LinkErrorCode.rateLimited
        default:           return LinkErrorCode.unauthenticated
        }
    }

    private func idOf(_ message: LinkMessage) -> Int? { message.id }

    private static var capabilities: [String] {
        var caps = [LinkCapability.cmd.rawValue, LinkCapability.notify.rawValue,
                    LinkCapability.poll.rawValue, LinkCapability.snapshot.rawValue,
                    LinkCapability.lock.rawValue, LinkCapability.rename.rawValue]
        if LinkWebBundle.isPresent { caps.append(LinkCapability.web.rawValue) }
        return caps
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}


// MARK: - Message id accessor

extension LinkMessage {
    /// The request `id` a reply must echo, when the message carries one.
    /// Events and hellos have none.
    var id: Int? {
        switch self {
        case .authToken(let m): return m.id
        case .authPair(let m): return m.id
        case .authList(let m): return m.id
        case .authRevoke(let m): return m.id
        case .authSetRole(let m): return m.id
        case .deviceList(let m): return m.id
        case .deviceRename(let m): return m.id
        case .deviceSnapshot(let m): return m.id
        case .pollSubscribe(let m): return m.id
        case .pollUnsubscribe(let m): return m.id
        case .lockAcquire(let m): return m.id
        case .lockRelease(let m): return m.id
        case .fwInstall(let m): return m.id
        case .hubStats(let m): return m.id
        case .hubRename(let m): return m.id
        case .ok(let m): return m.id
        case .err(let m): return m.id
        case .unknown(_, let id): return id
        default: return nil
        }
    }
}
