//
//  LinkHub.swift
//  DSPi Console
//
//  The gateway.  It owns the one USB device, drives it through the
//  CommandRouter, keeps the DeviceRegistry, SnapshotCache, NotifyRelay and
//  PollScheduler, and holds the sessions (the local UI and remote WebSocket
//  clients) that talk to it.  The decisive property is that the local UI is a
//  session like any other, so ordering, attribution and locks are the same for
//  everyone.  See networking_plan.md Phase 1-3.
//
//  v1 shares the single device Console currently opens, at handle 0.  Multiple
//  concurrently-open USB devices are a deeper USBDevice change and are out of
//  scope; the registry and router are already keyed by handle so that grows in
//  without a redesign here.
//

import Foundation
import Combine

/// A session on the hub: an id, a live role, and the closures that deliver
/// notifications and poll frames to it.  The local UI registers one of these;
/// the WebSocket server registers one per connection.
final class LinkHubSession {
    let id: LinkSessionID
    /// Written by a role change on the main thread, read by every command on
    /// the connection's event loop, hence the lock.
    var role: LinkRole {
        get { roleLock.lock(); defer { roleLock.unlock() }; return storedRole }
        set { roleLock.lock(); storedRole = newValue; roleLock.unlock() }
    }
    private var storedRole: LinkRole
    private let roleLock = NSLock()
    /// The paired client this session authenticated as (`cid`), so a
    /// revocation or role change reaches it while it is connected.  nil for
    /// the local UI and for open-access sessions.  Set before the session is
    /// registered, so a revocation can never miss it.
    let clientID: Int?
    /// Fired when the hub closes the session itself (revocation), so the
    /// transport can close the socket with the right code.
    var onClosedByHub: (() -> Void)?
    /// Delivered on an arbitrary queue.
    var onNotify: ((LinkNotifyFrame) -> Void)?
    var onResync: ((LinkResyncFrame) -> Void)?
    var onPoll: ((LinkPollFrame) -> Void)?
    /// A subscribed poll failed three times running (spec 8.4).
    var onPollError: ((LinkPollError) -> Void)?
    var onDeviceEvent: ((DeviceRegistryEvent) -> Void)?

    /// POLL frame `tag`: a per-session sequence wrapping at 16 bits, like the
    /// NOTIFY tag (spec 8.4).
    private var pollTag: UInt16 = 0
    private let pollTagLock = NSLock()
    func nextPollTag() -> UInt16 {
        pollTagLock.lock(); defer { pollTagLock.unlock() }
        let tag = pollTag
        pollTag &+= 1
        return tag
    }

    init(id: LinkSessionID, role: LinkRole, clientID: Int? = nil) {
        self.id = id
        self.storedRole = role
        self.clientID = clientID
    }
}

final class LinkHub {
    let policy: LinkPolicy
    let auth: LinkAuthStore
    let registry: DeviceRegistry

    private let usb: USBDevice
    private let snapshot = SnapshotCache()
    private let relay: NotifyRelay

    /// The attached device and its machinery.  Written only through
    /// attachDevice/detachDevice under `deviceLock`; read from any thread.
    private var router: CommandRouter?
    private var scheduler: PollScheduler?
    private var device: HubDevice?
    /// The registry handle of the attached device.  Not a constant: a
    /// replacement board plugged in while the old one is still inside its
    /// offline grace gets the next handle, and routing must follow it.
    private var attachedHandle: UInt8 = 0
    /// The relay's drop count when this device attached, so `hub.stats`
    /// reports drops for this attachment as it does its other counters.
    private var droppedAtAttach = 0
    private let deviceLock = NSLock()

    /// True once a device is attached and its router exists.  This, not the USB
    /// layer's own flag, is what the local transport reports as "connected", so
    /// the view model never sees a device it cannot yet send to.
    private let attachedSubject = CurrentValueSubject<Bool, Never>(false)
    var isDeviceAttached: Bool { attachedSubject.value }
    var isDeviceAttachedPublisher: AnyPublisher<Bool, Never> { attachedSubject.eraseToAnyPublisher() }

    /// Sessions by id.  The local UI is always session 1; remote sessions get
    /// ids from 2 up.  Session 0xFFFF is the hub's own internal session, used
    /// for the snapshot reads it issues on its own behalf.
    private var sessions: [LinkSessionID: LinkHubSession] = [:]
    /// Next id to try.  Internal so tests can start it near the wrap.
    var nextSessionID: LinkSessionID = 2
    private let sessionLock = NSLock()

