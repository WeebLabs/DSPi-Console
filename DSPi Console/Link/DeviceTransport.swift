//
//  DeviceTransport.swift
//  DSPi Console
//
//  The seam between the application and whatever carries its vendor
//  commands to a DSPi: the USB device driver today, an in-process DSPi Link
//  hub session or a WebSocket to a remote hub later.  DSPViewModel and the
//  tool windows talk only to this protocol.  See
//  Documentation/dspi_link_protocol_spec.md and networking_plan.md.
//

import Foundation
import Combine

/// Identifies one DSPi Link session on a hub.  Notifications carry the
/// session the hub attributes a change to, so a client can drop the echo of
/// its own writes and apply everyone else's.  0 means "unknown".
typealias LinkSessionID = UInt16

/// Status of one tunnelled command.  0x00..0x07 are the firmware's
/// CTRL_STATUS_* codes and must never diverge from them; 0x80 and above are
/// Link-level (spec section 8.1).  0x10..0x1A are the paged protocol's
/// VC_ERR_* result codes (client update guide, section 4).  `.error` is a
/// refusal whose reason is unknown, which 1.1.7 itself never reports.
enum LinkStatus: UInt8, Error, Equatable {
    case ok          = 0x00
    case busy        = 0x01
    case error       = 0x02
    case blocked     = 0x03
    case bulkLocked  = 0x04
    case crcError    = 0x05
    case oversize    = 0x06
    case frameError  = 0x07
    case vcUnknown     = 0x10   // no such page or command on this build
    case vcDirection   = 0x11   // the command has no GET, or no SET
    case vcLength      = 0x12   // wrong SET payload length
    case vcAddress     = 0x13   // wValue out of range
    case vcValue       = 0x14   // payload value out of range, or NaN
    case vcUnsupported = 0x15   // a valid value this platform cannot do
    case vcBlocked     = 0x16   // not allowed on this transport
    case vcBusy        = 0x17   // try again shortly
    case vcState       = 0x18   // not allowed in the current state
    case vcPinInvalid  = 0x19   // the GPIO cannot be used for this function
    case vcPinInUse    = 0x1A   // the GPIO is already claimed
    case noDevice    = 0x80
    case denied      = 0x81
    case timeout     = 0x82
    case tooLarge    = 0x83
    case rateLimited = 0x84
    case locked      = 0x85
    case unsupported = 0x86
    case badFrame    = 0x87

    /// Text for a user, for the statuses a user can act on.  LOCKED is the
    /// one shared wording for "another session holds the device".
    var userMessage: String? {
        switch self {
        case .locked: return DeviceLock.lockedMessage
        default: return nil
        }
    }

    /// The statuses a command is resent on, unchanged, after a short wait
    /// (spec 8.1): the device or hub did not run it. TIMEOUT is not one, as
    /// the command may have run; see `DeviceTransport.get` and `set`.
    var isRetryable: Bool {
        switch self {
        case .busy, .bulkLocked, .crcError, .rateLimited, .vcBusy: return true
        default: return false
        }
    }

    /// A poll that went unanswered: the display keeps its last value rather
    /// than reading this as "not supported".
    var isPollLoss: Bool { self == .timeout }

    /// A paged-protocol result code from the device.
    var isVendorResult: Bool { (0x10...0x1A).contains(rawValue) }

    /// A status from a Link frame.  A code this build does not name, the
    /// firmware's (0x08..0x7F, forwarded verbatim) or a newer Link code, is
    /// a final refusal (spec 1.3, 8.1), so it reads as `.error` (refused,
    /// reason unknown) rather than failing the frame and leaving the command
    /// to time out.  The frame keeps the byte for showing in hex.
    init(decoding raw: UInt8) {
        self = LinkStatus(rawValue: raw) ?? .error
    }
}

/// One notification packet from a device, as the transport delivered it.
/// `packet` is the verbatim v2 packet (byte 0 = 0x02); v1 packets and idle
/// keep-alives are never delivered.
struct LinkNotification {
    let packet: Data
    /// Session the change is attributed to, or 0 when unknown.  A transport
    /// that is the only host on its link (USB) attributes every HOST_SET and
    /// BULK_SET packet to its own session, since nobody else could have
    /// written it; the hub refines this per session later.
    let origin: LinkSessionID
    let receivedAt: Date

