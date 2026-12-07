//
//  NetworkTransport.swift
//  DSPi Console
//
//  A DeviceTransport over a DSPi Link client connection: the view model drives
//  a device on another machine's hub exactly as it drives a local one.  Bound
//  to one remote device (a handle on the hub); commands tunnel as CMD frames,
//  notifications arrive as NOTIFY frames with the hub's session attribution,
//  a resync becomes the bulk re-read the view model already knows, and the
//  first bulk read uses the hub's snapshot when it offers one.  Reconnects
//  with backoff after a socket failure, and otherwise does what the hub's
//  close code asks (spec 5).  See networking_plan.md Phase 5.
//

import Foundation
import Combine

final class NetworkTransport: DeviceTransport {
    let client: LinkClientProtocol
    let hubID: String
    let hubName: String
    private let tokens: LinkTokenStore
    private let clientName: String

    /// The address last dialled.  Main thread.
    private(set) var url: URL?
    private var boundHandle: UInt8?
    /// The bound board's protocol, from its device object (spec 1.3, 7.4).
    private let protocolSubject = CurrentValueSubject<DeviceProtocolState, Never>(.unknown)
    private var boundSerial: String?
    /// The hub's name for the bound device, kept so the placeholder shown
    /// while the hub is unreachable reads as the same device.
    private var boundName: String?
    private let notifyFanout = NotificationFanout()
    private var cancellables = Set<AnyCancellable>()

    private let connectedSubject = CurrentValueSubject<Bool, Never>(false)
    private let devicesSubject = CurrentValueSubject<[DSPiDevice], Never>([])
    private let selectedSubject = CurrentValueSubject<DSPiDevice?, Never>(nil)
    private let errorSubject = CurrentValueSubject<String?, Never>(nil)
    /// The `unusableReason` currently shown, so it can be cleared again.
    private var protocolNotice: String?

    /// Bumps on every connection that reaches ready, so work queued for one
    /// connection is not delivered over the next.
    private var generationValue: UInt64 = 0
    private let generationLock = NSLock()

    /// Reconnect state is touched on the main thread only; callers on GCD
    /// queues (the bulk-read failure paths) hop there first.
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var wantConnection = false
    /// Called on the main thread when the connection fails, so the owner can
    /// ask the browser whether the hub has moved.
    var onConnectionFailed: (() -> Void)?
    /// Called on the main thread when the user cancels the pairing prompt,
    /// after the connection has been dropped, so the owner can put the view
    /// model back where it was.
    var onPairingCancelled: (() -> Void)?

    /// Called on the main thread with the hub's name and PIN source when it
    /// needs a PIN.  The prompt calls back once, on the main thread, with the
    /// PIN or nil to give up.  The app installs a sheet on the main window.
    var pairingPrompt: ((LinkPairingRequest, @escaping (String?) -> Void) -> Void)?
    /// True while the prompt is up.  The connection keeps living underneath
    /// it, so a reconnect can ask for a PIN again meanwhile; that ask waits.
    private var pairingPromptShowing = false
    /// A PIN typed after the hub's auth deadline closed the socket: sent on
    /// the next connection that asks, instead of prompting again.
    private var pendingPIN: String?
    /// This connection asked for a PIN: it had no token, or the hub refused
    /// the one offered.  Tells a 4001 about a PIN apart from any other.
    private var askedForPIN = false
    /// Whether this transport may raise the pairing prompt.  The composite
    /// says no for a hub it picked on its own.  Main thread.
    var mayPromptForPairing: () -> Bool = { true }

