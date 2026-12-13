//
//  CompositeTransport.swift
//  DSPi Console
//
//  The one transport the view model sits on.  It presents local USB devices
//  (through the hub's local session) and devices shared by other hubs on the
//  network as a single list, routes device selection to whichever transport
//  owns the device, and re-points the connection, selection, error and
//  notification streams at that transport.  The view model subscribes once
//  and never learns whether its device is local or remote.  See
//  networking_plan.md Phase 5.
//

import Foundation
import Combine

final class CompositeTransport: DeviceTransport {
    private let local: HubTransport
    private let tokens: LinkTokenStore
    private let clientName: String
    /// Builds a fresh client connection; injected so tests use a fake.
    private let makeClient: () -> LinkClientProtocol
    /// Asks the user for a hub's pairing code.  nil means pairing cannot be
    /// offered (headless), and connecting to a pin hub without a token fails.
    var pairingPrompt: ((LinkPairingRequest, @escaping (String?) -> Void) -> Void)?
    /// Called on the main thread with a hub id when its connection fails, so
    /// the browser can look the hub's address up again.
    var hubUnreachable: ((String) -> Void)?

    private var remotes: [String: NetworkTransport] = [:]      // by hub id
    private var knownHubs: [DiscoveredHub] = []
    private var active: any DeviceTransport
    private let stateLock = NSLock()

    private let connectedSubject = CurrentValueSubject<Bool, Never>(false)
    private let devicesSubject = CurrentValueSubject<[DSPiDevice], Never>([])
    private let selectedSubject = CurrentValueSubject<DSPiDevice?, Never>(nil)
    private let errorSubject = CurrentValueSubject<String?, Never>(nil)
    private let protocolSubject = CurrentValueSubject<DeviceProtocolState, Never>(.unknown)
    private let notifyFanout = NotificationFanout()

    private var activeCancellables = Set<AnyCancellable>()
    private var activeNotifyToken: AnyCancellable?
    private var remoteDeviceCancellables: [String: AnyCancellable] = [:]
    private var localDevicesCancellable: AnyCancellable?
    /// The local list as last emitted.  USBDevice publishes from @Published,
    /// which fires before the property is stored, so reading
    /// `local.availableDevices` inside the sink would see the previous list.
    private var localDevices: [DSPiDevice] = []
    /// The local selection as last emitted, for the same reason.  USBDevice
    /// empties its list on unplug before it clears the selection, so the
    /// auto-select must run again when the selection clears, not only when
    /// the list changes.
    private var localSelected: DSPiDevice?
    private var localSelectedCancellable: AnyCancellable?
    private var awaitedCancellable: AnyCancellable?
    /// Set while autoSelectRemoteIfIdle runs: connecting subscribes to the
    /// remote's device list, which emits at once and recomputes re-entrantly.
    private var autoSelecting = false
    /// True while the active remote was picked by autoSelectRemoteIfIdle
    /// rather than by the user.  Such a remote yields to a local board that
    /// USBDevice opens, as it would have with no hub on the network.
    private var remoteWasAutoSelected = false
    /// Hubs an automatic pick gave up on because they wanted a PIN; never
    /// picked automatically again, so a stale `auth=none` cannot loop.
    /// Guarded by `stateLock`.
    private var declinedAutoSelect = Set<String>()

    /// A switch to a remote that has not connected yet, and where it came
    /// from.  The view model is attached to the remote at once, so cancelling
    /// its pairing prompt would otherwise leave it on a device nothing can
    /// reach.  Cleared once the remote connects or anything else is selected.
    private struct PendingSwitch {
        let to: NetworkTransport
        let previous: any DeviceTransport
        let previousAutoSelected: Bool
    }
    private var pendingSwitch: PendingSwitch?