    var version: UInt8 { packet.first ?? 0 }
    var eventID: UInt8 { packet.count > 1 ? packet[packet.startIndex + 1] : 0 }
    /// ParamSource byte of a PARAM_CHANGED packet, or nil for other events.
    var paramSource: UInt8? {
        guard eventID == 0x02, packet.count >= 9 else { return nil }
        return packet[packet.startIndex + 8]
    }

    /// True when the firmware tags the change as a host or bulk write
    /// (PARAM_SRC_HOST_SET 1, PARAM_SRC_BULK_SET 2), which is the only kind a
    /// hub can attribute to one of its sessions.  Reads the source byte where
    /// each event puts it: PARAM_CHANGED and CS_AUX at 8, BULK_INVALIDATED at
    /// 4, RTA_CONFIG at 16, the two name events at 5.
    var isHostSourced: Bool {
        guard let source = attributionSource else { return false }
        return source == 1 || source == 2
    }

    /// The same test for a device reached over Wi-Fi, where the firmware tags
    /// our writes PARAM_SRC_UDP and HOST_SET means some USB host.
    var isUDPSourced: Bool {
        guard let source = attributionSource else { return false }
        return source == PARAM_SRC_UDP || source == 2
    }

    /// The same over BLE, where the firmware tags our writes PARAM_SRC_BLE.
    var isBLESourced: Bool {
        guard let source = attributionSource else { return false }
        return source == PARAM_SRC_BLE || source == 2
    }

    /// Whether this Mac's own write over `link` could have caused the change.
    func isOwnWrite(over link: LinkDeviceLink?) -> Bool {
        switch link {
        case .wifi?: return isUDPSourced
        case .ble?: return isBLESourced
        default: return isHostSourced
        }
    }

    private var attributionSource: UInt8? {
        let offset: Int
        switch eventID {
        case 0x02, 0x0C: offset = 8
        case 0x03: offset = 4
        case NOTIFY_EVT_RTA_CONFIG: offset = 16
        case NOTIFY_EVT_INPUT_SOURCE_NAME, NOTIFY_EVT_DEVICE_NAME: offset = 5
        default: return nil
        }
        guard packet.count > offset else { return nil }
        return packet[packet.startIndex + offset]
    }
}

/// Fans one notification stream out to any number of observers on the main
/// thread.  Observers hold the returned cancellable; dropping it unsubscribes.
final class NotificationFanout {
    private var handlers: [UUID: (LinkNotification) -> Void] = [:]
    private let lock = NSLock()

    func add(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        let id = UUID()
        lock.lock(); handlers[id] = handler; lock.unlock()
        return AnyCancellable { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); self.handlers.removeValue(forKey: id); self.lock.unlock()
        }
    }

    /// Deliver on the main thread, in registration-independent order.
    func publish(_ notification: LinkNotification) {
        lock.lock(); let snapshot = Array(handlers.values); lock.unlock()
        guard !snapshot.isEmpty else { return }
        if Thread.isMainThread {
            snapshot.forEach { $0(notification) }
        } else {
            DispatchQueue.main.async { snapshot.forEach { $0(notification) } }
        }
    }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return handlers.isEmpty }
}

/// What the application needs from a link to a DSPi.  The two transfer calls
/// keep the exact shapes the command layer already uses; everything else is
/// the connection and device-selection state the view model observes.
protocol DeviceTransport: AnyObject {
    /// This transport's own session id, for echo suppression.
    var session: LinkSessionID { get }

    /// Bumps whenever the underlying device connection is replaced, so work
    /// queued for one device is not delivered to the next (existing pattern).
    var generation: UInt64 { get }

    var isConnected: Bool { get }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { get }

    var availableDevices: [DSPiDevice] { get }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { get }

    var selectedDevice: DSPiDevice? { get }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { get }

    var errorMessage: String? { get }
    var errorMessagePublisher: AnyPublisher<String?, Never> { get }

    func selectDevice(_ device: DSPiDevice)
    func reconnect()
    func disconnect()

    /// Declare the link dead from the caller's side (a bulk read that failed
    /// outright).  Replaces writing `isConnected = false` on the USB object.
    func markDisconnected()