    private var notifyCancellable: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()

    /// For `hub.stats` uptime_s.
    private let startedAt = Date()

    /// Handle of the attached device, or 0 when none is attached.  Clients
    /// and the local transport address commands to this.
    var currentHandle: UInt8 {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return attachedHandle
    }
    static let localSessionID: LinkSessionID = 1
    static let internalSessionID: LinkSessionID = 0xFFFF

    /// How long after a write a host-sourced notification is attributed to
    /// that writer.  USB round trips are milliseconds; this is generous.
    static let attributionWindow: TimeInterval = 0.5

    /// Called after any device event, so the network service can refresh the
    /// DNS-SD TXT record (device count / serials) without polling.
    var onRegistryChange: (() -> Void)?

    /// The devices currently shared (spec 3.1 `n` and `d`, the info endpoint's
    /// `devices`): online ones only.  A device inside its offline grace is not
    /// reachable, and a listed legacy board takes no command.
    var sharedDevices: [RegisteredDevice] {
        registry.devices.filter { $0.state != .offline && !isLegacy(handle: $0.handle) }
    }

    /// Serials of the devices currently shared, for the advertisement.
    var sharedDeviceSerials: [String] { sharedDevices.map { $0.info.serial } }

    /// Number of open sessions, the local UI's included.
    var sessionCount: Int {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return sessions.count
    }

    /// Sessions of network clients only, for `hub.stats` and the status line
    /// (spec 2: a session is one authenticated WebSocket connection).
    var remoteSessionCount: Int {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return sessions.keys.filter { Self.isRemote($0) }.count
    }

    private static func isRemote(_ id: LinkSessionID) -> Bool {
        id != localSessionID && id != internalSessionID
    }

    /// Paired clients with a live session, for `auth.list` `online`.
    var onlineClientIDs: Set<Int> {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return Set(sessions.values.compactMap { $0.clientID })
    }

    /// `notifyQueueDepth` is each session's notification backlog before the
    /// oldest frames drop; tests shrink it to force a drop.
    init(usb: USBDevice, policy: LinkPolicy, auth: LinkAuthStore,
         registry: DeviceRegistry = DeviceRegistry(), notifyQueueDepth: Int = 256) {
        self.usb = usb
        self.policy = policy
        self.auth = auth
        self.registry = registry
        self.relay = NotifyRelay(capacity: notifyQueueDepth)

        registry.onEvent = { [weak self] event in self?.broadcastDeviceEvent(event) }

        // A revoked client is cut off at once; a re-roled one is re-roled at
        // once.  The router reads the session's role on every command.
        auth.onClientRevoked = { [weak self] cid in self?.closeSessions(forClient: cid) }
        auth.onClientRoleChanged = { [weak self] cid, role in self?.setRole(forClient: cid, role) }
        auth.onAuthModeChanged = { [weak self] mode in self?.authModeChanged(to: mode) }

        notifyCancellable = usb.addNotificationObserver { [weak self] note in
            self?.ingest(note)
        }

        // Follow the USB connection.  Every successful open publishes `true`,
        // including a switch from one board to another, which never publishes
        // `false` in between; so the trigger is the connection generation
        // changing, not the flag flipping.  Only a device the USB path attached
        // is detached on a USB drop.
        usb.isConnectedPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                guard let self = self else { return }
                self.usbConnectionChanged(connected: connected, generation: self.usb.generation)
            }
            .store(in: &cancellables)