    init(local: HubTransport, tokens: LinkTokenStore, clientName: String,
         makeClient: @escaping () -> LinkClientProtocol) {
        self.local = local
        self.tokens = tokens
        self.clientName = clientName
        self.makeClient = makeClient
        self.active = local
        attach(to: local)
        localDevicesCancellable = local.availableDevicesPublisher
            .sink { [weak self] devices in
                guard let self = self else { return }
                self.stateLock.lock(); self.localDevices = devices; self.stateLock.unlock()
                self.recomputeDevices()
            }
        localSelectedCancellable = local.selectedDevicePublisher
            .sink { [weak self] device in self?.localSelectionChanged(device) }
        // The wait for the last board ending gives the auto-select its chance.
        awaitedCancellable = local.awaitedSerialPublisher
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recomputeDevices() }
        // A remote a person picked keeps the view; one the auto-select picked
        // yields to a local board anyway (localSelectionChanged).
        local.setWiFiAutoConnectGate { [weak self] in
            guard let self else { return true }
            return self.active === self.local || self.remoteWasAutoSelected
        }
    }

    /// A board USBDevice has opened takes back from a remote it picked on its
    /// own: a USB firmware flash unplugs the board for a moment, and the
    /// installer verifies whichever device the view model is on.  A cleared
    /// selection gives the auto-select its chance at a remote device.
    private func localSelectionChanged(_ device: DSPiDevice?) {
        stateLock.lock(); localSelected = device; stateLock.unlock()
        if device != nil {
            if remoteWasAutoSelected && active !== local {
                remoteWasAutoSelected = false
                attach(to: local)
                // Subscribing inside @Published's willSet replays the old
                // (nil) selection; publish the one being stored.
                selectedSubject.send(device)
            }
        } else {
            recomputeDevices()
        }
    }

    // MARK: - Hubs

    /// The browser's current view of the network; devices listed in a hub's
    /// TXT record appear in the picker before any connection is made.  A hub
    /// we already have a transport for is told its current address, so one
    /// that came back on a new lease is dialled there; a hub that has gone
    /// takes its unconnected transport with it.  A typed address that turns
    /// out to be a hub Bonjour also lists is the same hub: the first entry
    /// (the browsed one) wins, so one transport is never fed two addresses.
    func updateHubs(_ listed: [DiscoveredHub]) {
        var ids = Set<String>()
        let hubs = listed.filter { ids.insert($0.id.lowercased()).inserted }
        stateLock.lock()
        let previous = Set(knownHubs.map { $0.id })
        knownHubs = hubs
        let existing = remotes
        stateLock.unlock()
        for hub in hubs {
            guard let remote = existing[hub.id], let url = hub.webSocketURL else { continue }
            remote.hubSeen(at: url, reappeared: !previous.contains(hub.id))
        }
        pruneRemotes()
        recomputeDevices()
    }

    private func remote(for hubID: String) -> NetworkTransport? {
        stateLock.lock(); defer { stateLock.unlock() }
        return remotes[hubID]
    }

    /// The transport for a hub, connecting on first use.
    private func remoteConnecting(to hub: DiscoveredHub) -> NetworkTransport? {
        if let existing = remote(for: hub.id) { return existing }
        guard let url = hub.webSocketURL else { return nil }
        let transport = NetworkTransport(client: makeClient(), hubID: hub.id, hubName: hub.name,
                                         tokens: tokens, clientName: clientName)
        transport.pairingPrompt = pairingPrompt
        let hubID = hub.id
        transport.onConnectionFailed = { [weak self] in self?.remoteFailed(hubID) }
        // A hub picked by autoSelectRemoteIfIdle does not raise a pairing
        // prompt the user never asked for (its token revoked or refused); it
        // gives up instead, and is not picked on its own again this run.
        transport.mayPromptForPairing = { [weak self, weak transport] in
            guard let self = self, let transport = transport else { return true }
            return !(self.remoteWasAutoSelected && self.active === transport)
        }
        transport.onPairingCancelled = { [weak self, weak transport] in
            guard let self = self, let transport = transport else { return }
            if self.remoteWasAutoSelected && self.active === transport {
                self.stateLock.lock(); self.declinedAutoSelect.insert(hubID); self.stateLock.unlock()
            }
            self.pairingCancelled(on: transport)
        }
        stateLock.lock(); remotes[hub.id] = transport; stateLock.unlock()
        remoteDeviceCancellables[hub.id] = transport.availableDevicesPublisher
            .sink { [weak self] _ in self?.recomputeDevices() }
        transport.connect(to: url)
        return transport
    }

    /// The user cancelled pairing with the hub the view model is on.  Go back
    /// to the device it was on before, when that is still reachable;
    /// otherwise to the local transport, which may have no device: then
    /// nothing is selected, as before the remote was picked.
    private func pairingCancelled(on transport: NetworkTransport) {
        guard active === transport else { return }
        let pending = pendingSwitch
        pendingSwitch = nil
        var back: any DeviceTransport = local
        var backWasAutoSelected = false
        if let pending = pending, pending.to === transport {
            stateLock.lock()
            let alive = pending.previous === local || remotes.values.contains { $0 === pending.previous }
            stateLock.unlock()
            if alive {
                back = pending.previous
                backWasAutoSelected = pending.previousAutoSelected
            }
        }
        attach(to: back)
        remoteWasAutoSelected = back !== local && backWasAutoSelected
        recomputeDevices()
    }

    /// A remote's socket failed.  It reconnects with backoff on its own; here
    /// the browser is asked whether the hub moved, and a hub that has also
    /// left the browse list is given up on.
    private func remoteFailed(_ hubID: String) {
        hubUnreachable?(hubID)
        pruneRemotes()
        recomputeDevices()
    }

    /// How long a hub must stay off the browse list with its session down
    /// before its transport is dropped.  Long enough to ride out a missed
    /// announcement, a partial first result from a rebuilt browser, and the
    /// first rungs of the reconnect ladder; short enough that a hub that has
    /// really gone does not hold the view model for long.
    var pruneGrace: TimeInterval = 10
    /// When each transport first met the drop condition.  Guarded by
    /// `stateLock`; an entry clears the moment the condition stops holding.
    private var pruneSince: [String: Date] = [:]
    private var pruneCheck: DispatchWorkItem?

    /// Drop every transport whose hub has been off the browse list, with no
    /// session up, for the grace period.  A session that is connecting,
    /// authenticating or ready outlasts a Bonjour hiccup; a dead one with no
    /// hub to go back to would otherwise retry forever, and, if it was the
    /// active transport, hold the view model on a device nothing can reach.
    /// That case hands the view model back to the local transport.
    private func pruneRemotes() {
        let now = Date()
        stateLock.lock()
        let hubIDs = Set(knownHubs.map { $0.id })
        var gone: [String: NetworkTransport] = [:]
        for (id, remote) in remotes {
            guard !hubIDs.contains(id), remote.isSessionDown else { pruneSince[id] = nil; continue }
            let since = pruneSince[id] ?? now
            pruneSince[id] = since
            if now.timeIntervalSince(since) >= pruneGrace {
                gone[id] = remote
                pruneSince[id] = nil
            }
        }
        for id in gone.keys { remotes[id] = nil }
        let waiting = !pruneSince.isEmpty
        stateLock.unlock()
        if waiting { schedulePruneCheck() }
        guard !gone.isEmpty else { return }
        for (id, remote) in gone {
            remoteDeviceCancellables[id] = nil
            if remote === active {
                remoteWasAutoSelected = false
                attach(to: local)
            }
            remote.disconnect()
        }
    }

    /// Nothing else is guaranteed to call pruneRemotes once the grace period
    /// has run out, so a check is booked for then.
    private func schedulePruneCheck() {
        guard pruneCheck == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pruneCheck = nil
            self.pruneRemotes()
            self.recomputeDevices()
        }
        pruneCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pruneGrace + 0.05, execute: work)
    }

    // MARK: - Device list

    private func recomputeDevices() {
        stateLock.lock()
        let localList = localDevices
        let hubs = knownHubs
        let connected = remotes.mapValues { $0.availableDevices }
        stateLock.unlock()
        let pinned = active !== local ? active.selectedDevice : nil
        let merged = Self.mergeRoutes(local: localList, hubs: hubs, connected: connected, pinned: pinned)
        devicesSubject.send(merged)
        autoSelectRemoteIfIdle(merged, hubs: hubs)
    }

    /// One entry per board, carrying every route to it in `routes` when there
    /// is more than one.  The entry itself is the default route: this Mac's
    /// own link (USB, else Wi-Fi; the local list has one entry per serial),
    /// then a hub with a session up, then one known only from its TXT record
    /// (its handle is not known yet, and it may be stale).  Within a rank,
    /// hub order wins (Bonjour hubs by name, then manual ones).
    /// `pinned` is the remote the view model is on: it stays listed while its
    /// hub cannot be reached, so the picker keeps showing what is selected.
    static func mergeRoutes(local: [DSPiDevice], hubs: [DiscoveredHub],
                            connected: [String: [DSPiDevice]], pinned: DSPiDevice?) -> [DSPiDevice] {
        var order: [String] = []
        var routes: [String: [(rank: Int, device: DSPiDevice)]] = [:]
        func add(_ device: DSPiDevice, rank: Int) {
            if routes[device.serial] == nil { order.append(device.serial); routes[device.serial] = [] }
            guard !routes[device.serial]!.contains(where: { $0.device.routeID == device.routeID }) else { return }
            routes[device.serial]!.append((rank, device))
        }

        // A Wi-Fi entry another controller holds goes behind every hub: when
        // that controller is a Console sharing the device, its hub route is used
        // silently instead of a takeover.
        for d in local { add(d, rank: d.inUseBy != nil ? 3 : 0) }
        var listed = Set<String>()
        for hub in hubs {
            let kind = LinkHubKind(rawValue: hub.kind)
            if let devices = connected[hub.id], !devices.isEmpty {
                for var d in devices { d.hub?.kind = kind; add(d, rank: 1) }
                listed.insert(hub.id)
            } else {
                // Not connected yet: what the TXT record advertises.
                for serial in hub.serials {
                    add(DSPiDevice(serial: serial, locationID: 0,
                                   hub: RemoteHubRef(hubID: hub.id, hubName: hub.name, handle: 255, kind: kind),
                                   remoteName: nil), rank: 2)
                }
            }
        }
        // A session that is up lists its devices whether or not Bonjour shows
        // the hub right now; the device being driven must not vanish from the
        // picker on a missed announcement.
        for (id, devices) in connected.sorted(by: { $0.key < $1.key }) where !listed.contains(id) {
            for d in devices { add(d, rank: 1) }
        }
        if let pinned = pinned { add(pinned, rank: 4) }

        return order.map { serial in
            // Stable sort: hub order survives within a rank.
            let all = routes[serial]!.enumerated()
                .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
                .map { $0.element.device }
            var entry = all[0]
            entry.routes = all.count > 1 ? all : []
            return entry
        }
    }

    /// USBDevice selects the first local board on its own; nothing did the
    /// same for a remote one, so with only a shared device on the network the
    /// picker showed it but never connected.  Pick it when no local board is
    /// present or selected, and only on a hub that will not stop to ask for a
    /// PIN: a pairing prompt nobody asked for at launch is worse than a click.
    /// Nothing is picked while a local board is expected back (a restart, a wake).
    private func autoSelectRemoteIfIdle(_ merged: [DSPiDevice], hubs: [DiscoveredHub]) {
        guard !autoSelecting, active === local, local.awaitedSerial == nil else { return }
        stateLock.lock()
        let noLocal = localDevices.isEmpty && localSelected == nil
        let declined = declinedAutoSelect
        stateLock.unlock()
        guard noLocal else { return }
        // Any route will do: a board's default may be a PIN hub while a
        // second route to it is open.
        let candidate = merged.flatMap { $0.routes.isEmpty ? [$0] : $0.routes }.first { device in
            guard let ref = device.hub, !declined.contains(ref.hubID),
                  let hub = hubs.first(where: { $0.id == ref.hubID }) else { return false }
            return hub.authMode == "none" || tokens.token(forHub: hub.id) != nil
        }
        guard let device = candidate else { return }
        autoSelecting = true
        defer { autoSelecting = false }
        select(device)
        remoteWasAutoSelected = active !== local
    }

    // MARK: - Switching

    private func attach(to transport: any DeviceTransport) {
        if let pending = pendingSwitch, pending.to !== transport { pendingSwitch = nil }
        activeCancellables.removeAll()
        activeNotifyToken = nil
        active = transport
        let attached = ObjectIdentifier(transport)
        transport.isConnectedPublisher.sink { [weak self] connected in
            guard let self = self else { return }
            // Connected: there is no pairing left to cancel.
            if connected, let pending = self.pendingSwitch, ObjectIdentifier(pending.to) == attached {
                self.pendingSwitch = nil
            }
            self.connectedSubject.send(connected)
        }
        .store(in: &activeCancellables)
        transport.selectedDevicePublisher.sink { [weak self] in self?.selectedSubject.send($0) }
            .store(in: &activeCancellables)
        transport.errorMessagePublisher.sink { [weak self] in self?.errorSubject.send($0) }
            .store(in: &activeCancellables)
        transport.deviceProtocolPublisher.sink { [weak self] in self?.protocolSubject.send($0) }
            .store(in: &activeCancellables)
        activeNotifyToken = transport.addNotificationObserver { [weak self] in self?.notifyFanout.publish($0) }
    }

    // MARK: - DeviceTransport

    var session: LinkSessionID { active.session }
    var generation: UInt64 { active.generation }
    var isConnected: Bool { connectedSubject.value }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { connectedSubject.eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] { devicesSubject.value }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { devicesSubject.eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? { selectedSubject.value }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { selectedSubject.eraseToAnyPublisher() }
    var errorMessage: String? { errorSubject.value }
    var errorMessagePublisher: AnyPublisher<String?, Never> { errorSubject.eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { protocolSubject.value }
    func enterLegacyBootloader() -> LinkStatus { active.enterLegacyBootloader() }
    func implements(_ command: VendorCommand, set: Bool) -> Bool? { active.implements(command, set: set) }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { protocolSubject.eraseToAnyPublisher() }

    /// The user's choice: a remote picked here stays put when a local board
    /// appears.
    func selectDevice(_ device: DSPiDevice) {
        let wasAutoSelected = remoteWasAutoSelected
        remoteWasAutoSelected = false
        if device.hub != nil { local.endWait() }
        select(device, previousAutoSelected: wasAutoSelected)
    }

    private func select(_ device: DSPiDevice, previousAutoSelected: Bool = false) {
        guard let ref = device.hub else {
            pendingSwitch = nil
            if active !== local { attach(to: local) }
            local.selectDevice(device)
            return
        }
        // A hub with a transport already (its session may be up while Bonjour
        // has lost sight of it) is used as is.
        let transport: NetworkTransport
        if let existing = remote(for: ref.hubID) {
            transport = existing
        } else {
            stateLock.lock(); let hub = knownHubs.first { $0.id == ref.hubID }; stateLock.unlock()
            guard let hub = hub else {
                errorSubject.send("Hub \(ref.hubName) is no longer on the network.")
                return
            }
            guard let connecting = remoteConnecting(to: hub) else {
                errorSubject.send("Hub \(ref.hubName) has an address Console cannot connect to (\(hub.displayAddress)).")
                return
            }
            transport = connecting
        }
        if active !== transport, !transport.isConnected {
            pendingSwitch = PendingSwitch(to: transport, previous: active,
                                          previousAutoSelected: previousAutoSelected)
        }
        transport.bind(serial: device.serial)
        if active !== transport { attach(to: transport) }
    }

    /// Take Control of a device another controller holds over this Mac's Wi-Fi.
    func takeWiFiControl(serial: String) {
        pendingSwitch = nil
        remoteWasAutoSelected = false
        if active !== local { attach(to: local) }
        local.takeWiFiControl(serial: serial)
    }

    func reconnect() { active.reconnect() }
    func disconnect() { active.disconnect() }
    func markDisconnected() { active.markDisconnected() }

    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        active.sendControlRequest(request: request, value: value, index: index, data: data)
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16)
        -> Result<Data, LinkStatus> {
        active.getControlResult(request: request, value: value, index: index, length: length)
    }

    func pollControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16)
        -> Result<Data, LinkStatus> {
        active.pollControlResult(request: request, value: value, index: index, length: length)
    }

    func prepareCapabilities() { active.prepareCapabilities() }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        active.sendControlResult(request: request, value: value, index: index, data: data,
                                 completion: completion)
    }

    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        notifyFanout.add(handler)
    }

    /// The transport a lock was taken on, so a device switch mid-flow still
    /// releases it where it was granted.  Guarded by `stateLock`.
    private var lockedTransport: (any DeviceTransport)?

    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool {
        let transport = active
        guard transport.acquireDeviceLock(reason: reason, timeout: timeout) else { return false }
        stateLock.lock(); lockedTransport = transport; stateLock.unlock()
        return true
    }

    func releaseDeviceLock() {
        stateLock.lock(); let transport = lockedTransport; lockedTransport = nil; stateLock.unlock()
        transport?.releaseDeviceLock()
    }

    /// True while the view model is driving a device on another hub.
    var isRemoteActive: Bool { active !== local }
}