    /// Fire-and-forget SET (host to device).
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data)

    /// Blocking GET (device to host).  nil on any failure; use
    /// `getControlResult` when the failure kind matters.
    func getControlRequest(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Data?

    /// Blocking GET that reports why it failed.
    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus>

    /// A display poll whose loss costs nothing.  Over Wi-Fi it is sent once and
    /// answers TIMEOUT when late; elsewhere it is `getControlResult`.
    func pollControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus>

    /// Read what the connected board implements where the transport does not
    /// know it yet (a Wi-Fi link).  Blocking; the connect path calls it.
    func prepareCapabilities()

    /// SET that reports its outcome without blocking the caller.  `completion`
    /// runs once, on an arbitrary queue.  `.ok` means the device accepted the
    /// write, which for a deferred command means queued, not applied.
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void)

    /// Send the old 1.1.6 ENTER_BOOTLOADER to a board on this transport that
    /// was classified legacy, the only way to update it without BOOTSEL.
    /// `.unsupported` when there is no such board or it is not local.
    func enterLegacyBootloader() -> LinkStatus

    /// Whether the connected board implements `command` (SYS.PAGE_COMMANDS);
    /// nil when not known, as for a remote board.
    func implements(_ command: VendorCommand, set: Bool) -> Bool?

    /// The connected board's vendor protocol generation.
    var deviceProtocol: DeviceProtocolState { get }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { get }

    /// Subscribe to the device's notification stream.  Delivered on the main
    /// thread.  Drop the cancellable to unsubscribe.
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable

    /// Take the hub's exclusive device lock (spec 7.7) so other sessions'
    /// commands answer LOCKED until `releaseDeviceLock`.  Blocking; call off
    /// the main thread.  False when another session holds it.  The release
    /// never blocks.
    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool
    func releaseDeviceLock()

    /// Retry a read that timed out (spec 8.1). True for a Link transport,
    /// where a TIMEOUT may be a slow hop; a USB timeout means the board is
    /// not answering, and retrying would only double the wait.
    var retriesTimedOutReads: Bool { get }
}

/// Spec 8.1 retry timing.
enum CommandRetry {
    /// Waits before each resend of a command answered with a retryable status.
    static let delays: [TimeInterval] = [0.03, 0.06, 0.12]
    /// Wait before the one retry of a timed-out read.
    static let timedOutReadDelay: TimeInterval = 0.15
}

/// Numbers every write per transport, command and address, so a resend can
/// tell whether a newer write to the same control has gone out since: the
/// old value must not land after it.
final class WriteSequence {
    static let shared = WriteSequence()
    struct Key: Hashable { let transport: ObjectIdentifier; let command: UInt16; let value: UInt16 }
    private var latest: [Key: UInt64] = [:]
    private let lock = NSLock()

    func begin(_ key: Key) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let next = (latest[key] ?? 0) &+ 1
        latest[key] = next
        return next
    }

    func isLatest(_ key: Key, _ sequence: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return latest[key] == sequence
    }
}

/// A write the device turned down.
struct VendorRefusal: Equatable {
    let command: VendorCommand
    let value: UInt16
    let status: LinkStatus

    /// Worth telling the user: every final refusal (spec 8.1), retryable
    /// codes included once their retries ran out, since the write is lost.
    /// Not a lost link, which the connection state shows, or a lock, which
    /// has its own notice.
    var isReportable: Bool {
        switch status {
        case .ok, .noDevice, .locked: return false
        default: return true
        }
    }

    /// Plain words for the reason.
    var reason: String {
        switch status {
        case .vcValue: return "value out of range"
        case .vcState: return "not allowed in the current state"
        case .vcUnsupported: return "not supported on this board"
        case .vcAddress: return "no such channel, output or slot"
        case .vcUnknown: return "not supported by this firmware"
        case .vcLength, .vcDirection: return "malformed request"
        case .vcBlocked: return "available over USB only"
        case .vcPinInvalid: return "that pin cannot be used for this"
        case .vcPinInUse: return "that pin is already in use"
        case .vcBusy, .busy, .bulkLocked: return "the device stayed busy"
        case .rateLimited: return "the hub was overloaded"
        case .denied: return "not permitted for this console"
        case .unsupported: return "not supported by this hub"
        case .tooLarge, .oversize: return "too large for this connection"
        case .blocked: return "not allowed over this connection"
        case .timeout: return "no answer in time; it may not have been applied"
        case .crcError, .frameError, .badFrame: return "damaged in transit"
        default: return "reason unknown"
        }
    }
}