    init(client: LinkClientProtocol, hubID: String, hubName: String,
         tokens: LinkTokenStore, clientName: String) {
        self.client = client
        self.hubID = hubID
        self.hubName = hubName
        self.tokens = tokens
        self.clientName = clientName

        client.statePublisher
            .sink { [weak self] state in self?.clientStateChanged(state) }
            .store(in: &cancellables)
        client.devicesPublisher
            .sink { [weak self] devices in self?.remoteDevicesChanged(devices) }
            .store(in: &cancellables)
        client.onNotify = { [weak self] frame in
            guard let self = self, frame.handle == self.boundHandle else { return }
            self.notifyFanout.publish(LinkNotification(packet: frame.packet, origin: frame.origin,
                                                       receivedAt: Date()))
        }
        client.onResync = { [weak self] frame in
            guard let self = self, frame.handle == self.boundHandle else { return }
            self.notifyFanout.publish(LinkNotification(packet: Self.syntheticBulkInvalidated,
                                                       origin: 0, receivedAt: Date()))
        }
    }

    private static let syntheticBulkInvalidated = Data([0x02, 0x03, 0, 0, 0, 0, 0, 0])

    // MARK: - Connection

    /// Open (or re-open) the connection to the hub.
    func connect(to url: URL) {
        onMain {
            self.url = url
            self.wantConnection = true
            self.reconnectAttempt = 0
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.dial(url)
        }
    }

    /// The token is chosen once the hello names the hub that answered, so
    /// one hub's token is never offered to another at the same address.
    private func dial(_ url: URL) {
        askedForPIN = false
        client.connect(to: url, clientName: clientName,
                       tokenForHub: { [weak self] id in self?.storedToken(forHub: id) })
    }

    /// A hub reached by a typed address whose info endpoint never answered,
    /// or browsed without a `hid` in its TXT record, is known by a stand-in id.
    private var hasProvisionalID: Bool { hubID.hasPrefix("manual:") || hubID.hasPrefix("service:") }

    /// For a stand-in id, the key recording which hub issued its token.
    private var issuerKey: String { hubID + "#hid" }

    /// The token to offer the hub whose hello names `id` (spec 6.2).  Tokens
    /// live under this transport's own id, which for a browsed hub is its
    /// `hid`; the hello must name that same hub, so a host claiming another
    /// hub's id (they are public in TXT) is offered nothing.  A stand-in id
    /// has no hub id to compare, so its token goes only to the hub that
    /// issued it, or, for one an earlier build stored without that record, to
    /// the typed address as before.  Runs on the client's thread.
    private func storedToken(forHub id: String) -> String? {
        if hasProvisionalID {
            guard let token = tokens.token(forHub: hubID) else { return nil }
            if let issuer = tokens.token(forHub: issuerKey), issuer.lowercased() != id.lowercased() { return nil }
            return token
        }
        guard id.lowercased() == hubID.lowercased() else { return nil }
        return tokens.token(forHub: hubID)
    }

    private func storeToken(_ token: String) {
        tokens.setToken(token, forHub: hubID)
        if hasProvisionalID, let issuer = client.hubInfo?.id { tokens.setToken(issuer, forHub: issuerKey) }
    }

    /// The one token this transport could have offered, and its record.
    private func forgetToken() {
        tokens.removeToken(forHub: hubID)
        if hasProvisionalID { tokens.removeToken(forHub: issuerKey) }
    }

    /// Run now when already on the main thread (so tests and view actions see
    /// the effect synchronously), otherwise hop there.
    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    /// The browser listed the hub, at `url`; `reappeared` says it was absent
    /// from the previous list.  A session that is up is left alone whatever
    /// the address says: a dual-stack hub resolves to a different family from
    /// one probe to the next, and that is no reason to drop a working socket.
    /// The new address is kept for the next dial.  A session that is down is
    /// dialled now on news only: a new address, or the hub back after an
    /// absence while a backoff wait is pending.  The ladder is not reset, so a
    /// hub that keeps refusing cannot be hammered by browse traffic.
    func hubSeen(at url: URL, reappeared: Bool) {
        onMain {
            let moved = self.url != url
            self.url = url
            guard self.wantConnection, self.client.state != .ready else { return }
            guard moved || (reappeared && self.reconnectWork != nil) else { return }
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.dial(url)
        }
    }

