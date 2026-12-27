//
//  WiFiAdoption.swift
//  DSPi Console
//
//  Sets a device up for Wi-Fi control while it is attached over USB: joins
//  a network, provisions the control token and records the device.  Command
//  sequences follow the firmware's tools/radio/wifi_setup.py and udp_ctrl.py;
//  token rules are DSPi-Link spec 9.1.2.  Logic only, the Settings UI binds.
//

import Foundation
import Combine

// MARK: - Device values

/// RADIO.WIFI_STATUS byte 0 (firmware radio/wifi_join.h, append only).
enum WiFiJoinState: Equatable {
    case off, waitRadio, joining, joined, retryWait, failed
    case other(UInt8)

    init(raw: UInt8) {
        switch raw {
        case 0: self = .off
        case 1: self = .waitRadio
        case 2: self = .joining
        case 3: self = .joined
        case 4: self = .retryWait
        case 5: self = .failed
        default: self = .other(raw)
        }
    }
}

/// RADIO.WIFI_STATUS byte 1.
enum WiFiJoinReason: Equatable {
    case none, notFound, authFailed, handshake, joinFailed, timeout, linkLost, ioctl, badConfig, radio
    case other(UInt8)

    init(raw: UInt8) {
        let all: [WiFiJoinReason] = [.none, .notFound, .authFailed, .handshake, .joinFailed, .timeout,
                                     .linkLost, .ioctl, .badConfig, .radio]
        self = Int(raw) < all.count ? all[Int(raw)] : .other(raw)
    }

    var text: String {
        switch self {
        case .none: return "no reason given"
        case .notFound: return "network not found"
        case .authFailed: return "authentication failed"
        case .handshake: return "the security handshake failed"
        case .joinFailed: return "the network refused the join"
        case .timeout: return "the join took too long"
        case .linkLost: return "the connection was lost"
        case .ioctl: return "the radio refused the request"
        case .badConfig: return "the stored settings are unusable"
        case .radio: return "the radio restarted"
        case .other(let raw): return "reason \(raw)"
        }
    }
}

/// RADIO.WIFI_COMMIT security byte.
enum WiFiSecurity: UInt8, CaseIterable {
    case auto = 0, open = 1, wpa2 = 2, wpa3 = 3, wpa2wpa3 = 4
}

/// Whether the device holds a control token, and whether this Mac has it.
/// The token cannot be read back, so "this Mac" means the keychain holds one
/// for the serial, not that the two were compared.
enum WiFiTokenState: Equatable {
    case setOnThisMac, setByAnotherMac, notSet
}

/// What the Settings UI shows for one device's radio.
struct RadioSnapshot: Equatable {
    var serial: String
    /// Lower-case, colon separated.
    var mac: String
    var wifiState: WiFiJoinState
    var wifiReason: WiFiJoinReason
    var wifiEnabled: Bool
    /// The stored network, nil when none.
    var ssid: String?
    /// Only while joined.
    var rssi: Int?
    var channel: Int?
    /// Only while the device holds a DHCP address.
    var ipAddress: String?
    /// The stored enable bit, and whether the UDP service is running.
    var controlEnabled: Bool
    var controlLive: Bool
    var tokenState: WiFiTokenState
    /// Port in use, and the stored one (0 means the default).
    var port: UInt16
    var storedPort: UInt16
    /// Stored open mode bit (any client on the network, no token), and whether it is live.
    var openMode = false
    var openModeLive = false
    /// The firmware has BLE control (RADIO.BLE_STATUS answers), its stored bit, and flag 16 (running).
    var bleSupported = false
    var bleEnabled = false
    var bleLive = false
    /// The regulatory country in use (fixed in the firmware); nil when the GET did not answer.
    var country: RadioReplies.WiFiCountry?
}

/// Reply layouts of the RADIO page commands adoption reads.
enum RadioReplies {
    struct WiFiStatus {
        var state: WiFiJoinState
        var reason: WiFiJoinReason
        var flags: UInt8
        var rssi: Int8
        var channel: UInt8
        var attempts: UInt16
        var joins: UInt16
        /// A radio settings flash write is queued (flag 4).
        var writePending: Bool { flags & 0x04 != 0 }
        var enabled: Bool { flags & 0x02 != 0 }
    }

    /// RADIO.WIFI_COUNTRY GET.  Bytes 0-1 (the stored code) mean nothing since the
    /// country became fixed in the firmware, so only the code in use is kept.
    struct WiFiCountry: Equatable {
        var inUse: String
        /// Flag 1: the radio refused the firmware's code and runs on worldwide channels (XX).
        var refused: Bool
    }

    struct CtrlConfig {
        var bits: UInt8
        var flags: UInt8
        var storedPort: UInt16
        var portInUse: UInt16
        var tokenProvisioned: Bool { flags & 0x01 != 0 }
        var udpLive: Bool { flags & 0x04 != 0 }
        var openStored: Bool { bits & RadioReplies.openBit != 0 }
        var openLive: Bool { flags & 0x08 != 0 }
        var bleStored: Bool { bits & RadioReplies.bleBit != 0 }
        var bleLive: Bool { flags & BLEControl.ctrlLiveFlag != 0 }
    }