/// Shows the latest refused write for a few seconds, next to the lock notice,
/// and publishes each one so the view model can re-read the device.
final class DeviceRefusalNotice: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var detail: String?
    /// 2 for a message whose recovery step must be read, not truncated.
    @Published private(set) var lines = 1
    let refusals = PassthroughSubject<VendorRefusal, Never>()
    private var clearWork: DispatchWorkItem?

    func post(_ refusal: VendorRefusal) {
        guard refusal.status != .ok else { return }
        guard refusal.isReportable else { return }
        print("[VENDOR] \(refusal.command) wValue \(refusal.value) refused: \(refusal.reason)")
        DispatchQueue.main.async {
            self.setMessage("Device refused a change: \(refusal.reason)",
                            detail: "\(refusal.command) (wValue \(refusal.value)): \(refusal.reason)", seconds: 5)
            self.refusals.send(refusal)
        }
    }

    /// Main thread.
    fileprivate func setMessage(_ message: String, detail: String?, seconds: TimeInterval, lines: Int = 1) {
        self.message = message
        self.detail = detail
        self.lines = lines
        clearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.message = nil; self?.detail = nil; self?.lines = 1 }
        clearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

extension DeviceRefusalNotice {
    /// Show `message` in the same place, for an outcome that is not one
    /// refused write: a revert that could not restore everything, pins a
    /// restore replaced.  `detail` is the hover text.  Main thread or not.
    func show(_ message: String, detail: String? = nil, seconds: TimeInterval = 8, lines: Int = 1) {
        DispatchQueue.main.async { self.setMessage(message, detail: detail, seconds: seconds, lines: lines) }
    }
}

enum DeviceRefusal {
    static let notice = DeviceRefusalNotice()
}

/// Carries a status from a completion that may land after a timed-out wait.
final class StatusBox {
    private var value: LinkStatus?
    private let lock = NSLock()
    func set(_ v: LinkStatus) { lock.lock(); if value == nil { value = v }; lock.unlock() }
    func get() -> LinkStatus? { lock.lock(); defer { lock.unlock() }; return value }
}

/// Shared wording and limits for the device lock.
enum DeviceLock {
    static let lockedMessage = "Another console is applying changes"
    /// A viewer session asked for the lock: the hub refuses it `denied`
    /// (spec 7.7), and nobody else is to blame.
    static let deniedMessage = "This console has view-only access to this device and cannot make changes"
    /// The lock was asked for with no device to lock on this connection.
    static let notConnectedMessage = "The device is not connected"
    /// Hubs cap a lock at 60 s (spec 7.7).
    static let maxTimeout: TimeInterval = 60

    /// Most recent LOCKED rejection of an ordinary command, for the status
    /// row.  Posted by the transports, so no command needs its own error path.
    static let notice = DeviceLockNotice()

    /// Why the last lock or command was refused, for a flow's own alert.
    /// Every lock attempt resets it, so it never carries an older refusal.
    static var refusalMessage: String { notice.lastRefusal }
}

/// Briefly shows that a command was refused because another session holds
/// the lock.  Clears itself a few seconds after the last refusal.
final class DeviceLockNotice: ObservableObject {
    @Published private(set) var message: String?
    private var clearWork: DispatchWorkItem?
    private let lock = NSLock()
    private var _lastRefusal = DeviceLock.lockedMessage

    /// Set when posted, on the poster's thread, so a flow that failed to get
    /// the lock can word its alert from it straight away.
    var lastRefusal: String { lock.lock(); defer { lock.unlock() }; return _lastRefusal }

    /// Record why a lock attempt failed, or reset it at the start of one,
    /// without showing anything in the status row.
    func note(_ text: String) {
        lock.lock(); _lastRefusal = text; lock.unlock()
    }

    func post(_ text: String = DeviceLock.lockedMessage) {
        note(text)
        DispatchQueue.main.async {
            self.message = text
            self.clearWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.message = nil }
            self.clearWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }
    }
}