    /// True when no session exists or the last one failed.  Connecting,
    /// authenticating and ready sessions are all "up" for the purpose of
    /// deciding whether the hub is really gone.
    var isSessionDown: Bool {
        switch client.state {
        case .disconnected, .failed: return true
        default: return false
        }
    }

    /// Bind to one of the hub's devices.  The device list may not have
    /// arrived yet, so bind by serial and resolve the handle when it does.
    /// Selecting a device again after the user cancelled pairing (which gave
    /// the connection up) is how they ask to try again.
    func bind(serial: String) {
        if serial != boundSerial { boundName = nil }
        boundSerial = serial
        resolveBinding()
        publishConnected()
        if !wantConnection, let url = url { connect(to: url) }
    }

    /// The bound device stays selected while the hub's inventory lacks it
    /// (the hub unreachable, the session restarting, the device dropped off
    /// the hub): a handle-255 placeholder keeps the picker on the device the
    /// user chose instead of falling back to whatever is listed first.
    private func resolveBinding() {
        guard let serial = boundSerial else {
            boundHandle = nil
            selectedSubject.send(nil)
            return
        }
        guard let info = client.devices.first(where: { $0.serial == serial }) else {
            boundHandle = nil
            publishProtocol(.unknown)
            selectedSubject.send(DSPiDevice(serial: serial, locationID: 0,
                                            hub: RemoteHubRef(hubID: hubID, hubName: hubName, handle: 255),
                                            remoteName: boundName))
            return
        }
        boundHandle = UInt8(truncatingIfNeeded: info.handle)
        boundName = info.name
        publishProtocol(Self.protocolState(of: info))
        selectedSubject.send(Self.device(from: info, hubID: hubID, hubName: hubName))
    }

    /// A board whose object carries protocol major 1 is paged; no protocol at
    /// all is a legacy board, or a hub older than spec 1.3 that does not say,
    /// and either way it takes no paged command.  Not called legacy here: only
    /// the computer the board is plugged into can update it.
    static func protocolState(of info: LinkDeviceInfo) -> DeviceProtocolState {
        guard let p = info.protocolVersion else { return .unknown }
        guard p.major == Int(VendorProtocolVersion.major) else {
            return .unsupported(major: UInt8(clamping: p.major))
        }
        return .paged(major: UInt8(clamping: p.major), minor: UInt8(clamping: p.minor))
    }

    private func publishProtocol(_ state: DeviceProtocolState) {
        if protocolSubject.value != state { protocolSubject.send(state) }
    }

    private func clientStateChanged(_ state: LinkClientState) {
        switch state {
        case .ready:
            reconnectAttempt = 0
            askedForPIN = false
            generationLock.lock(); generationValue &+= 1; generationLock.unlock()
            errorSubject.send(nil)
            protocolNotice = nil   // cleared above; publishConnected re-shows it
        case .awaitingAuth(let needsPairing) where needsPairing:
            askedForPIN = true
            if let pin = pendingPIN {
                pendingPIN = nil
                sendPIN(pin)
            } else {
                pair()
            }
        case .failed(let reason):
            errorSubject.send(reason)
            hubClosed(LinkCloseDisposition(closeCode: client.lastCloseCode))
            // The owner reads isConnected to decide what to do about the
            // failure, so it must already say false.
            publishConnected()
            onConnectionFailed?()
        case .disconnected:
            break
        default:
            break
        }
        publishConnected()
    }

    /// What the hub's close code asks for (spec 5).  A lost socket, a
    /// keepalive failure or a hub restart is retried with backoff; a normal
    /// close or a protocol error is final; a revoked token is dropped and the
    /// hub asked again, with backoff, so it can ask to pair.
    ///
    /// 4001 ends a session that did not authenticate in time.  When that
    /// session was waiting for a PIN, the PIN decides: one already typed
    /// redials now, a prompt still up redials on its answer, and with
    /// neither the transport stops rather than loop.  A session that offered
    /// a token was closed for some other reason (a bridge closes an address's
    /// oldest unauthenticated session when a third opens) and is retried.
    private func hubClosed(_ disposition: LinkCloseDisposition) {
        switch disposition {
        case .reconnect:
            scheduleReconnect()
        case .final:
            stopConnecting()
        case .authEnded:
            if pendingPIN != nil {
                redialNow()
            } else if pairingPromptShowing {
                break
            } else if askedForPIN {
                stopConnecting()
            } else {
                scheduleReconnect()
            }
        case .revoked:
            forgetToken()
            scheduleReconnect()
        }
    }