        // Devices past their offline grace leave the registry.
        reaper = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.registry.reapOffline()
        }
    }

    deinit { reaper?.invalidate() }

    private var reaper: Timer?

    /// Generation of the USB connection the hub is attached to, or still
    /// probing for its identity; nil when USB reports none (or the attached
    /// device did not come from USB, as in tests).  Written on the main queue,
    /// read by the probe loop, hence the lock.
    private var usbGenerationStore: UInt64?
    private let usbGenerationLock = NSLock()
    private var usbGeneration: UInt64? {
        get { usbGenerationLock.lock(); defer { usbGenerationLock.unlock() }; return usbGenerationStore }
        set { usbGenerationLock.lock(); usbGenerationStore = newValue; usbGenerationLock.unlock() }
    }

    /// Builds the HubDevice for the current USB connection; nil means the
    /// device did not answer and is probed again.  Tests replace it to drive
    /// the switch and retry logic without hardware.
    var usbDeviceFactory: ((USBDevice) -> HubDevice?)?

    /// Whether a board that did not attach is settled for good (legacy, or a
    /// newer protocol major), so probing it again is pointless.  Tests replace
    /// it to stand in for a probed legacy board.
    var stopsProbing: (USBDevice) -> Bool = { $0.protocolState.isSettledUnattachable }

    /// Pauses before each identity probe, first one immediate: about 2.5 s in
    /// all, the same patience fetchAll(afterConnect:) has for a board that is
    /// still booting after re-enumeration.  Internal so tests can shorten it.
    var identityRetryDelays: [TimeInterval] = [0, 0.1, 0.2, 0.4, 0.8, 1.0]

    /// Pauses before each retry of a failed warm snapshot read.  Internal so
    /// tests can shorten it.
    var snapshotRetryDelays: [TimeInterval] = [0.5, 1, 2, 4, 8]

    /// The USB connection changed.  `generation` identifies the open; a switch
    /// between boards is a new generation with no `false` in between.  Internal
    /// so tests can drive it.
    func usbConnectionChanged(connected: Bool, generation: UInt64) {
        if connected {
            guard usbGeneration != generation else { return }   // same open
            usbGeneration = generation
            // A switch publishes no `false`, so the old board's router, poller
            // and snapshot would otherwise keep sending to the new board while
            // it is probed, before its protocol is known.
            detachDevice()
            unlistLegacy()
            usbDidConnect(generation: generation)
        } else if usbGeneration != nil {
            usbGeneration = nil
            detachDevice()
            unlistLegacy()
        }
    }

    // MARK: - Device lifecycle

    /// Read the new connection's identity and attach it.  A board that STALLs
    /// or ignores its first SYS.PLATFORM (still booting after a firmware
    /// flash) is probed again with backoff; the loop stops as soon as the
    /// connection it was started for is gone or replaced.
    private func usbDidConnect(generation: UInt64) {
        let usb = self.usb
        let probe: (USBDevice) -> HubDevice? = usbDeviceFactory ?? { usb in
            let fallback = usb.selectedDevice?.serial ?? "unknown"
            return USBHubDevice.readInfo(from: usb, serialFallback: fallback)
                .map { USBHubDevice(usb: usb, info: $0, generation: generation) }
        }
        let delays = identityRetryDelays
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for delay in delays {
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                guard let self = self, self.usbGeneration == generation else { return }
                guard let device = probe(usb) else {
                    // A legacy or newer-protocol board is never attached; it
                    // only publishes its protocol, so stop probing it.  A
                    // legacy board is still listed for remote clients.
                    if self.stopsProbing(usb) {
                        if self.usbDeviceFactory == nil,
                           let info = USBHubDevice.readLegacyInfo(from: usb,
                                                                  serialFallback: usb.selectedDevice?.serial ?? "unknown") {
                            DispatchQueue.main.async {
                                guard self.usbGeneration == generation else { return }
                                self.listLegacy(info)
                            }
                        }
                        return
                    }
                    continue
                }
                DispatchQueue.main.async {
                    guard self.usbGeneration == generation else { return }
                    self.attachDevice(device)
                }
                return
            }
        }
    }

    /// Attach a device: build its router and scheduler, register it, publish
    /// "attached", then warm the snapshot through the router.  Internal so
    /// tests can attach a fake device without USB.
    func attachDevice(_ device: HubDevice) {
        // A switch replaces the device: the old one goes offline (its handle
        // survives the grace window).
        if self.device != nil { detachDevice() }

        // Known before this attach: it is coming back, so clients re-read it.
        let returning = registry.device(serial: device.info.serial) != nil
        let registered = registry.deviceOnline(device.info)
        let router = CommandRouter(handle: registered.handle, device: device, policy: policy)
        let scheduler = PollScheduler(device: device, policy: policy)
        router.otherSessionPolls = { [weak scheduler] codes, excluding in
            scheduler?.sessionsSubscribed(toAnyOf: codes, excluding: excluding) ?? false
        }
        scheduler.onPoll = { [weak self] session, slot, handle, payload in
            self?.deliverPoll(session: session, slot: slot, handle: handle, payload: payload)
        }
        scheduler.onPollError = { [weak self] session, slot, handle, status in
            self?.deliverPollError(session: session, slot: slot, handle: handle, status: status)
        }
        let dropped = relay.droppedCount
        deviceLock.lock()
        self.device = device
        self.router = router
        self.scheduler = scheduler
        self.attachedHandle = registered.handle
        self.droppedAtAttach = dropped
        deviceLock.unlock()

        attachedSubject.send(true)
        warmSnapshot()
        // Spec 8.6 reason 1, sent when the device is back.  The local UI is
        // left out: it re-reads everything on the attach itself.
        if returning {
            relay.resyncAll(handle: registered.handle,
                            reason: LinkResyncFrame.Reason.deviceReattached.rawValue,
                            excluding: [Self.localSessionID])
        }
        // An accepted write retires the stored entry at once, so adoption runs
        // at most once even if the confirming notify is lost.
        if let name = registry.adoptionName(for: device.info) {
            let serial = device.info.serial
            writeBoardName(name, from: nil) { [weak self] status in
                if status == .ok { self?.registry.adoptionAccepted(serial: serial) }
            }
        }
    }

    /// Detach the current device.  A no-op when nothing is attached.  Sends
    /// no RESYNC: the client learns of the loss from device.changed and
    /// re-reads when the device returns.
    func detachDevice() {
        deviceLock.lock()
        guard device != nil else { deviceLock.unlock(); return }
        let serial = device?.info.serial
        scheduler?.stop()
        scheduler = nil
        // Queued commands answer NO_DEVICE; a local GET blocked on one of them
        // returns instead of waiting on a router nobody will run.
        router?.shutdown()
        router = nil
        device = nil
        attachedHandle = 0
        deviceLock.unlock()

        if let serial = serial { registry.deviceOffline(serial: serial) }
        snapshot.invalidate()
        attachedSubject.send(false)
    }

    private var currentRouter: CommandRouter? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return router
    }

    private var currentScheduler: PollScheduler? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return scheduler
    }

    /// The router of the device at `handle`, or nil when that handle is not
    /// the attached device (unknown, offline, or a listed legacy board).
    private func router(for handle: UInt8) -> CommandRouter? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return device != nil && attachedHandle == handle ? router : nil
    }

    private func scheduler(for handle: UInt8) -> PollScheduler? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return device != nil && attachedHandle == handle ? scheduler : nil
    }

    /// The attached device's handle, or nil when none is attached.
    private var attachedDeviceHandle: UInt8? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return device != nil ? attachedHandle : nil
    }

    // MARK: - Notifications

    /// Take one notification from the device: attribute it, patch the cache,
    /// fan it out.  Internal so tests can feed packets without USB.
    func ingest(_ note: LinkNotification) {
        // Only the attached device's packets have a handle to carry.  One that
        // arrives while a board is still being probed, or from a legacy board
        // the hub never attaches, would be published under a handle that is
        // 0 or belongs to another (offline) device, so it is dropped.
        guard let handle = attachedDeviceHandle else { return }

        // The USB reader marks a packet as host-written; only the hub knows
        // which session that host write belonged to.
        let origin: LinkSessionID = note.isHostSourced
            ? (currentRouter?.consumeAttribution(within: Self.attributionWindow) ?? 0)
            : 0
        let attributed = LinkNotification(packet: note.packet, origin: origin, receivedAt: note.receivedAt)

        // BULK_INVALIDATED (event 0x03) means re-read; a PARAM_CHANGED patches
        // the cache in place.  Either way, fan it out verbatim.
        if note.eventID == 0x03 {
            snapshot.invalidate()
            refreshSnapshotSoon()
        } else if note.eventID == NOTIFY_EVT_DEVICE_NAME {
            noteBoardName(note.packet)
        } else {
            snapshot.applyParamChange(packet: note.packet)
        }
        relay.publish(handle: handle, notification: attributed)
    }

    private func noteBoardName(_ packet: Data) {
        guard packet.count >= NOTIFY_INPUT_SOURCE_NAME_SIZE else { return }
        let start = packet.startIndex
        let name = DSPViewModel.decodeInputSourceName(packet[(start + 8)..<(start + NOTIFY_INPUT_SOURCE_NAME_SIZE)])
        deviceLock.lock()
        let serial = device?.info.serial
        deviceLock.unlock()
        if let serial { registry.boardNameStored(serial: serial, name: name) }
    }

    // MARK: - Device names

    /// `device.rename`: on name-capable firmware write the board (the notify
    /// then updates the registry); otherwise keep the hub-stored name as before.
    /// An unknown handle, or a name-capable board that is not attached, answers
    /// NO_DEVICE: the board's own name would override a stored one on return.
    func renameDevice(handle: UInt8, to name: String, from sessionID: LinkSessionID,
                      completion: @escaping (LinkStatus) -> Void) {
        guard let known = registry.device(handle: handle) else { return completion(.noDevice) }
        deviceLock.lock()
        let attached = device != nil && attachedHandle == handle
        deviceLock.unlock()
        if known.info.boardName != nil {
            guard attached else { return completion(.noDevice) }
            return writeBoardName(DeviceRegistry.boardName(from: name), from: sessionID,
                                  completion: completion)
        }
        registry.rename(handle: handle, to: name)
        completion(.ok)
    }

    /// Send SYS.DEVICE_NAME through the router, as the given session or as
    /// the hub itself (nil) for adoption.
    private func writeBoardName(_ ascii: String, from sessionID: LinkSessionID?,
                                completion: @escaping (LinkStatus) -> Void) {
        var payload = Data(count: DEVICE_NAME_LEN)
        payload.replaceSubrange(0..<ascii.utf8.count, with: Data(ascii.utf8))
        let req = LinkCmdRequest(tag: 0, handle: currentHandle, direction: .set,
                                 bRequest: VC.SYS.DEVICE_NAME.number, wValue: 0,
                                 wIndex: VC.SYS.DEVICE_NAME.usbIndex,
                                 wLength: UInt16(payload.count), payload: payload)
        if let sessionID {
            // As the requesting session, so its role and locks apply (spec 7.4).
            submit(req, from: sessionID) { completion($0.status) }
            return
        }
        guard let router = currentRouter else { return completion(.noDevice) }
        let internalSession = RouterSession(id: Self.internalSessionID, role: .admin,
                                            exemptFromInflightCap: true)
        router.submit(req, session: internalSession) { completion($0.response.status) }
    }

    // MARK: - Snapshot

    private static func bulkRead(handle: UInt8) -> LinkCmdRequest {
        LinkCmdRequest(tag: 0, handle: handle, direction: .get,
                       bRequest: VC.STORE.ALL_PARAMS.number, wValue: 0,
                       wIndex: VC.STORE.ALL_PARAMS.usbIndex,
                       wLength: BULK_PARAMS_SIZE)
    }

    /// Read the bulk blob through the router as the hub's internal session, so
    /// it takes its turn in the device's order and respects locks like any
    /// other command, and store it in the cache.  A failed read (busy, locked,
    /// a timeout) is retried with backoff while the same device stays attached.
    private func warmSnapshot(attempt: Int = 0) {
        deviceLock.lock()
        let router = self.router, handle = attachedHandle
        deviceLock.unlock()
        guard let router else { return }
        let epoch = snapshot.epoch
        let internalSession = RouterSession(id: Self.internalSessionID, role: .admin,
                                            exemptFromInflightCap: true)
        router.submit(Self.bulkRead(handle: handle), session: internalSession) { [weak self, weak router] result in
            guard let self else { return }
            let response = result.response
            if response.status == .ok, !response.payload.isEmpty {
                self.snapshot.setBulk(response.payload, ifEpoch: epoch)
                return
            }
            // NO_DEVICE means the board is gone; its successor warms itself.
            guard response.status != .noDevice, attempt < self.snapshotRetryDelays.count else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + self.snapshotRetryDelays[attempt]) {
                [weak self, weak router] in
                guard let self, let router, self.currentRouter === router, !self.snapshot.hasBulk else { return }
                self.warmSnapshot(attempt: attempt + 1)
            }
        }
    }

    /// Re-read the bulk blob a moment after an invalidation so the cache is
    /// warm again without racing the firmware's own settle.
    private func refreshSnapshotSoon() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.warmSnapshot()
        }
    }

    func currentSnapshot() -> DeviceSnapshot? { snapshot.snapshot() }

    /// `device.snapshot` (spec 7.5) for `handle`.  A warm cache answers at
    /// once.  A cold one (a BULK_INVALIDATED whose re-read has not landed, or a
    /// warm read that failed) is read on demand, as the requesting session so
    /// its role and the device's lock apply as to any command.  The completion
    /// runs on an arbitrary queue.
    func snapshot(handle: UInt8, for sessionID: LinkSessionID,
                  completion: @escaping (Result<DeviceSnapshot, LinkStatus>) -> Void) {
        if isLegacy(handle: handle) { return completion(.failure(.unsupported)) }
        guard let session = session(sessionID), let router = router(for: handle) else {
            return completion(.failure(.noDevice))
        }
        if let cached = snapshot.snapshot() { return completion(.success(cached)) }
        let epoch = snapshot.epoch
        router.submit(Self.bulkRead(handle: handle), session: routerSession(session)) { [weak self] result in
            let response = result.response
            guard response.status == .ok, let first = response.payload.first else {
                return completion(.failure(response.status == .ok ? .error : response.status))
            }
            self?.snapshot.setBulk(response.payload, ifEpoch: epoch)
            completion(.success(DeviceSnapshot(wireVersion: Int(first), bulk: response.payload,
                                               status: nil, updatedAt: Date())))
        }
    }

    // MARK: - Sessions

    /// Register a session.  The local UI passes `localSessionID`; remote
    /// sessions omit the id and get the next free one.
    func openSession(role: LinkRole, id: LinkSessionID? = nil, clientID: Int? = nil) -> LinkHubSession {
        sessionLock.lock()
        let sid = id ?? allocateSessionIDLocked()
        let session = LinkHubSession(id: sid, role: role, clientID: clientID)
        sessions[sid] = session
        sessionLock.unlock()

        relay.addSession(sid,
                         deliver: { [weak session] frame in session?.onNotify?(frame) },
                         resync: { [weak session] frame in session?.onResync?(frame) })
        return session
    }

    /// Caller holds `sessionLock`.  The counter wraps, and one socket can
    /// re-authenticate indefinitely, so skip the reserved ids and any still
    /// open: landing on 1 would replace the local UI's entry.
    private func allocateSessionIDLocked() -> LinkSessionID {
        while true {
            let n = nextSessionID
            nextSessionID &+= 1
            if n == 0 || n == Self.localSessionID || n == Self.internalSessionID { continue }
            if sessions[n] == nil { return n }
        }
    }

    func closeSession(_ id: LinkSessionID) {
        sessionLock.lock()
        let closing = sessions.removeValue(forKey: id)
        sessionLock.unlock()
        release(closing, id: id)
    }

    /// Everything a closed session held, once it is out of `sessions`.
    private func release(_ closing: LinkHubSession?, id: LinkSessionID) {
        // Callbacks are owned by the session and can capture it (or the
        // transport that owns it); clearing them here is what lets a closed
        // session deallocate.
        closing?.onNotify = nil
        closing?.onResync = nil
        closing?.onPoll = nil
        closing?.onPollError = nil
        closing?.onDeviceEvent = nil
        closing?.onClosedByHub = nil
        relay.removeSession(id)
        currentScheduler?.unsubscribeAll(session: id)
        deviceLock.lock()
        let router = self.router, handle = attachedHandle
        deviceLock.unlock()
        if let router {
            router.sessionDidClose(id)
            publishLockHolder(of: router, handle: handle)
        }
    }

    /// Close every session that authenticated as this client, telling each
    /// one so its socket closes with the revocation code.
    func closeSessions(forClient cid: Int) {
        sessionLock.lock()
        let victims = sessions.values.filter { $0.clientID == cid }
        sessionLock.unlock()
        closeByHub(victims)
    }

    private func closeByHub(_ victims: [LinkHubSession]) {
        for s in victims {
            let tellTransport = s.onClosedByHub   // closeSession clears it
            closeSession(s.id)
            tellTransport?()
        }
    }

    /// Serialises reading the auth mode and opening or elevating a session
    /// against `authModeChanged`.  The mode is written before the change is
    /// announced, so a session opened under the gate on the old mode is
    /// already registered when the change's snapshot is taken, and a session
    /// opened after it sees the new mode.  Never held across device I/O.
    private let authModeGate = NSLock()

    func withAuthModeGate<T>(_ body: (LinkAuthMode) -> T) -> T {
        authModeGate.lock(); defer { authModeGate.unlock() }
        return body(auth.authMode)
    }

    /// Fired after a session closed by a mode change has been released.
    /// Tests use it, since that release runs off the calling thread.
    var onModeChangeClosed: (() -> Void)?

    /// The local auth mode changed (spec 7.12; every token is already
    /// revoked by the store).  Open access keeps every session and makes it
    /// admin.  Requiring pairing closes every network session with 4002 so
    /// each client pairs again; the local UI stays.  The sessions leave the
    /// table at once, so nothing more routes for them, but are released off
    /// this thread: unsubscribing their polls can wait on a device read.
    func authModeChanged(to mode: LinkAuthMode) {
        let victims: [LinkHubSession] = withAuthModeGate { _ in
            sessionLock.lock(); defer { sessionLock.unlock() }
            let remote = sessions.values.filter { Self.isRemote($0.id) }
            switch mode {
            case .none:
                for s in remote { s.role = .admin }
                return []
            case .pin:
                for s in remote { sessions[s.id] = nil }
                return Array(remote)
            }
        }
        guard !victims.isEmpty else { return }
        let closing = victims.map { ($0, $0.onClosedByHub) }   // release clears it
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            for (s, tellTransport) in closing {
                self.release(s, id: s.id)
                tellTransport?()
            }
            self.onModeChangeClosed?()
        }
    }

    /// Apply a role change to every live session of this client.  Takes
    /// effect on the next command, since the router reads the role each time.
    func setRole(forClient cid: Int, _ role: LinkRole) {
        sessionLock.lock()
        for s in sessions.values where s.clientID == cid { s.role = role }
        sessionLock.unlock()
    }

    private func session(_ id: LinkSessionID) -> LinkHubSession? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return sessions[id]
    }

    private func routerSession(_ session: LinkHubSession) -> RouterSession {
        RouterSession(id: session.id, role: session.role,
                      exemptFromInflightCap: session.id == Self.localSessionID)
    }

    // MARK: - Command submission

    /// Submit one command on behalf of a session.  The completion runs on an
    /// arbitrary queue.  A command for a handle the hub does not have, or while
    /// no device is attached, answers NO_DEVICE.
    func submit(_ request: LinkCmdRequest, from sessionID: LinkSessionID,
                completion: @escaping (LinkCmdResponse) -> Void) {
        // A legacy board takes nothing paged, and nothing is forwarded to it
        // (spec 7.4): it would run an unrelated 1.1.6 opcode.
        if isLegacy(handle: request.handle) {
            return completion(LinkCmdResponse(tag: request.tag, status: .unsupported))
        }
        guard let session = session(sessionID), let router = router(for: request.handle) else {
            return completion(LinkCmdResponse(tag: request.tag, status: .noDevice))
        }
        router.submit(request, session: routerSession(session)) { result in
            completion(result.response)
        }
    }

    /// The handle of a listed legacy board, which the hub never attaches.
    /// Written on the main queue, read from any.
    private var legacyHandleStore: UInt8?
    private var legacySerial: String?
    private let legacyLock = NSLock()

    func isLegacy(handle: UInt8) -> Bool {
        legacyLock.lock(); defer { legacyLock.unlock() }
        return legacyHandleStore == handle
    }

    /// List a legacy board, with the version from its old GET_PLATFORM, so a
    /// client sees it and why it cannot be driven (spec 7.4).  Main queue.
    /// Internal so tests can list one without USB.
    func listLegacy(_ info: HubDeviceInfo) {
        let registered = registry.deviceOnline(info)
        legacyLock.lock()
        legacyHandleStore = registered.handle
        legacySerial = info.serial
        legacyLock.unlock()
        // The registry event above fired before the handle was known to be
        // legacy; tell the advertiser again now that it is left out.
        onRegistryChange?()
    }

    /// Main queue.
    private func unlistLegacy() {
        legacyLock.lock()
        let serial = legacySerial
        legacyHandleStore = nil
        legacySerial = nil
        legacyLock.unlock()
        if let serial { registry.deviceOffline(serial: serial) }
    }

    // MARK: - Polls and locks

    /// Subscribe a session's polls on one device (`handle`, or the handle the
    /// polls name).  nil when the session is unknown or the handle is not the
    /// attached device's, which the client hears as `no_device` (spec 7.6).
    func subscribePolls(session: LinkSessionID, handle: UInt8? = nil,
                        requests: [(slot: Int, spec: PollScheduler.PollSpec, hz: Double)])
        -> [(slot: Int, grantedHz: Double)]? {
        guard let s = self.session(session),
              let handle = handle ?? requests.first?.spec.handle ?? attachedDeviceHandle,
              requests.allSatisfy({ $0.spec.handle == handle }),
              let scheduler = scheduler(for: handle) else { return nil }
        let granted = scheduler.subscribe(session: session, role: s.role, requests: requests)
        // A detach between the lookup and the call stopped this scheduler,
        // which grants 0 Hz; that is the device going away, so no_device.
        guard self.scheduler(for: handle) === scheduler else { return nil }
        return granted
    }

    func unsubscribePolls(session: LinkSessionID, slots: [Int]) {
        currentScheduler?.unsubscribe(session: session, slots: slots)
    }

    /// `lock.acquire` on `handle`: OK, LOCKED while another session holds it,
    /// NO_DEVICE when the handle is not the attached device, UNSUPPORTED for a
    /// listed legacy board.
    func acquireLock(session: LinkSessionID, handle: UInt8, timeout: TimeInterval) -> LinkStatus {
        if isLegacy(handle: handle) { return .unsupported }
        guard let router = router(for: handle) else { return .noDevice }
        guard router.acquireLock(session: session, timeout: timeout) else { return .locked }
        publishLockHolder(of: router, handle: handle)
        // Detached in the meantime: the lock went with the router.
        guard self.router(for: handle) === router else { return .noDevice }
        // The router lets a lock lapse silently; check back after the
        // deadline so device.changed stops naming a holder that has gone.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout + 0.05) {
            [weak self, weak router] in
            guard let self, let router else { return }
            self.publishLockHolder(of: router, handle: handle)
        }
        return .ok
    }

    /// `lock.release` on `handle`; a no-op unless this session holds it.
    @discardableResult
    func releaseLock(session: LinkSessionID, handle: UInt8) -> LinkStatus {
        if isLegacy(handle: handle) { return .unsupported }
        guard let router = router(for: handle) else { return .noDevice }
        router.releaseLock(session: session)
        publishLockHolder(of: router, handle: handle)
        return .ok
    }

    /// Mirror `router`'s lock holder into the registry's `locked_by`.  A detach
    /// that lands between the router call and this write has already marked
    /// the entry offline with no holder; the write would put one back, so if
    /// `router` is no longer the device at `handle`, write what the current
    /// one (if any) has instead.
    private func publishLockHolder(of router: CommandRouter, handle: UInt8) {
        registry.setLockHolder(handle: handle, session: router.currentLockHolder)
        let current = self.router(for: handle)
        if current !== router {
            registry.setLockHolder(handle: handle, session: current?.currentLockHolder)
        }
    }

    /// The local UI's lock, always on the attached device.
    @discardableResult
    func acquireLock(session: LinkSessionID, timeout: TimeInterval) -> Bool {
        acquireLock(session: session, handle: currentHandle, timeout: timeout) == .ok
    }

    func releaseLock(session: LinkSessionID) {
        releaseLock(session: session, handle: currentHandle)
    }

    // MARK: - Stats

    var uptime: TimeInterval { Date().timeIntervalSince(startedAt) }

    /// `hub.stats` per-device counters (spec 7.9) for the attached device.
    /// They start again at each attach.
    func deviceStats() -> [LinkHubDeviceStats] {
        deviceLock.lock()
        let router = self.router, handle = attachedHandle, baseline = droppedAtAttach
        deviceLock.unlock()
        guard let router else { return [] }
        let s = router.stats
        return [LinkHubDeviceStats(handle: Int(handle), cmds: s.commands, errors: s.errors,
                                   avgRttMs: s.executed > 0 ? s.totalExecTime / Double(s.executed) * 1000 : 0,
                                   notifyDropped: relay.droppedCount - baseline)]
    }

    // MARK: - Fan-out helpers

    private func deliverPoll(session: LinkSessionID, slot: Int, handle: UInt8, payload: Data) {
        guard let s = self.session(session) else { return }
        s.onPoll?(LinkPollFrame(tag: s.nextPollTag(), handle: handle, slot: UInt8(slot), payload: payload))
    }

    private func deliverPollError(session: LinkSessionID, slot: Int, handle: UInt8, status: LinkStatus) {
        guard let s = self.session(session) else { return }
        s.onPollError?(LinkPollError(handle: Int(handle), slot: slot,
                                     code: Self.pollErrorCode(status),
                                     msg: String(format: "poll failing with status 0x%02X", status.rawValue)))
    }

    /// The spec 7.1 code for a failing poll's last status (spec 8.4 reuses
    /// that vocabulary). Anything without a closer match is `internal`.
    static func pollErrorCode(_ status: LinkStatus) -> String {
        switch status {
        case .noDevice:                       return LinkErrorCode.noDevice
        case .busy, .vcBusy, .timeout:        return LinkErrorCode.busy
        case .rateLimited:                    return LinkErrorCode.rateLimited
        case .locked:                         return LinkErrorCode.locked
        case .denied:                         return LinkErrorCode.denied
        case .unsupported, .vcUnknown,
             .vcDirection, .vcBlocked:        return LinkErrorCode.unsupported
        default:                              return LinkErrorCode.internalError
        }
    }

    private func broadcastDeviceEvent(_ event: DeviceRegistryEvent) {
        sessionLock.lock(); let all = Array(sessions.values); sessionLock.unlock()
        for s in all { s.onDeviceEvent?(event) }
        onRegistryChange?()
    }
}