extension DeviceTransport {
    /// True when a notification's origin names this transport's own session,
    /// so the change is the echo of a write already applied locally.  Origin
    /// 0 is "unattributed" (a knob turn, the OS volume slider, a hub that did
    /// not tell us our id) and is never ours, even while our own session id
    /// is still 0.
    func isOwnWrite(origin: LinkSessionID) -> Bool {
        origin != 0 && origin == session
    }

    func getControlRequest(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Data? {
        if case .success(let data) = getControlResult(request: request, value: value, index: index, length: length) {
            return data
        }
        return nil
    }

    // MARK: Paged commands

    /// GET a paged command.  `value` is the command's address, 0 for none.
    func get(_ command: VendorCommand, value: UInt16 = 0, length: UInt16) -> Result<Data, LinkStatus> {
        read(command, value: value, length: length, poll: false)
    }

    /// A poll is never retried after a timeout: the next one is already due.
    private func read(_ command: VendorCommand, value: UInt16, length: UInt16, poll: Bool) -> Result<Data, LinkStatus> {
        if let refusal = Self.localRefusal(command, isGet: true, payload: nil) { return .failure(refusal) }
        // A command this build lacks: answer as the board would, without
        // spending a transfer on it.
        if implements(command, set: false) == false { return .failure(.vcUnknown) }
        let read = {
            poll ? self.pollControlResult(request: command.number, value: value, index: command.usbIndex, length: length)
                 : self.getControlResult(request: command.number, value: value, index: command.usbIndex, length: length)
        }
        var result = read()
        // Spec 8.1: resend on a status that says it did not run; retry a
        // timed-out read once, as a read changes nothing.
        for delay in CommandRetry.delays {
            guard case .failure(let status) = result, status.isRetryable else { break }
            Thread.sleep(forTimeInterval: delay)
            result = read()
        }
        if !poll, retriesTimedOutReads, case .failure(.timeout) = result {
            Thread.sleep(forTimeInterval: CommandRetry.timedOutReadDelay)
            result = read()
        }
        return result
    }

    func pollControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        getControlResult(request: request, value: value, index: index, length: length)
    }

    func prepareCapabilities() {}

    /// A periodic display read: one attempt, no retries, because the next
    /// poll is already due.  Over Wi-Fi a late or lost reply is dropped.
    func poll(_ command: VendorCommand, value: UInt16 = 0, length: UInt16) -> Result<Data, LinkStatus> {
        read(command, value: value, length: length, poll: true)
    }

    /// `poll`, nil on any failure.  A display that hides on nil should use
    /// `poll` and keep its last value on `isPollLoss`.
    func pollData(_ command: VendorCommand, value: UInt16 = 0, length: UInt16) -> Data? {
        if case .success(let data) = poll(command, value: value, length: length) { return data }
        return nil
    }

    /// GET a paged command, nil on any failure.
    func getData(_ command: VendorCommand, value: UInt16 = 0, length: UInt16) -> Data? {
        if case .success(let data) = get(command, value: value, length: length) { return data }
        return nil
    }

    /// SET of a paged command that does not wait for the device, for live
    /// drags and for writes the UI has already shown.  1.1.6 accepted most bad
    /// writes silently; 1.1.7 refuses them, so a refusal is still reported, to
    /// `DeviceRefusal.notice`, which tells the user and lets the view model
    /// re-read what the device really holds.  Use `set` to handle it yourself.
    func send(_ command: VendorCommand, value: UInt16 = 0, data: Data = Data()) {
        set(command, value: value, data: data) { status in
            DeviceRefusal.notice.post(VendorRefusal(command: command, value: value, status: status))
        }
    }

    /// SET of a paged command that reports the outcome.  `completion` runs on
    /// an arbitrary queue.  A write answered with a retryable status is resent
    /// unchanged (spec 8.1) unless a newer write to the same command and
    /// address has gone out since, which then carries the intent and this one
    /// completes `.ok`.  `retry: false` is for a caller that resends itself
    /// (`BandWriter`, which resends the newest value instead).
    func set(_ command: VendorCommand, value: UInt16 = 0, data: Data = Data(), retry: Bool = true,
             completion: @escaping (LinkStatus) -> Void) {
        if let refusal = Self.localRefusal(command, isGet: false, payload: data) {
            completion(refusal)
            return
        }
        guard retry else {
            sendControlResult(request: command.number, value: value, index: command.usbIndex,
                              data: data, completion: completion)
            return
        }
        let key = WriteSequence.Key(transport: ObjectIdentifier(self), command: command.id, value: value)
        attemptSet(command, value: value, data: data, key: key,
                   sequence: WriteSequence.shared.begin(key), attempt: 0, completion: completion)
    }

