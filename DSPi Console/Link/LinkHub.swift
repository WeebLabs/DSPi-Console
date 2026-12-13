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
import AppKit
import Combine
import os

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
    private static let log = Logger(subsystem: "WeebLabs.DSPi-Console", category: "link")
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
    private var device: HubLinkSlot?
    /// The wireless path (Wi-Fi or BLE) the attached device runs over, nil on USB.
    private var wifiPath: WiFiDevicePath?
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

    /// The attached device and the link it runs over; nil when none is.  A
    /// handover changes `link` with no detach in between.  Sent on main.
    private let attachmentSubject = CurrentValueSubject<HubAttachment?, Never>(nil)
    var attachment: HubAttachment? { attachmentSubject.value }
    var attachmentPublisher: AnyPublisher<HubAttachment?, Never> { attachmentSubject.eraseToAnyPublisher() }

    /// The serial a person picked over a wireless link: being connected, or
    /// attached there.  Automatic connects never set it.  Main queue.
    private let wifiFocusSubject = CurrentValueSubject<String?, Never>(nil)
    var wifiFocus: String? { wifiFocusSubject.value }
    var wifiFocusPublisher: AnyPublisher<String?, Never> { wifiFocusSubject.eraseToAnyPublisher() }

    /// Why the Wi-Fi link was lost or never came up, for the status row.
    private let wifiErrorSubject = CurrentValueSubject<String?, Never>(nil)
    var wifiErrorPublisher: AnyPublisher<String?, Never> { wifiErrorSubject.eraseToAnyPublisher() }

    /// The device's refusal of this Mac, kept after the drop it caused until
    /// a link comes up again or the user picks another device.
    private let wifiAccessProblemSubject = CurrentValueSubject<WiFiAccessProblem?, Never>(nil)
    var wifiAccessProblem: WiFiAccessProblem? { wifiAccessProblemSubject.value }
    var wifiAccessProblemPublisher: AnyPublisher<WiFiAccessProblem?, Never> {
        wifiAccessProblemSubject.eraseToAnyPublisher()
    }

    /// Another controller holds a device this Mac wanted over Wi-Fi: refused on
    /// connect, or taken from it.  Shown with Take Control until a person acts.
    private let wifiConflictSubject = CurrentValueSubject<WiFiControlConflict?, Never>(nil)
    var wifiConflict: WiFiControlConflict? { wifiConflictSubject.value }
    var wifiConflictPublisher: AnyPublisher<WiFiControlConflict?, Never> { wifiConflictSubject.eraseToAnyPublisher() }
    /// The no-ping-pong ledger: serials another controller holds against this
    /// Mac.  While listed, no retry, handover or reconnect contacts the device;
    /// only Take Control, picking it again, or USB clears an entry.  Main queue.
    private(set) var wifiHeldElsewhere: [String: WiFiAccessProblem] = [:]

    /// Liveness of the Wi-Fi path the attached device runs over; idle when
    /// it is on USB or nothing is attached.  Sent on any queue.
    private let wifiLivenessSubject = CurrentValueSubject<WiFiLiveness, Never>(.idle)
    var wifiLivenessPublisher: AnyPublisher<WiFiLiveness, Never> { wifiLivenessSubject.eraseToAnyPublisher() }

    /// Devices reachable over a wireless link now, one entry per serial, on
    /// the link `WirelessLinkOrder` prefers (Wi-Fi first, then Bluetooth).
    private let wifiReachableSubject = CurrentValueSubject<[WiFiReachableDevice], Never>([])
    var wifiReachable: [WiFiReachableDevice] { wifiReachableSubject.value }
    var wifiReachablePublisher: AnyPublisher<[WiFiReachableDevice], Never> { wifiReachableSubject.eraseToAnyPublisher() }
    private var wifiOnlyReachable: [WiFiReachableDevice] = []
    private var bleReachable: [WiFiReachableDevice] = []

    /// Adopted devices' Wi-Fi paths.  nil leaves the hub USB only; the app
    /// sets it once discovery runs.  Main queue.
    var wifiLinks: WiFiLinkCoordinator? {
        didSet { followWiFiLinks() }
    }
    /// BLE paths of units with BLE control on.  nil (no Bluetooth wanted, or
    /// none on this Mac) leaves the hub exactly as without BLE.  Main queue.
    var bleLinks: BLELinkCoordinator? {
        didSet { followBLELinks() }
    }
    /// How long a BLE path has to connect and identify itself.
    var bleConnectWindow: TimeInterval = BLETuning.connectWindow
    /// After a failed move from BLE to Wi-Fi, how long before it is tried again.
    var wifiUpgradeCooldown: TimeInterval = WiFiTuning.autoConnectCooldown
    private var wifiUpgradeFailedAt: [String: Date] = [:]
    /// The path being given up during a move between wireless links; its own
    /// refusals and silence are expected and must not drop the device.
    private var retiringPath: WiFiDevicePath?
    private var bleLinksCancellables = Set<AnyCancellable>()
    /// How long a Wi-Fi path has to identify itself before an attach gives up.
    var wifiConnectWindow: TimeInterval = WiFiTuning.connectWindow
    /// Pause between reconnect attempts after a wireless drop.
    var wifiRetryInterval: TimeInterval = WiFiTuning.reconnectInterval
    /// A device the hub keeps trying to reach over Wi-Fi until `until`, the
    /// end of its offline grace.  Main queue.
    private struct WiFiRetry { let serial: String; let until: Date; let id: UUID }
    private var wifiRetry: WiFiRetry?
    /// The serial being retried, for tests and the status row.
    var wifiRetrySerial: String? { wifiRetry?.serial }
    private var wifiLinksCancellables = Set<AnyCancellable>()
    /// False while something outside the hub owns the choice of device: a
    /// remote device a person picked, or a firmware install.  Main queue.
    var wifiAutoConnectAllowed: () -> Bool = { true }
    /// Pause after a failed automatic connect before that device is tried again.
    var wifiAutoConnectCooldown: TimeInterval = WiFiTuning.autoConnectCooldown
    private var wifiAutoFailedAt: [String: Date] = [:]
    /// Failed automatic connects in a row, per serial.  The last attached
    /// board is waited for through its cooldown only while this stays low.
    private var wifiAutoFailures: [String: Int] = [:]
    /// Keeps the last attached serial across launches, so auto-connect prefers
    /// it.  nil keeps it in memory only (tests).
    var lastAttachedDefaults: UserDefaults? {
        didSet { lastAttachedSerial = lastAttachedDefaults?.string(forKey: Self.lastAttachedKey) }
    }
    static let lastAttachedKey = "LinkHub.lastAttachedSerial"
    private(set) var lastAttachedSerial: String? {
        didSet {
            lastAttachedDefaults?.set(lastAttachedSerial, forKey: Self.lastAttachedKey)
        }
    }
    /// A board Console expects back after a drop it caused or a Mac sleep, while
    /// it is gone.  Every automatic pick, USB, wireless and remote, waits for it.
    /// Any other drop is an unplug and waits for nothing (current_architecture.md).
    private let awaitedSubject = CurrentValueSubject<String?, Never>(nil)
    var awaitedSerial: String? { awaitedSubject.value }
    var awaitedSerialPublisher: AnyPublisher<String?, Never> { awaitedSubject.eraseToAnyPublisher() }
    private var expectation: (serial: String, until: Date, gone: Bool)?
    private var expectationTimer: Timer?
    private var sleepObservers: [NSObjectProtocol] = []
    /// How long an expected board is waited for: a reboot or a wake re-enumerates
    /// in a few seconds.  A firmware install holds the wait for as long as it runs.
    var expectedReturnWindow: TimeInterval = 15
    private var wifiLivenessCancellable: AnyCancellable?
    /// The pending Wi-Fi connect; a newer one or a USB takeover replaces it.
    private var wifiAttempt: UUID?
    /// The path the pending connect runs on.  A superseded attempt leaves it
    /// running when the newer one uses it too (a click during an auto attempt).
    private var wifiAttemptPath: WiFiDevicePath?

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

    static func isRemote(_ id: LinkSessionID) -> Bool {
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
            self?.ingest(note, via: .usb)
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

        // USB keeps a dropped selection only while the hub waits for that board.
        awaitedSubject
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.usb.stopWaiting(unlessFor: $0) }
            .store(in: &cancellables)
        // Also when a board USB was switching to drops before the switch lands.
        usb.availableDevicesPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reviewUSBWait() }
            .store(in: &cancellables)

        let workspace = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in self?.systemWillSleep()
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in self?.systemDidWake()
            },
        ]

        // Devices past their offline grace leave the registry.
        reaper = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.registry.reapOffline()
        }
    }

    deinit {
        reaper?.invalidate()
        expectationTimer?.invalidate()
        sleepObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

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
            if !keepsWirelessHold(forUSBSerial: usb.selectedDevice?.serial) { detachDevice() }
            unlistLegacy()
            updateAwaited()   // a board never attached (legacy) is back once USB reopens it
            usbDidConnect(generation: generation)
        } else if usbGeneration != nil {
            usbGeneration = nil
            unlistLegacy()
            // Losing USB almost always means the board lost power: no wireless failover.
            if let link = attachedLink, !link.isWireless { detachDevice() }
            reviewUSBWait()
        }
    }

    /// The board held over a wireless link: a person's pick, else an automatic attachment.
    private var heldOverWireless: String? {
        wifiFocus ?? attachment.flatMap { $0.link.isWireless ? $0.serial : nil }
    }

    /// Whether a device on a wireless link stays attached while a USB board is
    /// probed.  A person's pick outlasts any USB board; an automatic connect
    /// outlasts only its own board, which then moves to USB in place.
    private func keepsWirelessHold(forUSBSerial serial: String?) -> Bool {
        wifiFocus != nil || (heldOverWireless != nil && heldOverWireless == serial)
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
                    self.usbDeviceReady(device)
                }
                return
            }
        }
    }

    /// Attach a device: build its router and scheduler, register it, publish
    /// "attached", then warm the snapshot through the router.  Internal so
    /// tests can attach a fake device without USB.
    func attachDevice(_ device: HubDevice, info override: HubDeviceInfo? = nil) {
        // A switch replaces the device: the old one goes offline (its handle
        // survives the grace window).
        if self.device != nil { detachDevice() }

        let info = override ?? device.info
        // Known before this attach: it is coming back, so clients re-read it.
        let returning = registry.device(serial: info.serial) != nil
        let registered = registry.deviceOnline(info)
        // Router and poller run over the slot, so a change of link keeps them.
        let slot = HubLinkSlot(device, info: info)
        let router = CommandRouter(handle: registered.handle, device: slot, policy: policy)
        let scheduler = PollScheduler(device: slot, policy: policy)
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
        self.device = slot
        self.router = router
        self.scheduler = scheduler
        self.attachedHandle = registered.handle
        self.droppedAtAttach = dropped
        deviceLock.unlock()

        if !info.link.isWireless { setWiFiFocus(nil) }
        wifiRetry = nil
        if lastAttachedSerial != info.serial { lastAttachedSerial = info.serial }
        attachmentSubject.send(HubAttachment(serial: info.serial, link: info.link))
        if let expected = expectation?.serial, expected != info.serial { expectation = nil }
        updateAwaited()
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
        if let name = registry.adoptionName(for: info) {
            let serial = info.serial
            writeBoardName(name, from: nil) { [weak self] status in
                if status == .ok { self?.registry.adoptionAccepted(serial: serial) }
            }
        }
    }

    /// Detach the current device.  A no-op when nothing is attached.  Sends
    /// no RESYNC: the client learns of the loss from device.changed and
    /// re-reads when the device returns.
    func detachDevice(offlineReason: LinkOfflineReason? = nil) {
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
        let path = wifiPath
        wifiPath = nil
        deviceLock.unlock()

        if let path { releasePath(path) }
        if let serial = serial { registry.deviceOffline(serial: serial, reason: offlineReason) }
        snapshot.invalidate()
        attachmentSubject.send(nil)
        attachedSubject.send(false)
        updateAwaited()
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
    func ingest(_ note: LinkNotification, via link: LinkDeviceLink? = nil) {
        // Only the attached device's packets have a handle to carry.  One that
        // arrives while a board is still being probed, or from a legacy board
        // the hub never attaches, would be published under a handle that is
        // 0 or belongs to another (offline) device, so it is dropped.
        guard let handle = attachedDeviceHandle else { return }
        // So is one from a link the device is not attached over now.
        let attachedOver = attachedLink
        if let link, link != attachedOver { return }

        // The USB reader marks a packet as host-written; only the hub knows
        // which session that host write belonged to.
        let hostSourced = note.isOwnWrite(over: attachedOver)
        let origin: LinkSessionID = hostSourced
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
                      exemptFromInflightCap: session.id == Self.localSessionID,
                      isRemote: Self.isRemote(session.id))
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
        // Radio settings are local only, whatever the role: a client could
        // otherwise replace this hub's token or cut the link it travels on.
        if Self.isRemote(sessionID), Self.isRadioSet(request) {
            return completion(LinkCmdResponse(tag: request.tag, status: .denied))
        }
        guard let session = session(sessionID), let router = router(for: request.handle) else {
            return completion(LinkCmdResponse(tag: request.tag, status: .noDevice))
        }
        // Whoever sends it, the board drops to reboot and is waited for.
        if request.direction == .set, request.commandID == VC.SYS.ENTER_BOOTLOADER.id,
           let serial = attachment?.serial {
            DispatchQueue.main.async { self.expectReturn(of: serial) }
        }
        router.submit(request, session: routerSession(session)) { result in
            completion(result.response)
        }
    }

    static func isRadioSet(_ request: LinkCmdRequest) -> Bool {
        request.direction == .set && UInt8(truncatingIfNeeded: request.commandID >> 8) == VC.RADIO.page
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

    // MARK: - Wi-Fi links (spec 9.1.2 "One device, two links")

    /// The link the attached device runs over, nil when none is attached.
    var attachedLink: LinkDeviceLink? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return device?.info.link
    }

    private func followWiFiLinks() {
        wifiLinksCancellables.removeAll()
        guard let links = wifiLinks else { wifiOnlyReachable = []; publishReachable(); return }
        links.reachablePublisher
            .sink { [weak self] in self?.wifiOnlyReachable = $0; self?.publishReachable() }
            .store(in: &wifiLinksCancellables)
        links.pathRemovedPublisher
            .sink { [weak self] serial in self?.wifiPathRemoved(serial, link: .wifi) }
            .store(in: &wifiLinksCancellables)
        links.discoverAnsweredPublisher
            .sink { [weak self] serials in
                self?.upgradeToWiFi(answering: serials)
                self?.autoConnectIfIdle(answering: serials)
            }
            .store(in: &wifiLinksCancellables)
    }

    private func followBLELinks() {
        bleLinksCancellables.removeAll()
        guard let links = bleLinks else { bleReachable = []; publishReachable(); return }
        links.reachablePublisher
            .sink { [weak self] in self?.bleReachable = $0; self?.publishReachable() }
            .store(in: &bleLinksCancellables)
        links.pathRemovedPublisher
            .sink { [weak self] serial in self?.wifiPathRemoved(serial, link: .ble) }
            .store(in: &bleLinksCancellables)
        links.sightedPublisher
            .sink { [weak self] serials in self?.autoConnectIfIdle(answering: serials) }
            .store(in: &bleLinksCancellables)
    }

    /// One entry per serial, on the link it is best reached over now.
    private func publishReachable() {
        let onWiFi = Set(wifiOnlyReachable.map(\.serial))
        wifiReachableSubject.send(wifiOnlyReachable + bleReachable.filter { !onWiFi.contains($0.serial) })
    }

    /// The wireless paths that may reach `serial`, in the order to try them.
    /// A Bluetooth path counts only while the unit is in range of this Mac.
    private func wirelessCandidates(_ serial: String) -> [WiFiDevicePath] {
        var paths: [LinkDeviceLink: WiFiDevicePath] = [:]
        if let p = wifiLinks?.path(forSerial: serial) { paths[.wifi] = p }
        if let p = bleLinks?.path(forSerial: serial), bleReachable.contains(where: { $0.serial == serial }) {
            paths[.ble] = p
        }
        let order = WirelessLinkOrder.order(WirelessLinkOrder.Situation(
            wifi: paths[.wifi] != nil,
            wifiAnswering: wifiOnlyReachable.contains { $0.serial == serial },
            ble: paths[.ble] != nil))
        return order.compactMap { paths[$0] }
    }

    /// Connect `serial` over the first of `candidates` (default: all, in link
    /// order) that answers.  A refusal ends the search, since the links share
    /// one token and one holder; only "control off" moves on to the next link.
    private func connectWireless(_ serial: String, take: Bool = false, prepare: Bool = true,
                                 candidates: [WiFiDevicePath]? = nil,
                                 completion: @escaping (_ path: WiFiDevicePath?, _ info: HubDeviceInfo?) -> Void) {
        var rest = candidates ?? wirelessCandidates(serial)
        var last: WiFiDevicePath?
        func next() {
            guard !rest.isEmpty else { return completion(last, nil) }
            let path = rest.removeFirst()
            last = path
            if take { path.takeControl() } else if prepare { path.prepareToConnect() }
            Self.log.notice("\(serial, privacy: .public): trying \(path.linkKind.displayName, privacy: .public)")
            connectWiFi(path, serial: serial) { info in
                if let info { return completion(path, info) }
                Self.log.notice("\(serial, privacy: .public): \(path.linkKind.displayName, privacy: .public) did not connect (\(path.accessProblem.map { String(describing: $0) } ?? "no answer", privacy: .public))")
                if let problem = path.accessProblem, problem != .controlDisabled { return completion(path, nil) }
                next()
            }
        }
        next()
    }

    /// With no device attached, nothing on its way and no USB board present,
    /// connect a Wi-Fi device that just answered DISCOVER, as a plugged-in USB
    /// board would be.  The last attached device comes first, then adopted
    /// ones; an open-mode board, which may belong to anyone on the network,
    /// only when it is the last attached.  A device another controller holds,
    /// or that refused this Mac, is never contacted, and a failure stays
    /// silent: no error, no conflict prompt.  USB still wins, since no focus
    /// is set.  This is also how a board comes back after its USB dropped.
    private func autoConnectIfIdle(answering serials: Set<String>) {
        guard !serials.isEmpty, wifiAttempt == nil, wifiRetry == nil, !autoConnectBlocked,
              wifiLinks != nil || bleLinks != nil else { return }
        let last = lastAttachedSerial
        if let awaited = awaitedSerial, !serials.contains(awaited) { return }
        let eligible = wifiReachable.filter { d in
            guard serials.contains(d.serial), d.heldBy == nil, wifiHeldElsewhere[d.serial] == nil,
                  !d.openMode || d.serial == last,
                  wifiLinks?.holder(forSerial: d.serial) == nil,
                  let path = wirelessCandidates(d.serial).first, path.accessProblem == nil else { return false }
            return true
        }
        let now = Date()
        func coolingDown(_ serial: String) -> Bool {
            wifiAutoFailedAt[serial].map { now.timeIntervalSince($0) < wifiAutoConnectCooldown } ?? false
        }
        // A transient miss of the last attached board should not hand the
        // Console to another one; after a few misses in a row, it may.
        if let last, eligible.contains(where: { $0.serial == last }), coolingDown(last),
           (wifiAutoFailures[last] ?? 0) < Self.autoConnectPreferredMisses { return }
        guard let pick = eligible.filter({ !coolingDown($0.serial) }).min(by: { a, b in
            (a.serial == last ? 0 : 1, a.openMode ? 1 : 0, a.serial)
                < (b.serial == last ? 0 : 1, b.openMode ? 1 : 0, b.serial)
        }) else { return }
        let serial = pick.serial
        connectWireless(serial, prepare: false) { [weak self] path, info in
            guard let self else { return }
            // Anything that would have stopped the attempt may have happened meanwhile.
            guard var info, let path, !self.autoConnectBlocked else {
                if info == nil {
                    self.wifiAutoFailedAt[serial] = Date()
                    self.wifiAutoFailures[serial, default: 0] += 1
                } else if let path, self.currentWiFiPath !== path {
                    path.stop()
                }
                return
            }
            self.wifiAutoFailedAt[serial] = nil
            self.wifiAutoFailures[serial] = nil
            info.link = path.linkKind
            self.attachDevice(path, info: info)
            self.bindWiFi(path)
        }
    }

    private static let autoConnectPreferredMisses = 3

    /// Something holds the device choice: an attached or arriving device, a
    /// USB board (one never attached, like a legacy board, included), a
    /// remote device a person picked, or a firmware install.
    private var autoConnectBlocked: Bool {
        isDeviceAttached || wifiFocus != nil || usbGeneration != nil || !usb.availableDevices.isEmpty
            || !wifiAutoConnectAllowed() || FirmwareInstallActivity.shared.isActive
    }

    private func setWiFiFocus(_ serial: String?) {
        if wifiFocusSubject.value != serial { wifiFocusSubject.send(serial) }
    }

    /// The attached wireless link went quiet.  Another wireless link to the
    /// same unit takes over under the same handle; with none, or after a
    /// refusal, it is a normal drop.
    private func wirelessDropped(_ path: WiFiDevicePath) {
        let message = path.accessProblem?.userMessage ?? Self.lostMessage(over: path.linkKind)
        let others = wirelessCandidates(path.serial).filter { $0 !== path && $0.accessProblem == nil }
        guard path.accessProblem == nil, !others.isEmpty, let slot = currentSlot, slot.info.serial == path.serial,
              wifiLinks?.holder(forSerial: path.serial) == nil else { return dropWiFi(message: message) }
        releasePath(path)
        deviceLock.lock()
        wifiPath = nil
        deviceLock.unlock()
        slot.replace(with: nil, info: slot.info)
        connectWireless(path.serial, candidates: others) { [weak self] next, info in
            guard let self, self.currentSlot === slot else { return }
            guard info != nil, let next else {
                self.setWiFiFocus(nil)
                self.detachDevice()
                self.wifiErrorSubject.send(next?.accessProblem == nil ? message : nil)
                if let next { self.noteAccessProblem(of: next) }
                self.attachOpenUSB()
                self.startWiFiRetry(serial: slot.info.serial, path: next)
                return
            }
            var moved = slot.info
            moved.link = next.linkKind
            self.switchLink(of: slot, to: next, info: moved)
            self.bindWiFi(next)
        }
    }

    /// Attached over Bluetooth, and the unit just answered on Wi-Fi: move to
    /// Wi-Fi, make before break.  Wi-Fi's HELLO, with this Mac's client ID,
    /// takes the holder over silently; only then is Bluetooth let go.
    private func upgradeToWiFi(answering serials: Set<String>) {
        guard attachedLink == .ble, wifiAttempt == nil, retiringPath == nil, let slot = currentSlot,
              let ble = currentWiFiPath else { return }
        let serial = slot.info.serial
        guard serials.contains(serial), let wifi = wifiLinks?.path(forSerial: serial), wifi.accessProblem == nil,
              wifiLinks?.holder(forSerial: serial) == nil,
              WirelessLinkOrder.order(.init(wifi: true, wifiAnswering: true, ble: true)).first == .wifi,
              wifiUpgradeFailedAt[serial].map({ Date().timeIntervalSince($0) >= wifiUpgradeCooldown }) ?? true
        else { return }
        // Bluetooth's keepalive HELLO would win the holder straight back.
        Self.log.notice("\(serial, privacy: .public): Wi-Fi answered, moving off Bluetooth")
        retiringPath = ble
        ble.wantsNotifications = false
        wifi.prepareToConnect()
        connectWiFi(wifi, serial: serial) { [weak self] info in
            guard let self else { return }
            if self.retiringPath === ble { self.retiringPath = nil }
            guard self.currentSlot === slot, self.currentWiFiPath === ble else {
                if info != nil, self.currentWiFiPath !== wifi { wifi.stop() }
                return
            }
            guard var info else {
                Self.log.notice("\(serial, privacy: .public): Wi-Fi did not take over, staying on Bluetooth")
                self.wifiUpgradeFailedAt[serial] = Date()
                ble.prepareToConnect()
                ble.wantsNotifications = true
                if ble.liveness == .offline { self.wirelessDropped(ble) }
                return
            }
            self.wifiUpgradeFailedAt[serial] = nil
            self.releasePath(ble)
            info = slot.info
            info.link = .wifi
            self.switchLink(of: slot, to: wifi, info: info)
            self.bindWiFi(wifi)
        }
    }

    /// The user picked a device reachable only over Wi-Fi.  Whatever is
    /// attached detaches as in any switch; a USB board stays open, unattached.
    func selectWiFiDevice(serial: String) {
        connectPicked(serial: serial, take: false)
    }

    /// The user pressed Take Control: the next HELLO displaces whoever holds
    /// the device.  The state is read in full on attach, as on any connect, and
    /// a chunked transfer starts at offset 0 since the device reset the old one.
    func takeWiFiControl(serial: String) {
        connectPicked(serial: serial, take: true)
    }

    /// A person picked `serial`, or asked to take it.  Clears any refusal of
    /// it; a device DISCOVER says another controller holds is not contacted
    /// unless taking, so the current device stays attached.
    private func connectPicked(serial: String, take: Bool) {
        let attachedWireless = attachment.map { $0.serial == serial && $0.link.isWireless } ?? false
        if !take, attachedWireless { return }
        if take, attachedWireless { return clearConflict(serial) }
        wifiRetry = nil
        wifiErrorSubject.send(nil)
        wifiAccessProblemSubject.send(nil)
        wifiHeldElsewhere[serial] = nil
        clearConflict(nil)
        let candidates = wirelessCandidates(serial)
        guard !candidates.isEmpty else {
            wifiErrorSubject.send(Self.wifiUnreachableMessage)
            return
        }
        if !take, let holder = wifiLinks?.holder(forSerial: serial) {
            return heldElsewhere(serial, .inUse(holder: holder.name))
        }
        endWait()
        detachDevice()
        setWiFiFocus(serial)
        connectWireless(serial, take: take, candidates: candidates) { [weak self] path, info in
            guard let self else { return }
            guard var info, let path else {
                self.setWiFiFocus(nil)
                if let path { self.noteAccessProblem(of: path) }
                if path?.accessProblem?.isHeldElsewhere != true {
                    self.wifiErrorSubject.send(path?.accessProblem?.userMessage
                                               ?? Self.unreachableMessage(over: path?.linkKind ?? .wifi))
                }
                self.attachOpenUSB()
                return
            }
            info.link = path.linkKind
            self.attachDevice(path, info: info)
            self.bindWiFi(path)
        }
    }

    /// The user picked a USB board: give up any Wi-Fi hold so USB attaches it.
    func releaseWiFi() {
        wifiAttempt = nil
        wifiRetry = nil
        wifiErrorSubject.send(nil)
        wifiAccessProblemSubject.send(nil)
        clearConflict(nil)
        guard wifiFocus != nil else { return }
        setWiFiFocus(nil)
        if attachedLink?.isWireless == true { detachDevice() }
    }

    /// The app is quitting: say BYE so the next Console connects with no prompt.
    func releaseWiFiForQuit(wait: TimeInterval = 0.3) {
        wifiRetry = nil
        wifiAttempt = nil
        currentWiFiPath?.release(wait: wait)
    }

    /// Record that another controller holds `serial`, for the ledger and the prompt.
    private func heldElsewhere(_ serial: String, _ problem: WiFiAccessProblem) {
        let named = problem.naming(wifiLinks?.holder(forSerial: serial)?.name)
        wifiHeldElsewhere[serial] = named
        wifiConflictSubject.send(WiFiControlConflict(serial: serial, problem: named))
        wifiLinks?.accessChanged()
    }

    /// Clear the prompt, for `serial` only or any.
    private func clearConflict(_ serial: String?) {
        guard let c = wifiConflictSubject.value, serial == nil || c.serial == serial else { return }
        wifiConflictSubject.send(nil)
    }

    /// The local view model could not read the device over Wi-Fi at all.
    func wifiLinkFailed() {
        guard let link = attachedLink, link.isWireless else { return }
        dropWiFi(message: Self.lostMessage(over: link))
    }

    static let wifiUnreachableMessage = "Could not reach the device over Wi-Fi."
    static let wifiLostMessage = "Lost contact with the device over Wi-Fi."
    static let bleUnreachableMessage = "Could not reach the device over Bluetooth."
    static let bleLostMessage = "Lost contact with the device over Bluetooth."

    static func unreachableMessage(over link: LinkDeviceLink) -> String {
        link == .ble ? bleUnreachableMessage : wifiUnreachableMessage
    }

    static func lostMessage(over link: LinkDeviceLink) -> String {
        link == .ble ? bleLostMessage : wifiLostMessage
    }

    private var currentSlot: HubLinkSlot? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return device
    }

    /// A USB board finished its identity probe.  The same board as the one
    /// held over a wireless link moves to USB in place (USB wins).  A different
    /// board waits, open but unattached, while a person's wireless pick holds.
    private func usbDeviceReady(_ usbDevice: HubDevice) {
        // On USB the device is never blocked.
        wifiHeldElsewhere[usbDevice.info.serial] = nil
        clearConflict(usbDevice.info.serial)
        if let held = heldOverWireless {
            if usbDevice.info.serial == held {
                wifiAttempt = nil
                setWiFiFocus(nil)
                wifiErrorSubject.send(nil)
                wifiAccessProblemSubject.send(nil)
                if let slot = currentSlot, slot.info.serial == held {
                    deviceLock.lock()
                    let path = wifiPath
                    wifiPath = nil
                    deviceLock.unlock()
                    if let path { releasePath(path) }
                    switchLink(of: slot, to: usbDevice, info: usbDevice.info)
                    return
                }
            } else if wifiFocus != nil, isDeviceAttached || wifiAttempt != nil {
                return
            }
        }
        attachDevice(usbDevice)
    }

    /// Attach the board USB has open, if any, once Wi-Fi has let go.
    private func attachOpenUSB() {
        guard !isDeviceAttached, let generation = usbGeneration else { return }
        usbDidConnect(generation: generation)
    }

    /// Start `path` and read its identity within `wifiConnectWindow`.  The
    /// completion runs on main with the identity, or nil on failure or when a
    /// newer attempt replaced this one; a failed path is stopped again.
    private func connectWiFi(_ path: WiFiDevicePath, serial: String,
                             completion: @escaping (HubDeviceInfo?) -> Void) {
        let attempt = UUID()
        wifiAttempt = attempt
        wifiAttemptPath = path
        let once = HubOnce()
        let finish: (HubDeviceInfo?) -> Void = { [weak self] info in
            guard once.claim() else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.wifiAttempt == attempt else {
                    let reused = self.wifiAttempt != nil && self.wifiAttemptPath === path
                    if self.currentWiFiPath !== path, !reused { path.stop() }
                    return
                }
                self.wifiAttempt = nil
                self.wifiAttemptPath = nil
                if info == nil { path.stop() }
                completion(info)
            }
        }
        let window = path.linkKind == .ble ? bleConnectWindow : wifiConnectWindow
        path.start()
        if let identifying = path as? WiFiIdentifyingPath {
            identifying.identify(expectedSerial: serial) { finish(try? $0.get()) }
        } else {
            path.probe(timeout: window) { finish($0 ? path.info : nil) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + window) { finish(nil) }
    }

    private var currentWiFiPath: WiFiDevicePath? {
        deviceLock.lock(); defer { deviceLock.unlock() }
        return wifiPath
    }

    /// Put `inner` under the attached slot: the same handle, router, polls and
    /// locks.  Every session, the local one too, re-reads (RESYNC reason 1).
    private func switchLink(of slot: HubLinkSlot, to inner: HubDevice, info: HubDeviceInfo) {
        slot.replace(with: inner, info: info)
        let registered = registry.deviceOnline(info)
        attachmentSubject.send(HubAttachment(serial: info.serial, link: info.link))
        snapshot.invalidate()
        warmSnapshot()
        relay.resyncAll(handle: registered.handle, reason: LinkResyncFrame.Reason.deviceReattached.rawValue)
    }

    /// The attached device now runs over `path`: relay its notifications and
    /// keep it registered as HELLO peer; a silent or refusing path drops it.
    private func bindWiFi(_ path: WiFiDevicePath) {
        deviceLock.lock()
        wifiPath = path
        deviceLock.unlock()
        wifiRetry = nil
        wifiErrorSubject.send(nil)
        wifiAccessProblemSubject.send(nil)
        path.onNotification = { [weak self, weak path] note in
            guard let self, let path, self.currentWiFiPath === path else { return }
            self.ingest(note, via: path.linkKind)
        }
        path.wantsNotifications = true
        wifiLivenessCancellable = path.livenessPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak path] liveness in
                guard let self, let path, self.currentWiFiPath === path, self.retiringPath !== path else { return }
                self.wifiLivenessSubject.send(liveness)
                guard liveness == .offline else { return }
                self.wirelessDropped(path)
            }
    }

    /// The Wi-Fi link died while attached: a normal drop, device offline.
    /// Unless the device refused this Mac, the hub keeps trying to reach it.
    private func dropWiFi(message: String?) {
        let path = currentWiFiPath
        setWiFiFocus(nil)
        let taken = path?.accessProblem.flatMap { $0.isHeldElsewhere ? $0 : nil }
        detachDevice(offlineReason: taken.map { LinkOfflineReason(problem: $0) })
        wifiErrorSubject.send(taken == nil ? message : nil)
        if let path { noteAccessProblem(of: path) }
        attachOpenUSB()
        if let path { startWiFiRetry(serial: path.serial, path: path) }
    }

    private func noteAccessProblem(of path: WiFiDevicePath) {
        guard let problem = path.accessProblem else { return }
        if problem.isHeldElsewhere {
            heldElsewhere(path.serial, problem)
        } else {
            wifiAccessProblemSubject.send(problem)
        }
    }

    /// Keep trying `serial` over Wi-Fi through its offline grace, unless the
    /// device refused this Mac, another controller holds it, or something else
    /// got attached meanwhile.
    private func startWiFiRetry(serial: String, path: WiFiDevicePath?) {
        guard path?.accessProblem == nil, wifiHeldElsewhere[serial] == nil, !isDeviceAttached else { return }
        let retry = WiFiRetry(serial: serial, until: Date().addingTimeInterval(registry.offlineGrace), id: UUID())
        wifiRetry = retry
        scheduleWiFiRetry(retry)
    }

    private func scheduleWiFiRetry(_ retry: WiFiRetry) {
        DispatchQueue.main.asyncAfter(deadline: .now() + wifiRetryInterval) { [weak self] in
            self?.retryWiFi(retry)
        }
    }

    private func retryWiFi(_ retry: WiFiRetry) {
        guard wifiRetry?.id == retry.id else { return }
        guard Date() < retry.until, !isDeviceAttached, wifiFocus == nil, wifiAttempt == nil else {
            wifiRetry = nil
            return
        }
        guard wifiHeldElsewhere[retry.serial] == nil else { wifiRetry = nil; return }
        // The coordinator may be between paths after an address change.
        let candidates = wirelessCandidates(retry.serial)
        guard let first = candidates.first else { return scheduleWiFiRetry(retry) }
        let usable = candidates.filter { $0.accessProblem == nil }
        guard !usable.isEmpty else {
            wifiRetry = nil
            return noteAccessProblem(of: first)
        }
        // Someone took the device while it was out of reach: this Mac was the
        // holder, so it was displaced.  Nothing is sent.
        if let holder = wifiLinks?.holder(forSerial: retry.serial) {
            wifiRetry = nil
            return heldElsewhere(retry.serial, .controlTaken(by: holder.name))
        }
        connectWireless(retry.serial, prepare: false, candidates: usable) { [weak self] path, info in
            guard let self else { return }
            guard self.wifiRetry?.id == retry.id, !self.isDeviceAttached else {
                if info != nil, let path, self.currentWiFiPath !== path { path.stop() }
                return
            }
            guard var info, let path else {
                if let path, path.accessProblem?.isTerminal == true || path.accessProblem == .controlDisabled {
                    self.wifiRetry = nil
                    self.noteAccessProblem(of: path)
                } else {
                    self.scheduleWiFiRetry(retry)
                }
                return
            }
            // Keep what was known of the board, as a handover does.
            if let known = self.registry.device(serial: retry.serial)?.info { info = known }
            info.link = path.linkKind
            self.attachDevice(path, info: info)
            self.bindWiFi(path)
        }
    }

    private func wifiPathRemoved(_ serial: String, link: LinkDeviceLink) {
        guard let path = currentWiFiPath, path.serial == serial, path.linkKind == link else { return }
        wirelessDropped(path)
    }

    /// Stop all traffic to a path the hub no longer uses, keepalive included.
    private func releasePath(_ path: WiFiDevicePath) {
        wifiLivenessCancellable = nil
        wifiLivenessSubject.send(.idle)
        path.onNotification = nil
        path.wantsNotifications = false
        path.release(wait: 0)   // BYE while this Mac holds control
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

    // MARK: - Expected drops

    /// Console caused a drop of `serial` (a restart, the bootloader, a firmware
    /// install) and waits for it, so no other board takes over meanwhile.  Main thread.
    func expectReturn(of serial: String?, until: Date? = nil) {
        guard let serial else { return }
        expectation = (serial, until ?? Date().addingTimeInterval(expectedReturnWindow), false)
        updateAwaited()
    }

    /// A person picked a device: nothing is waited for any more.
    func endWait() {
        expectation = nil
        updateAwaited()
    }

    /// Every board re-enumerates on wake, so the one in use is waited for from
    /// sleep until the window after wake.  Internal so tests can drive it.
    func systemWillSleep() {
        expectReturn(of: attachment?.serial ?? usb.selectedDevice?.serial, until: .distantFuture)
    }

    func systemDidWake() {
        expectReturn(of: expectation?.serial ?? attachment?.serial ?? usb.selectedDevice?.serial)
    }

    /// USB's selected board is gone: a firmware install expects it back, else
    /// USB lets go of it unless the hub is waiting for it.
    private func reviewUSBWait() {
        if FirmwareInstallActivity.shared.isActive, expectation == nil, !usb.isConnected,
           let selected = usb.selectedDevice, !usb.availableDevices.contains(where: { $0.serial == selected.serial }) {
            expectReturn(of: selected.serial)
        }
        updateAwaited()
        usb.stopWaiting(unlessFor: awaitedSerial)
    }

    private func updateAwaited() {
        expectationTimer?.invalidate()
        expectationTimer = nil
        var awaited: String?
        if var e = expectation {
            let live = Date() < e.until || FirmwareInstallActivity.shared.isActive
            let present = attachment?.serial == e.serial
                || (usb.isConnected && usb.selectedDevice?.serial == e.serial)
            if present {
                if e.gone || !live { expectation = nil }
            } else if live {
                e.gone = true
                expectation = e
                awaited = e.serial
            } else {
                expectation = nil
            }
        }
        if let e = expectation {
            // An install past the window is checked again each second until it ends.
            let at = max(e.until, Date().addingTimeInterval(1))
            expectationTimer = Timer.scheduledTimer(withTimeInterval: min(at.timeIntervalSinceNow, 1e6),
                                                    repeats: false) { [weak self] _ in self?.updateAwaited() }
        }
        if awaitedSubject.value != awaited { awaitedSubject.send(awaited) }
    }

    private func broadcastDeviceEvent(_ event: DeviceRegistryEvent) {
        sessionLock.lock(); let all = Array(sessions.values); sessionLock.unlock()
        for s in all { s.onDeviceEvent?(event) }
        onRegistryChange?()
    }
}