    /// RADIO.CTRL_CONFIG enable bits: 1 UDP, 2 BLE, 4 open mode (no token check).
    static let udpBit: UInt8 = 0x01
    static let bleBit: UInt8 = BLEControl.ctrlConfigBit
    static let openBit: UInt8 = 0x04

    /// RADIO.WIFI_ENABLE payload.
    static func wifiEnablePayload(_ on: Bool) -> Data { Data([on ? 1 : 0]) }

    static let statusLength: UInt16 = 32
    static let serialLength: UInt16 = 16
    static let wifiStatusLength: UInt16 = 40
    static let ssidLength: UInt16 = 33
    static let netStatusLength: UInt16 = 68
    static let ctrlConfigLength: UInt16 = 8
    static let wifiCountryLength: UInt16 = 6

    static func mac(fromStatus d: Data) -> String? {
        let b = [UInt8](d)
        guard b.count >= 18 else { return nil }
        return WiFiDeviceRecord.macString(Data(b[12..<18]))
    }

    static func serial(_ d: Data) -> String? {
        let s = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    static func wifiStatus(_ d: Data) -> WiFiStatus? {
        let b = [UInt8](d)
        guard b.count >= Int(wifiStatusLength) else { return nil }
        return WiFiStatus(state: WiFiJoinState(raw: b[0]), reason: WiFiJoinReason(raw: b[1]), flags: b[3],
                          rssi: Int8(bitPattern: b[4]), channel: b[5],
                          attempts: WiFiWire.le16(b, 12), joins: WiFiWire.le16(b, 14))
    }

    static func ssid(_ d: Data) -> String? {
        ssidBytes(d).map { String(decoding: $0, as: UTF8.self) }
    }

    static func ssidBytes(_ d: Data) -> [UInt8]? {
        let b = [UInt8](d)
        guard let n = b.first, n > 0, b.count >= 1 + Int(min(n, 32)) else { return nil }
        return Array(b[1..<(1 + Int(min(n, 32)))])
    }

    /// The address in use (NET_STATUS flag 2), dotted.
    static func ipAddress(fromNetStatus d: Data) -> String? {
        let b = [UInt8](d)
        guard b.count >= 8, b[1] & 0x02 != 0 else { return nil }
        return b[4..<8].map(String.init).joined(separator: ".")
    }

    static func wifiCountry(_ d: Data) -> WiFiCountry? {
        let b = [UInt8](d)
        guard b.count >= Int(wifiCountryLength),
              b[2...3].allSatisfy({ (0x41...0x5A).contains($0) }) else { return nil }
        return WiFiCountry(inUse: String(decoding: b[2...3], as: UTF8.self), refused: b[4] & 0x01 != 0)
    }

    static func ctrlConfig(_ d: Data) -> CtrlConfig? {
        let b = [UInt8](d)
        guard b.count >= Int(ctrlConfigLength) else { return nil }
        return CtrlConfig(bits: b[0], flags: b[1], storedPort: WiFiWire.le16(b, 2), portInUse: WiFiWire.le16(b, 4))
    }

    /// RADIO.CTRL_CONFIG SET: u8 enable bits (1 UDP), u8 0, u16 port.
    static func ctrlConfigPayload(udp: Bool, port: UInt16) -> Data {
        ctrlConfigPayload(bits: udp ? udpBit : 0, port: port)
    }

    static func ctrlConfigPayload(bits: UInt8, port: UInt16) -> Data {
        Data([bits, 0, UInt8(truncatingIfNeeded: port), UInt8(truncatingIfNeeded: port >> 8)])
    }
}

// MARK: - Model state

enum WiFiAdoptionError: Error, Equatable {
    case wrongPassphrase
    case networkNotFound
    case noAddress
    case joinFailed(WiFiJoinReason)
    case radioAbsent
    case tokenUnknownHere
    case deviceRefused(LinkStatus)
    case timedOut
    case notOverUSB
    case invalidSSID
    case invalidPassphrase
    case invalidPort
    case keychainUnavailable
    /// The firmware has no BLE control (RADIO.BLE_STATUS unknown).
    case bluetoothUnsupported
    /// The device went away (unplugged, reset) before the action finished.
    case disconnected
    /// The SET was accepted but the flash write was still queued at the deadline.
    case stillSaving