    private func attemptSet(_ command: VendorCommand, value: UInt16, data: Data, key: WriteSequence.Key,
                            sequence: UInt64, attempt: Int, completion: @escaping (LinkStatus) -> Void) {
        sendControlResult(request: command.number, value: value, index: command.usbIndex,
                          data: data) { [weak self] status in
            guard status.isRetryable, attempt < CommandRetry.delays.count else {
                completion(status)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + CommandRetry.delays[attempt]) {
                guard let self else { completion(.noDevice); return }
                guard WriteSequence.shared.isLatest(key, sequence) else { completion(.ok); return }
                self.attemptSet(command, value: value, data: data, key: key, sequence: sequence,
                                attempt: attempt + 1, completion: completion)
            }
        }
    }

    /// Blocking form of `set`, for flows that need the verdict before going
    /// on (flash saves, preset flows, pin changes).  Blocks like a GET does, so
    /// prefer calling it off the main thread.
    func setAndWait(_ command: VendorCommand, value: UInt16 = 0, data: Data = Data(), retry: Bool = true,
                    timeout: TimeInterval = 10) -> LinkStatus {
        let box = StatusBox()
        if Thread.isMainThread {
            // A transport may complete on the main queue (NetworkTransport
            // does), so a semaphore here would wait out the timeout instead.
            set(command, value: value, data: data, retry: retry) { box.set($0) }
            let deadline = Date().addingTimeInterval(timeout)
            while box.get() == nil, Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            return box.get() ?? .timeout
        }
        let sem = DispatchSemaphore(value: 0)
        set(command, value: value, data: data, retry: retry) { box.set($0); sem.signal() }
        guard sem.wait(timeout: .now() + timeout) == .success else { return .timeout }
        return box.get() ?? .timeout
    }

    /// Refuse locally what the registry says the device would refuse, so a
    /// mistake in the app never costs a bus round trip or a flash-busy wait.
    static func localRefusal(_ command: VendorCommand, isGet: Bool, payload: Data?) -> LinkStatus? {
        guard let info = VendorCommandRegistry.info(for: command) else { return .vcUnknown }
        if isGet { return info.hasGet ? nil : .vcDirection }
        guard info.hasSet else { return .vcDirection }
        let count = payload?.count ?? 0
        guard count >= info.setMin, count <= info.setMax else { return .vcLength }
        return nil
    }

    /// Only a local USB board can be updated from its legacy state (decision 2
    /// of the paged-protocol port plan); remote transports and fakes refuse.
    func enterLegacyBootloader() -> LinkStatus { .unsupported }

    var retriesTimedOutReads: Bool { false }

    func implements(_ command: VendorCommand, set: Bool) -> Bool? { nil }

    func implements(_ command: VendorCommand) -> Bool? { implements(command, set: false) }

    /// With no hub there is nobody to lock out (USB, test fakes).
    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool { true }
    func releaseDeviceLock() {}

    /// Run `body` holding the device lock, released on every exit.  nil, with
    /// `body` never run, when another session holds the lock.
    func withDeviceLock<T>(reason: String, timeout: TimeInterval, _ body: () throws -> T) rethrows -> T? {
        guard acquireDeviceLock(reason: reason, timeout: timeout) else { return nil }
        defer { releaseDeviceLock() }
        return try body()
    }
}

/// One connection's command set, keyed by the transport generation it was read on.
final class CommandSetCache {
    private var entry: (generation: UInt64, set: DeviceCommandSet)?
    private let lock = NSLock()

    func get(generation: UInt64) -> DeviceCommandSet? {
        lock.lock(); defer { lock.unlock() }
        return entry?.generation == generation ? entry?.set : nil
    }

    func set(_ set: DeviceCommandSet, generation: UInt64) {
        lock.lock(); entry = (generation, set); lock.unlock()
    }
}