/// The attached device's serial and the link it runs over now.
/// Another controller holds `serial`'s network control against this Mac.
struct WiFiControlConflict: Equatable {
    var serial: String
    /// `.inUse` or `.controlTaken`.
    var problem: WiFiAccessProblem

    /// The status row line; names the unit when its name is known, else says "this DSPi".
    func message(deviceName: String?) -> String {
        guard let name = deviceName?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return problem.userMessage
        }
        let who = problem.holderName ?? "another controller"
        if case .controlTaken = problem { return "Disconnected from \(name) because \(who) took control." }
        return "\(name) is in use by \(who)."
    }

    /// Tooltip for the Take Control button.
    var takeControlHelp: String {
        "Disconnects \(problem.holderName ?? "the other controller") and controls this DSPi from this Mac."
    }
}

struct HubAttachment: Equatable {
    var serial: String
    var link: LinkDeviceLink
}

/// The HubDevice the router and poller hold for one attachment.  The link
/// under it can change (a handover); each change is a new generation, so a
/// command queued for the old link answers NO_DEVICE.
final class HubLinkSlot: HubDevice {
    private let lock = NSLock()
    private var inner: HubDevice?
    private var currentInfo: HubDeviceInfo
    private var epoch: UInt64 = 0

    init(_ inner: HubDevice, info: HubDeviceInfo) {
        self.inner = inner
        self.currentInfo = info
    }

    var info: HubDeviceInfo { lock.lock(); defer { lock.unlock() }; return currentInfo }

    var generation: UInt64 {
        lock.lock(); let d = inner, e = epoch; lock.unlock()
        return (e << 40) &+ (d?.generation ?? 0)
    }

    var isConnected: Bool {
        lock.lock(); let d = inner; lock.unlock()
        return d?.isConnected ?? false
    }

    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
        lock.lock(); let d = inner; lock.unlock()
        return d?.execute(request) ?? LinkCmdResponse(tag: request.tag, status: .noDevice)
    }

    func executePoll(_ request: LinkCmdRequest) -> LinkCmdResponse {
        lock.lock(); let d = inner; lock.unlock()
        return d?.executePoll(request) ?? LinkCmdResponse(tag: request.tag, status: .noDevice)
    }

    func replace(with inner: HubDevice?, info: HubDeviceInfo) {
        lock.lock()
        self.inner = inner
        currentInfo = info
        epoch &+= 1
        lock.unlock()
    }
}

/// Lets exactly one of several racing completions through.
private final class HubOnce {
    private var done = false
    private let lock = NSLock()
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