    var userMessage: String {
        switch self {
        case .wrongPassphrase:
            return "The network rejected the passphrase. Check it and try again."
        case .networkNotFound:
            return "The device could not find that network. Check the name and that it is in range."
        case .noAddress:
            return "The device joined the network but did not get an address from it."
        case .joinFailed(let reason):
            return "The device could not join the network (\(reason.text))."
        case .radioAbsent:
            return "This device has no Wi-Fi radio, or its firmware was built without one."
        case .tokenUnknownHere:
            return "Wi-Fi control on this device was set up from another Mac. Replace its access key to control it from this Mac."
        case .deviceRefused(let status):
            return "The device refused the change: \(VendorRefusal(command: VC.RADIO.STATUS, value: 0, status: status).reason)."
        case .timedOut:
            return "The device did not finish in time. Try again."
        case .notOverUSB:
            return "Connect the device over USB to change its Wi-Fi settings."
        case .invalidSSID:
            return "A network name is 1 to 32 bytes long."
        case .invalidPassphrase:
            return "A passphrase is 8 to 63 characters, or 64 hexadecimal digits."
        case .invalidPort:
            return "The port must be 1024 or above."
        case .keychainUnavailable:
            return "The access key could not be saved in the keychain."
        case .bluetoothUnsupported:
            return "This device's firmware does not offer Bluetooth control."
        case .disconnected:
            return "The device was disconnected before the change finished. Reconnect it over USB and check this page."
        case .stillSaving:
            return "The device is still saving. Check this page again in a moment."
        }
    }
}

enum WiFiJoinStage: Equatable {
    case sendingNetwork, saving, connecting, waitingForAddress
}

enum WiFiAdoptionState: Equatable {
    case idle
    case reading
    case radioAbsent
    case ready(RadioSnapshot)
    case joining(WiFiJoinStage)
    case joined
    case enablingControl
    case controlOn
    /// The device holds a token this Mac does not: nothing is written until
    /// `confirmReplaceToken()`, since replacing it locks out its holder.
    case needsTokenReplaceConfirmation
    case disablingControl
    case enablingBluetooth
    case disablingBluetooth
    case changingOpenMode
    case forgettingNetwork
    case forgettingPairings
    case resettingWireless
    case failed(WiFiAdoptionError)
}

/// The WIFI_FORGET scopes that need a confirmation before anything is written.
enum WirelessReset: Equatable {
    /// Scope 2: every Bluetooth pairing, nothing else.
    case bluetoothPairings
    /// Scope 1: every radio setting, the control token and all pairings.
    case everything

    var scope: UInt8 { self == .bluetoothPairings ? 2 : 1 }
}

/// Every wait and poll adoption does.  Tests pass short ones.
struct WiFiAdoptionTiming {
    /// One SET's answer.
    var setTimeout: TimeInterval = 10
    /// A queued radio settings flash write (WIFI_STATUS flag 4) to finish.
    var writeTimeout: TimeInterval = 8
    var writePoll: TimeInterval = 0.1
    /// From the settings write to JOINED or FAILED.
    var joinTimeout: TimeInterval = 60
    var joinPoll: TimeInterval = 0.25
    /// NOT_FOUND attempts in a row before giving up early; the firmware
    /// itself keeps retrying a missing network.
    var notFoundAttempts = 3
    /// From JOINED to a DHCP address in use.
    var addressTimeout: TimeInterval = 20
    var addressPoll: TimeInterval = 0.25
    /// From the CTRL_CONFIG write to the token and UDP flags reading back.
    var liveTimeout: TimeInterval = 5
    var livePoll: TimeInterval = 0.1
    /// VC_ERR_BUSY resends of CTRL_TOKEN and CTRL_CONFIG, beyond the
    /// transport's own short retries.  The stage stays busy while open.
    var busyAttempts = 50
    var busyInterval: TimeInterval = 0.1

    static let standard = WiFiAdoptionTiming()
}

// MARK: - Model

/// Drives one device's radio set-up over its USB transport.  Call the actions
/// on the main thread; device work runs on a private queue and state is
/// published on the main thread.  One action runs at a time; others are ignored.
final class WiFiAdoption: ObservableObject {
    @Published private(set) var state: WiFiAdoptionState = .idle
    /// The latest radio reading, kept across action states.
    @Published private(set) var snapshot: RadioSnapshot?
    @Published private(set) var isWorking = false
    /// A requested reset waiting for `confirmReset()`; nothing is written meanwhile.
    @Published private(set) var pendingReset: WirelessReset?
    /// The reset the latest action was, so the page can put its failure under the right section.
    @Published private(set) var lastReset: WirelessReset?

    private let transport: DeviceTransport
    private let isLocalUSB: () -> Bool
    private let tokens: WiFiTokenStore
    private let records: WiFiDeviceRecords
    private let bleRecords: BLEDeviceRecords
    private let timing: WiFiAdoptionTiming
    private let queue = DispatchQueue(label: "com.weeblabs.dspi-console.wifi-adoption")
    /// Main thread only.
    private var pendingPort: UInt16 = 0
    /// The token replace being confirmed is for Bluetooth control, not Wi-Fi.
    private var pendingBluetooth = false