    /// The hub said not to come back.  Selecting the device again, or a PIN
    /// typed into a prompt still on screen, opens a new session.
    private func stopConnecting() {
        wantConnection = false
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    private func redialNow() {
        guard let url = url else { return }
        wantConnection = true
        reconnectWork?.cancel()
        reconnectWork = nil
        dial(url)
    }

    private func pair() {
        guard let prompt = pairingPrompt else {
            errorSubject.send("This hub needs pairing.")
            return
        }
        guard !pairingPromptShowing else { return }
        // A hub the user did not pick (the composite chose it because it was
        // open or held a token) gives up rather than raise a prompt nobody
        // asked for; selecting it then asks for the PIN.
        guard mayPromptForPairing() else { return pairingAnswered(nil) }
        pairingPromptShowing = true
        prompt(LinkPairingRequest(hubName: hubName, pinSource: client.pinSource)) { [weak self] pin in
            guard let self = self else { return }
            self.pairingPromptShowing = false
            self.pairingAnswered(pin)
        }
    }

    private func pairingAnswered(_ pin: String?) {
        guard let pin = pin else {
            wantConnection = false
            reconnectWork?.cancel()
            reconnectWork = nil
            client.disconnect()
            // A hub that asks to pair has refused any token we hold (revoked,
            // or the hub was reset).  Keeping it would let the composite
            // auto-select this hub again at once and ask for the PIN again.
            forgetToken()
            onPairingCancelled?()
            return
        }
        // The hub gives a client 30 s to authenticate; a slower answer finds
        // the socket closed.  Hold the PIN for the next connection, and open
        // one now when no reconnect is coming (the hub closed with 4001).
        guard case .awaitingAuth = client.state else {
            pendingPIN = pin
            if isSessionDown, reconnectWork == nil { redialNow() }
            return
        }
        sendPIN(pin)
    }

    private func sendPIN(_ pin: String) {
        client.pair(pin: pin, clientName: clientName, role: .control) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let token):
                // An open-access hub grants a session without a token.
                if !token.isEmpty { self.storeToken(token) }
            case .failure(let error):
                self.errorSubject.send("Pairing failed: \(error)")
                // A wrong PIN leaves the hub waiting; ask again.
                if case .rejected = error { self.pair() }
            }
        }
    }

    /// 1 s, 2 s, 4 s ... capped at 30 s (spec 5).  Main thread only: the
    /// delayed work is queued on the main queue, which every caller has a
    /// run loop for, unlike a Timer created on a GCD worker.
    private func scheduleReconnect() {
        guard wantConnection, let url = url else { return }
        let delay = min(30.0, pow(2.0, Double(reconnectAttempt)))
        reconnectAttempt += 1
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wantConnection else { return }
            self.reconnectWork = nil
            self.dial(url)
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func remoteDevicesChanged(_ infos: [LinkDeviceInfo]) {
        devicesSubject.send(infos.map { Self.device(from: $0, hubID: hubID, hubName: hubName) })
        resolveBinding()
        publishConnected()
    }

    /// Only a board this Console can drive counts as connected. Announcing a
    /// legacy or unknown-protocol board made the view model's first read fail
    /// locally and drop the socket, which reconnected into the same failure
    /// every few seconds; such a board now stays not-connected with a reason.
    private func publishConnected() {
        let bound = boundHandle.flatMap { h in client.devices.first { UInt8(truncatingIfNeeded: $0.handle) == h } }
        let online = boundHandle != nil && bound?.state != .offline
        let reachable = client.state == .ready && online
        let reason = reachable
            ? Self.unusableReason(protocolSubject.value, hubMinor: client.hubProto?.minor, hubName: hubName)
            : bound.flatMap { Self.offlineReason($0, hubName: hubName) }
        let value = reachable && reason == nil
        if connectedSubject.value != value { connectedSubject.send(value) }
        // Shown and cleared without disturbing another error, such as a
        // pairing failure, that is already on screen.
        if reason != protocolNotice {
            if let reason {
                errorSubject.send(reason)
            } else if errorSubject.value == protocolNotice {
                errorSubject.send(nil)
            }
            protocolNotice = reason
        }
    }

    /// A hub that let go of a board because another controller took its Wi-Fi control says so.
    static func offlineReason(_ d: LinkDeviceInfo, hubName: String) -> String? {
        guard d.state == .offline, let code = d.offlineReason else { return nil }
        let who = d.offlineHolder.flatMap { $0.isEmpty ? nil : $0 } ?? "another controller"
        switch code {
        case LinkOfflineReason.controlTaken: return "\(hubName) was disconnected because \(who) took control of this DSPi."
        case LinkOfflineReason.inUse: return "\(hubName) cannot reach this DSPi: it is in use by \(who)."
        default: return nil
        }
    }

    /// Why a reachable board cannot be driven, or nil when it can. A board
    /// without `protocol` is either legacy firmware or behind a hub older than
    /// spec 1.3, which does not say (spec 7.4, 13.1); the hub's own version
    /// tells the two apart.
    static func unusableReason(_ state: DeviceProtocolState, hubMinor: Int?, hubName: String) -> String? {
        switch state {
        case .paged:
            return nil
        case .unsupported(let major):
            return "This board speaks a newer DSPi protocol (version \(major)). Update DSPi Console to use it."
        case .legacy, .unknown:
            if let minor = hubMinor, minor < 3 {
                return "\(hubName) runs an older DSPi Link that cannot reach boards on firmware 1.1.7. Update the software on that hub."
            }
            return "This board runs firmware older than 1.1.7. Update it over USB with DSPi Console on the computer it is plugged into."
        }
    }

    /// `link` is the hub's own link to the board: over Wi-Fi there, firmware
    /// installs and wired-only commands are unavailable here too.
    static func device(from info: LinkDeviceInfo, hubID: String, hubName: String) -> DSPiDevice {
        DSPiDevice(serial: info.serial, locationID: 0,
                   hub: RemoteHubRef(hubID: hubID, hubName: hubName,
                                     handle: UInt8(truncatingIfNeeded: info.handle)),
                   remoteName: info.name,
                   link: info.link.flatMap { LinkDeviceLink(rawValue: $0.rawValue) })
    }

    // MARK: - DeviceTransport

    var session: LinkSessionID { client.sessionID }
    var generation: UInt64 { generationLock.lock(); defer { generationLock.unlock() }; return generationValue }

    var isConnected: Bool { connectedSubject.value }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { connectedSubject.eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] { devicesSubject.value }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { devicesSubject.eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? { selectedSubject.value }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { selectedSubject.eraseToAnyPublisher() }
    var errorMessage: String? { errorSubject.value }
    var errorMessagePublisher: AnyPublisher<String?, Never> { errorSubject.eraseToAnyPublisher() }
    /// From the device object's `protocol` field (spec 1.3, 7.4).
    var deviceProtocol: DeviceProtocolState { protocolSubject.value }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { protocolSubject.eraseToAnyPublisher() }

    /// From the board's own SYS.PAGE_COMMANDS, read once per connection.
    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        commandCache.get(generation: generation)?.implements(command, set: set)
    }

    func prepareCapabilities() {
        let gen = generation
        guard commandCache.get(generation: gen) == nil else { return }
        let set = DeviceCommandSet.read { page in
            self.getControlResult(request: VC.SYS.PAGE_COMMANDS.number, value: page,
                                  index: VC.SYS.PAGE_COMMANDS.usbIndex, length: 64)
        }
        if generation == gen { commandCache.set(set, generation: gen) }
    }
    private let commandCache = CommandSetCache()

    func selectDevice(_ device: DSPiDevice) { bind(serial: device.serial) }
    func reconnect() { if let url = url { connect(to: url) } }
    func disconnect() {
        onMain {
            self.wantConnection = false
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.client.disconnect()
        }
    }

    /// The command layer gave up on the link (a bulk read that never
    /// answered).  Drop the socket so the view model sees connected=false and
    /// re-runs its connect sequence on the next ready, then come back with
    /// backoff.  Called from GCD queues, so everything happens on main.
    func markDisconnected() {
        onMain {
            guard self.wantConnection else { return }
            self.client.disconnect()
            if self.connectedSubject.value { self.connectedSubject.send(false) }
            self.scheduleReconnect()
        }
    }

    /// Paged requests go only to a board whose device object carries protocol
    /// major 1 (spec 1.3, 7.4).  A legacy board, or one behind a hub older
    /// than 1.3 that does not say, would run a paged request as an unrelated
    /// 1.1.6 opcode, some of which reset the device or overwrite a preset.
    private func refusesPagedRequest(_ index: UInt16) -> Bool {
        index >> 8 != 0 && !protocolSubject.value.isPaged
    }

    /// Writes, the fire-and-forget ones included, go through the client,
    /// which holds back anything beyond the hub's `max_inflight` (spec 7.2).
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        guard !refusesPagedRequest(index) else { return }
        guard let handle = boundHandle else { return }
        let req = LinkCmdRequest(tag: 0, handle: handle, direction: .set, bRequest: request,
                                 wValue: value, wIndex: index, payload: data)
        client.command(req) { response in
            if response.status == .locked { DeviceLock.notice.post() }
            Self.showUnrecognized(response, request: req)
        }
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        guard !refusesPagedRequest(index) else { completion(.unsupported); return }
        guard let handle = boundHandle else { completion(.noDevice); return }
        let req = LinkCmdRequest(tag: 0, handle: handle, direction: .set, bRequest: request,
                                 wValue: value, wIndex: index, payload: data)
        client.command(req) { response in
            if response.status == .locked { DeviceLock.notice.post() }
            completion(response.status)
            // After the completion, whose own refusal notice (reason unknown)
            // this replaces with the code itself.
            Self.showUnrecognized(response, request: req)
        }
    }

    /// A TIMEOUT through a hub may be a slow hop, so a read gets one retry.
    var retriesTimedOutReads: Bool { true }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16)
        -> Result<Data, LinkStatus> {
        guard !refusesPagedRequest(index) else { return .failure(.unsupported) }
        guard let handle = boundHandle else { return .failure(.noDevice) }
        // A main-thread caller cannot be left waiting on the network: with no
        // ready session the answer is known now, so give it without a wait.
        if Thread.isMainThread, client.state != .ready { return .failure(.noDevice) }

        // The bulk read is the one the hub can answer from its cache in a
        // single reply; use it when offered and fall through on any failure.
        if request == VC.STORE.ALL_PARAMS.number, index & 0xFF00 == VC.STORE.ALL_PARAMS.usbIndex & 0xFF00,
           client.capabilities.contains(LinkCapability.snapshot.rawValue),
           let blob = awaitSnapshot(handle: handle), blob.count >= Int(length) {
            return .success(blob)
        }

        let req = LinkCmdRequest(tag: 0, handle: handle, direction: .get, bRequest: request,
                                 wValue: value, wIndex: index, wLength: length)
        var out: Result<Data, LinkStatus> = .failure(.timeout)
        waitFor { done in
            self.client.command(req) { response in
                out = response.status == .ok ? .success(response.payload) : .failure(response.status)
                Self.showUnrecognized(response, request: req)
                done()
            }
        }
        if case .failure(.locked) = out { DeviceLock.notice.post() }
        return out
    }

    /// Spec 8.1: a status code this build does not name is a final refusal
    /// that the client shows in hex. `status` already reads it as `.error`.
    private static func showUnrecognized(_ response: LinkCmdResponse, request: LinkCmdRequest) {
        guard response.hasUnrecognizedStatus else { return }
        let code = String(format: "0x%02X", response.rawStatus)
        let command = VendorCommand((request.wIndex & 0xFF00) | UInt16(request.bRequest))
        print("[LINK] \(command) wValue \(request.wValue) refused with unknown status \(code)")
        DeviceRefusal.notice.show("Device refused a request: status \(code)",
                                  detail: "\(command) (wValue \(request.wValue)): status \(code), not known to this Console",
                                  seconds: 5)
    }

    // MARK: - Lock

    /// A hub without the `lock` capability serialises commands itself, so the
    /// step is skipped (spec 7.7).  Any other failure to get the lock fails
    /// the flow rather than letting it run unlocked.  A viewer is refused
    /// `denied`, which is about this console's role, not another's lock.
    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool {
        guard client.capabilities.contains(LinkCapability.lock.rawValue) else { return true }
        DeviceLock.notice.note(DeviceLock.lockedMessage)
        guard let handle = boundHandle else {
            DeviceLock.notice.note(DeviceLock.notConnectedMessage)
            return false
        }
        let ms = Int(min(timeout, DeviceLock.maxTimeout) * 1000)
        var outcome: Result<Void, LinkClientError> = .failure(.timeout)
        waitFor { done in
            self.client.acquireLock(handle: handle, reason: reason, timeoutMs: ms) { result in
                outcome = result
                done()
            }
        }
        switch outcome {
        case .success:
            return true
        case .failure(.rejected(let code, _)) where code == LinkErrorCode.denied:
            DeviceLock.notice.post(DeviceLock.deniedMessage)
        case .failure:
            DeviceLock.notice.post()
        }
        return false
    }

    /// Fire and forget: the release travels on the same socket after the
    /// flow's last command, and a lost one expires on the hub.
    func releaseDeviceLock() {
        guard client.capabilities.contains(LinkCapability.lock.rawValue),
              let handle = boundHandle else { return }
        client.releaseLock(handle: handle)
    }

    private func awaitSnapshot(handle: UInt8) -> Data? {
        var blob: Data?
        waitFor { done in
            self.client.snapshot(handle: handle) { result in
                if case .success(let body) = result, let b64 = body.bulkB64 {
                    blob = Data(base64Encoded: b64)
                }
                done()
            }
        }
        return blob
    }

    /// Longest a main-thread caller is held.  Off main the hub's own limits
    /// apply; the client times a command out before this.
    static let mainThreadWait: TimeInterval = 1.0
    /// Non-zero while a main-thread wait is spinning the run loop.
    private var mainWaitDepth = 0

    /// Block the caller until `work` signals done.  The command layer calls
    /// the blocking GET off the main thread, where a semaphore is right.  The
    /// client completes on main, so a main-thread caller spins the run loop
    /// instead, for a short bounded time only: a hub that stops answering
    /// must not freeze the UI.  A timer that fires inside that spin and asks
    /// for another GET gets an immediate failure rather than nesting another
    /// spin, which is how a 60 ms poll once piled up 15 s waits.
    private func waitFor(_ work: (@escaping () -> Void) -> Void) {
        if Thread.isMainThread {
            guard mainWaitDepth == 0 else { return }
            mainWaitDepth += 1
            defer { mainWaitDepth -= 1 }
            var finished = false
            work { finished = true }
            let deadline = Date().addingTimeInterval(Self.mainThreadWait)
            while !finished && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        } else {
            let sem = DispatchSemaphore(value: 0)
            work { sem.signal() }
            _ = sem.wait(timeout: .now() + 15)
        }
    }

    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        notifyFanout.add(handler)
    }
}