    /// `isLocalUSB` is asked before every action: the token and passphrase
    /// commands are USB only, and adoption must never run over a hub or Wi-Fi.
    init(transport: DeviceTransport, isLocalUSB: @escaping () -> Bool,
         tokens: WiFiTokenStore = WiFiTokenStore(), records: WiFiDeviceRecords = WiFiDeviceRecords(),
         bleRecords: BLEDeviceRecords = BLEDeviceRecords(), timing: WiFiAdoptionTiming = .standard) {
        self.transport = transport
        self.isLocalUSB = isLocalUSB
        self.tokens = tokens
        self.records = records
        self.bleRecords = bleRecords
        self.timing = timing
    }

    // MARK: Actions

    /// GETs only, so it also runs over Wi-Fi or a hub to fill the read-only page.
    func refresh() {
        let usb = isLocalUSB()
        run(.reading, needsUSB: false) { [self] in
            do {
                let snap = try readSnapshot()
                if usb { refreshRecord(snap) }
                noteBluetooth(snap)
                return .ready(snap)
            } catch WiFiAdoptionError.radioAbsent {
                return .radioAbsent
            }
        }
    }

    /// Read again while the device is still connecting.  After an action's
    /// result only the snapshot changes, except that a failed join the device
    /// has since completed becomes `.joined`.
    func followConnecting() {
        guard Thread.isMainThread, !isWorking else { return }
        if case .ready = state { refresh(); return }
        queue.async { [self] in
            guard let snap = try? readSnapshot() else { return }
            DispatchQueue.main.async {
                guard !self.isWorking else { return }
                self.snapshot = snap
                guard case .failed(let error) = self.state, snap.wifiState == .joined, snap.ipAddress != nil else { return }
                switch error {
                case .networkNotFound, .wrongPassphrase, .noAddress, .joinFailed: self.state = .joined
                default: break
                }
            }
        }
    }

    /// The passphrase goes to the device and is dropped; Console never keeps it.
    /// An empty one is only valid with `.open` or `.auto`: the stored network
    /// keeps its key, any other is joined as open.
    func join(ssid: String, passphrase: String, security: WiFiSecurity = .auto) {
        let ssidBytes = Array(ssid.utf8)
        var key = security == .open ? [] : Array(passphrase.utf8)
        let validation = Self.validate(ssid: ssidBytes, key: key, security: security)
        run(.joining(.sendingNetwork)) { [self] in
            defer { Self.wipe(&key) }
            if let validation { throw validation }
            try ensureRadio()
            // The device keeps its stored key when none is sent, and `.auto` would
            // then try the old network's key on the new one.
            var security = security
            if key.isEmpty, security == .auto,
               RadioReplies.ssidBytes(try read(VC.RADIO.WIFI_SSID, RadioReplies.ssidLength)) != ssidBytes {
                security = .open
            }
            try write(VC.RADIO.WIFI_SSID, data: Data(ssidBytes))
            if !key.isEmpty {
                try write(VC.RADIO.WIFI_PASSPHRASE, value: 0, data: Data(key.prefix(32)))
                if key.count > 32 {
                    try write(VC.RADIO.WIFI_PASSPHRASE, value: 1, data: Data(key[32...]))
                }
            }
            Self.wipe(&key)
            try write(VC.RADIO.WIFI_COMMIT, data: Data([security.rawValue]))
            post(.joining(.saving))
            // Read at once: the reply reuses the control buffer the passphrase
            // went through, and its join count tells the new join from the old.
            let baseline = try readWiFiStatus()
            do {
                try waitForWrite()
                post(.joining(.connecting))
                try waitForJoin(after: baseline)
                post(.joining(.waitingForAddress))
                try waitForAddress()
            } catch {
                // The device has stored the network all the same.
                if let snap = try? readSnapshot() { publish(snap) }
                throw error
            }
            publish(try readSnapshot())
            return .joined
        }
    }

    /// Provision a fresh token and switch UDP control on.  Port 0 is the
    /// firmware default.  Asks first when the device holds a token this Mac lacks.
    func enableControl(port: UInt16 = 0) {
        pendingPort = port
        pendingBluetooth = false
        run(.enablingControl) { [self] in try provision(port: port, allowReplace: false) }
    }

    /// After `.needsTokenReplaceConfirmation`: overwrite the other holder's token.
    func confirmReplaceToken() {
        guard state == .needsTokenReplaceConfirmation else { return }
        if pendingBluetooth {
            run(.enablingBluetooth) { [self] in try enableBluetooth(allowReplace: true) }
            return
        }
        let port = pendingPort
        run(.enablingControl) { [self] in try provision(port: port, allowReplace: true) }
    }

    /// Switch BLE control on (bit 0x02), keeping the other bits and the port.
    /// Token and open mode are Wi-Fi's: a token is made only when open mode is
    /// off and this Mac has none, and asks first if another Mac set one.
    func enableBluetoothControl() {
        pendingBluetooth = true
        run(.enablingBluetooth) { [self] in try enableBluetooth(allowReplace: false) }
    }

    /// Switch BLE control off.  The device drops a connected central at once.
    func disableBluetoothControl() {
        run(.disablingBluetooth) { [self] in
            try ensureRadio()
            let ctrl = try readCtrlConfig()
            try writeRetryingBusy(VC.RADIO.CTRL_CONFIG,
                                  data: RadioReplies.ctrlConfigPayload(bits: ctrl.bits & ~RadioReplies.bleBit,
                                                                       port: ctrl.storedPort))
            try waitForWrite()
            let snap = try readSnapshot()
            noteBluetooth(snap)
            return .ready(snap)
        }
    }

    /// After `.needsTokenReplaceConfirmation`: leave the device as it is.
    func declineReplaceToken() {
        guard state == .needsTokenReplaceConfirmation else { return }
        state = .failed(.tokenUnknownHere)
    }

    /// A new token on the stored port; any other holder loses access.  With only
    /// Bluetooth control on, Wi-Fi control stays off.
    func regenerateToken() {
        run(.enablingControl) { [self] in
            let ctrl = try readCtrlConfig()
            if ctrl.bleStored, ctrl.bits & RadioReplies.udpBit == 0 {
                try provisionTokenOnly(serial: try readSnapshot().serial)
                let snap = try readSnapshot()
                noteBluetooth(snap)   // the Bluetooth link may have been waiting for a token
                return .ready(snap)
            }
            return try provision(port: ctrl.storedPort, allowReplace: true)
        }
    }

    /// Switch UDP control off, keeping the stored port.  The token stays on
    /// the device and in the keychain, so switching back on needs no new one.
    /// Open mode is kept as stored, so switching back on restores the same access.
    func disableControl() {
        run(.disablingControl) { [self] in
            try ensureRadio()
            let ctrl = try readCtrlConfig()
            let bits = ctrl.bits & ~RadioReplies.udpBit
            try writeRetryingBusy(VC.RADIO.CTRL_CONFIG,
                                  data: RadioReplies.ctrlConfigPayload(bits: bits, port: ctrl.storedPort))
            try waitForWrite()
            let snap = try readSnapshot()
            return .ready(snap)
        }
    }

    /// Open mode on or off; the other enable bits and the port are kept.  On
    /// lets any client on the network control the device with no token, so the
    /// page confirms before calling this with `true`.  The device drops its
    /// current network controller when the bit changes.
    func setOpenMode(_ on: Bool) {
        run(.changingOpenMode) { [self] in
            try ensureRadio()
            let ctrl = try readCtrlConfig()
            let bits = on ? ctrl.bits | RadioReplies.openBit : ctrl.bits & ~RadioReplies.openBit
            try writeRetryingBusy(VC.RADIO.CTRL_CONFIG,
                                  data: RadioReplies.ctrlConfigPayload(bits: bits, port: ctrl.storedPort))
            try waitForWrite()
            return .ready(try readSnapshot())
        }
    }

    /// Forget the stored network (WIFI_FORGET scope 0), keeping other radio settings.
    func forgetNetwork() {
        run(.forgettingNetwork) { [self] in
            try ensureRadio()
            try write(VC.RADIO.WIFI_FORGET, data: Data([0]))
            try waitForWrite()
            let snap = try readSnapshot()
            return .ready(snap)
        }
    }

    /// Ask for a reset.  Nothing reaches the device until `confirmReset()`.
    func requestReset(_ reset: WirelessReset) {
        guard !isWorking, pendingReset == nil else { return }
        guard isLocalUSB() else { lastReset = reset; state = .failed(.notOverUSB); return }
        pendingReset = reset
    }

    func cancelReset() {
        pendingReset = nil
    }

    func confirmReset() {
        guard let reset = pendingReset else { return }
        pendingReset = nil
        switch reset {
        case .bluetoothPairings:
            run(.forgettingPairings) { [self] in
                try ensureRadio()
                try writeRetryingBusy(VC.RADIO.WIFI_FORGET, data: Data([reset.scope]))
                try waitForWrite(deadlineError: .stillSaving)
                return .ready(try readSnapshot())
            }
        case .everything:
            run(.resettingWireless) { [self] in
                try ensureRadio()
                guard let serial = RadioReplies.serial(try read(VC.SYS.SERIAL, RadioReplies.serialLength)) else {
                    throw WiFiAdoptionError.deviceRefused(.error)
                }
                try writeRetryingBusy(VC.RADIO.WIFI_FORGET, data: Data([reset.scope]))
                // Accepted means queued: the device drops its token when the write lands,
                // so the keychain copy and record go now, whatever the wait below says.
                tokens.removeToken(forSerial: serial)
                records.remove(serial: serial)
                // The reset also erases the BLE address, so the remembered peripheral is stale.
                if bleRecords.record(forSerial: serial) != nil {
                    bleRecords.remove(serial: serial)
                    DispatchQueue.main.async { NotificationCenter.default.post(name: .bleDeviceRecordsChanged, object: nil) }
                }
                try waitForWrite(deadlineError: .stillSaving)
                return .ready(try readSnapshot())
            }
        }
    }

    // MARK: Runner

    private func run(_ initial: WiFiAdoptionState, needsUSB: Bool = true,
                     _ body: @escaping () throws -> WiFiAdoptionState) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.run(initial, needsUSB: needsUSB, body) }
            return
        }
        guard !isWorking else { return }
        lastReset = initial == .forgettingPairings ? .bluetoothPairings : initial == .resettingWireless ? .everything : nil
        guard !needsUSB || isLocalUSB() else { state = .failed(.notOverUSB); return }
        isWorking = true
        state = initial
        queue.async { [self] in
            let final: WiFiAdoptionState
            do {
                final = try body()
            } catch let error as WiFiAdoptionError {
                final = .failed(error)
            } catch {
                final = .failed(.timedOut)
            }
            DispatchQueue.main.async {
                if case .ready(let snap) = final { self.snapshot = snap }
                self.state = final
                self.isWorking = false
            }
        }
    }

    private func post(_ s: WiFiAdoptionState) {
        DispatchQueue.main.async { self.state = s }
    }

    private func publish(_ snap: RadioSnapshot) {
        DispatchQueue.main.async { self.snapshot = snap }
    }

    // MARK: Steps (work queue)

    private func enableBluetooth(allowReplace: Bool) throws -> WiFiAdoptionState {
        let snap = try readSnapshot()
        publish(snap)
        guard snap.bleSupported else { throw WiFiAdoptionError.bluetoothUnsupported }
        if !snap.openMode, snap.tokenState != .setOnThisMac {
            if snap.tokenState == .setByAnotherMac && !allowReplace { return .needsTokenReplaceConfirmation }
            try provisionTokenOnly(serial: snap.serial)
        }
        let ctrl = try readCtrlConfig()
        try writeRetryingBusy(VC.RADIO.CTRL_CONFIG,
                              data: RadioReplies.ctrlConfigPayload(bits: ctrl.bits | RadioReplies.bleBit,
                                                                   port: ctrl.storedPort))
        try waitForWrite()
        _ = try poll(timeout: timing.liveTimeout, interval: timing.livePoll) { () -> Bool? in
            try readCtrlConfig().bleLive ? true : nil
        }
        let after = try readSnapshot()
        noteBluetooth(after)
        return .ready(after)
    }

    /// A fresh token, without touching the enable bits.  Keychain first: a token
    /// on the device that no keychain holds locks everyone out.
    private func provisionTokenOnly(serial: String) throws {
        let saved = tokens.saveState(forSerial: serial)
        let token = tokens.makeToken()
        guard tokens.store(token, forSerial: serial) else { throw WiFiAdoptionError.keychainUnavailable }
        do {
            try writeRetryingBusy(VC.RADIO.CTRL_TOKEN, data: token)
        } catch {
            tokens.restore(saved)
            throw error
        }
        // The device has accepted it, so the links must follow even if the wait fails.
        defer {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .wifiTokenChanged, object: serial) }
        }
        try waitForWrite()
    }

    /// Remember whether BLE control is on, the reason Console starts Bluetooth at all.
    /// A unit never seen with it on gets no record.
    private func noteBluetooth(_ snap: RadioSnapshot) {
        guard snap.bleSupported, snap.bleEnabled || bleRecords.record(forSerial: snap.serial) != nil else { return }
        bleRecords.update(serial: snap.serial) {
            $0.controlOn = snap.bleEnabled
            $0.openMode = snap.openMode
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .bleDeviceRecordsChanged, object: nil) }
    }

    private func provision(port: UInt16, allowReplace: Bool) throws -> WiFiAdoptionState {
        guard port == 0 || port >= 1024 else { throw WiFiAdoptionError.invalidPort }
        let snap = try readSnapshot()
        publish(snap)
        if snap.tokenState == .setByAnotherMac && !allowReplace {
            return .needsTokenReplaceConfirmation
        }
        try provisionTokenOnly(serial: snap.serial)
        // Bluetooth and open mode bits are kept: a new token does not change who may connect.
        let before = try readCtrlConfig()
        try writeRetryingBusy(VC.RADIO.CTRL_CONFIG,
                              data: RadioReplies.ctrlConfigPayload(bits: before.bits | RadioReplies.udpBit, port: port))
        try waitForWrite()
        let ctrl = try poll(timeout: timing.liveTimeout, interval: timing.livePoll) { () -> RadioReplies.CtrlConfig? in
            let c = try readCtrlConfig()
            return c.tokenProvisioned && c.udpLive ? c : nil
        }
        let existing = records.record(forSerial: snap.serial)
        records.save(WiFiDeviceRecord(serial: snap.serial, mac: snap.mac,
                                      port: ctrl.portInUse != 0 ? ctrl.portInUse : WiFiTuning.defaultPort,
                                      lastHost: snap.ipAddress ?? existing?.lastHost,
                                      adoptedAt: existing?.adoptedAt ?? Date()))
        publish(try readSnapshot())
        return .controlOn
    }

    private func waitForJoin(after baseline: RadioReplies.WiFiStatus) throws {
        var firstAttempt = baseline.attempts
        if try commitChangedNothing(since: baseline) {
            if baseline.state == .joined { return }
            try restartJoin()
            firstAttempt = 0
        }
        let deadline = Date().addingTimeInterval(timing.joinTimeout)
        while true {
            let w = try readWiFiStatus()
            // A new join counts its attempts from zero.
            if w.attempts < firstAttempt { firstAttempt = 0 }
            if w.state == .joined && w.joins != baseline.joins { return }
            if w.state == .failed { throw Self.failure(for: w.reason) }
            if w.reason == .notFound,
               w.attempts - firstAttempt >= UInt16(clamping: timing.notFoundAttempts) {
                throw WiFiAdoptionError.networkNotFound
            }
            if Date() >= deadline {
                switch w.reason {
                case .authFailed, .handshake: throw WiFiAdoptionError.wrongPassphrase
                case .notFound: throw WiFiAdoptionError.networkNotFound
                default: throw WiFiAdoptionError.timedOut
                }
            }
            Thread.sleep(forTimeInterval: timing.joinPoll)
        }
    }

    /// The firmware starts a new join only when the stored settings changed, so the
    /// same network and key leave JOINED or FAILED as it was.  Read a few times:
    /// the write shows as finished just before a new join starts.
    private func commitChangedNothing(since baseline: RadioReplies.WiFiStatus) throws -> Bool {
        guard baseline.state == .joined || baseline.state == .failed else { return false }
        for i in 0..<3 {
            if i > 0 { Thread.sleep(forTimeInterval: timing.joinPoll) }
            let w = try readWiFiStatus()
            guard w.state == baseline.state, w.joins == baseline.joins, w.attempts == baseline.attempts else { return false }
        }
        return true
    }

    /// Wi-Fi off and on again, which makes the firmware leave FAILED and try the stored network.
    private func restartJoin() throws {
        try writeRetryingBusy(VC.RADIO.WIFI_ENABLE, data: RadioReplies.wifiEnablePayload(false))
        // Both writes queued at once would merge into no change.  Whatever the wait says, Wi-Fi goes back on.
        let off = Result { try waitForWrite() }
        try writeRetryingBusy(VC.RADIO.WIFI_ENABLE, data: RadioReplies.wifiEnablePayload(true))
        try off.get()
        try waitForWrite()
    }

    private func waitForAddress() throws {
        do {
            _ = try poll(timeout: timing.addressTimeout, interval: timing.addressPoll) { () -> String? in
                RadioReplies.ipAddress(fromNetStatus: try read(VC.RADIO.NET_STATUS, RadioReplies.netStatusLength))
            }
        } catch WiFiAdoptionError.timedOut {
            throw WiFiAdoptionError.noAddress
        }
    }

    /// Until no radio settings write is queued.  A failed read is retried,
    /// as the firmware tools do: the flash write can stall a transfer.  A gone device is not.
    private func waitForWrite(deadlineError: WiFiAdoptionError = .timedOut) throws {
        let deadline = Date().addingTimeInterval(timing.writeTimeout)
        while Date() < deadline {
            switch transport.get(VC.RADIO.WIFI_STATUS, length: RadioReplies.wifiStatusLength) {
            case .success(let d):
                if let w = RadioReplies.wifiStatus(d), !w.writePending { return }
            case .failure(.noDevice):
                throw WiFiAdoptionError.disconnected
            case .failure:
                break
            }
            Thread.sleep(forTimeInterval: timing.writePoll)
        }
        throw deadlineError
    }

    private func poll<T>(timeout: TimeInterval, interval: TimeInterval, _ check: () throws -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let v = try check() { return v }
            if Date() >= deadline { throw WiFiAdoptionError.timedOut }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    private func readSnapshot() throws -> RadioSnapshot {
        try ensureRadio()
        guard let mac = RadioReplies.mac(fromStatus: try read(VC.RADIO.STATUS, RadioReplies.statusLength)),
              let serial = RadioReplies.serial(try read(VC.SYS.SERIAL, RadioReplies.serialLength)) else {
            throw WiFiAdoptionError.deviceRefused(.error)
        }
        let wifi = try readWiFiStatus()
        let ssid = RadioReplies.ssid(try read(VC.RADIO.WIFI_SSID, RadioReplies.ssidLength))
        let ip = RadioReplies.ipAddress(fromNetStatus: try read(VC.RADIO.NET_STATUS, RadioReplies.netStatusLength))
        let ctrl = try readCtrlConfig()
        let tokenState: WiFiTokenState = !ctrl.tokenProvisioned ? .notSet
            : tokens.hasToken(forSerial: serial) ? .setOnThisMac : .setByAnotherMac
        let joined = wifi.state == .joined
        // Capability, not version: the command list, else whether the GET answers.
        let bleSupported = transport.implements(VC.RADIO.BLE_STATUS, set: false)
            ?? ((try? read(VC.RADIO.BLE_STATUS, 52)) != nil)
        var snap = RadioSnapshot(serial: serial, mac: mac, wifiState: wifi.state, wifiReason: wifi.reason,
                             wifiEnabled: wifi.enabled, ssid: ssid,
                             rssi: joined ? Int(wifi.rssi) : nil, channel: joined ? Int(wifi.channel) : nil,
                             ipAddress: ip, controlEnabled: ctrl.bits & 0x01 != 0, controlLive: ctrl.udpLive,
                             tokenState: tokenState, port: ctrl.portInUse, storedPort: ctrl.storedPort,
                             openMode: ctrl.openStored, openModeLive: ctrl.openLive)
        snap.bleSupported = bleSupported
        snap.bleEnabled = ctrl.bleStored
        snap.bleLive = ctrl.bleLive
        // Optional: a refusal or short reply only hides the country line.
        snap.country = (try? read(VC.RADIO.WIFI_COUNTRY, RadioReplies.wifiCountryLength)).flatMap(RadioReplies.wifiCountry)
        return snap
    }

    /// The spec has the stored MAC refreshed on every USB attach.
    private func refreshRecord(_ snap: RadioSnapshot) {
        guard let r = records.record(forSerial: snap.serial), r.mac != snap.mac else { return }
        records.update(serial: snap.serial) { $0.mac = snap.mac }
    }

    private func ensureRadio() throws {
        if transport.implements(VC.RADIO.STATUS, set: false) == false { throw WiFiAdoptionError.radioAbsent }
    }

    private func readWiFiStatus() throws -> RadioReplies.WiFiStatus {
        guard let w = RadioReplies.wifiStatus(try read(VC.RADIO.WIFI_STATUS, RadioReplies.wifiStatusLength)) else {
            throw WiFiAdoptionError.deviceRefused(.vcLength)
        }
        return w
    }

    private func readCtrlConfig() throws -> RadioReplies.CtrlConfig {
        guard let c = RadioReplies.ctrlConfig(try read(VC.RADIO.CTRL_CONFIG, RadioReplies.ctrlConfigLength)) else {
            throw WiFiAdoptionError.deviceRefused(.vcLength)
        }
        return c
    }

    private func read(_ command: VendorCommand, _ length: UInt16) throws -> Data {
        switch transport.get(command, length: length) {
        case .success(let d):
            guard d.count >= Int(length) else { throw WiFiAdoptionError.deviceRefused(.vcLength) }
            return d
        case .failure(let status):
            throw Self.error(for: status)
        }
    }

    private func write(_ command: VendorCommand, value: UInt16 = 0, data: Data) throws {
        let status = transport.setAndWait(command, value: value, data: data, timeout: timing.setTimeout)
        guard status == .ok else { throw Self.error(for: status) }
    }

    private func writeRetryingBusy(_ command: VendorCommand, data: Data) throws {
        var status = LinkStatus.vcBusy
        for attempt in 0..<max(1, timing.busyAttempts) {
            if attempt > 0 { Thread.sleep(forTimeInterval: timing.busyInterval) }
            status = transport.setAndWait(command, data: data, timeout: timing.setTimeout)
            guard status == .vcBusy || status == .busy else { break }
        }
        guard status == .ok else { throw Self.error(for: status) }
    }

    // MARK: Helpers

    private static func error(for status: LinkStatus) -> WiFiAdoptionError {
        switch status {
        case .vcUnknown: return .radioAbsent
        case .timeout: return .timedOut
        case .noDevice: return .disconnected
        default: return .deviceRefused(status)
        }
    }

    private static func failure(for reason: WiFiJoinReason) -> WiFiAdoptionError {
        switch reason {
        case .authFailed, .handshake: return .wrongPassphrase
        case .notFound: return .networkNotFound
        default: return .joinFailed(reason)
        }
    }

    private static func validate(ssid: [UInt8], key: [UInt8], security: WiFiSecurity) -> WiFiAdoptionError? {
        guard (1...32).contains(ssid.count) else { return .invalidSSID }
        if key.isEmpty {
            if security != .auto && security != .open { return .invalidPassphrase }
        } else if !(8...63).contains(key.count) {
            let hex = key.count == 64 && key.allSatisfy { isxdigit(Int32($0)) != 0 }
            if !hex { return .invalidPassphrase }
        }
        return nil
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
        bytes.removeAll()
    }
}

extension Notification.Name {
    /// BLEDeviceRecords changed: a unit's BLE control was read or switched.
    static let bleDeviceRecordsChanged = Notification.Name("DSPiBLEDeviceRecordsChanged")
    /// A device took a new control token; `object` is its serial.  Posted on main.
    static let wifiTokenChanged = Notification.Name("DSPiWiFiTokenChanged")
}
