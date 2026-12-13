//
//  WiFiDeviceLink.swift
//  DSPi Console
//
//  One adopted device over its UDP control port, as the hub's HubDevice:
//  Link requests become datagrams, STORE.ALL_PARAMS moves in 512-byte chunks,
//  wired-only commands are refused locally.  Rules: DSPi-Link spec 9.1.2.
//  The same class drives a device over BLE, which carries the same datagrams
//  (firmware ble_control_spec.md); `info.link` then reads `.ble`.
//

import Foundation
import Combine

/// Why reading a Wi-Fi device's identity failed.
enum WiFiIdentifyError: Error, Equatable {
    /// A read was not answered OK.
    case noAnswer(LinkStatus)
    /// SYS.PROTOCOL_INFO did not start "DSPi".
    case notDSPi
    /// A vendor protocol major this Console does not drive.
    case unsupportedProtocol(major: UInt8)
    /// The board at this address is not the one the token was issued for.
    case serialMismatch
    case badPlatformReply
}

final class WiFiDeviceLink: WiFiDevicePath {
    let serial: String
    let engine: UDPControlLink
    /// `.wifi`, or `.ble` when a BLE carrier moves the datagrams.
    let linkKind: LinkDeviceLink
    var tuning: UDPControlTuning { engine.tuning }
    /// Push subscription and the cache that answers covered display polls.
    private(set) lazy var telemetry = WiFiTelemetry(engine: engine, tuning: engine.tuning) { [weak self] in
        self?.generation ?? 0
    }

    private let lock = NSLock()
    private var cachedInfo: HubDeviceInfo
    private var identified = false
    private var generationValue: UInt64 = 0
    private var stopped = false
    private var started = false
    private var wants = false
    private var keepaliveOutstanding = false
    private var keepaliveTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "dspi.wifi.keepalive")
    private var notificationHandler: ((LinkNotification) -> Void)?
    /// The last over-the-air answer per display poll, for `tuning.pollFloor`.
    private var lastPolls: [WiFiTelemetry.Key: (at: Date, reply: UDPControlReply)] = [:]

    convenience init(serial: String, host: String, port: UInt16 = WiFiTuning.defaultPort, token: Data,
                     identity: WiFiClientIdentity? = nil, tuning: UDPControlTuning = UDPControlTuning()) {
        self.init(serial: serial,
                  engine: UDPControlLink(host: host, port: port, token: token, identity: identity, tuning: tuning),
                  link: .wifi)
    }

    init(serial: String, engine: UDPControlLink, link: LinkDeviceLink) {
        self.serial = serial
        self.engine = engine
        self.linkKind = link
        self.cachedInfo = HubDeviceInfo(serial: serial, platform: 0, firmware: "", outputs: 0,
                                        inputs: nil, wireVersion: nil, link: link)
        engine.onNotification = { [weak self] packet in
            guard let self else { return }
            let handler: ((LinkNotification) -> Void)? = self.locked { self.wants ? self.notificationHandler : nil }
            handler?(LinkNotification(packet: packet, origin: 0, receivedAt: Date()))
        }
        // Built here, before any queue can reach it: a lazy var is not thread safe.
        let telemetry = self.telemetry
        engine.onTelemetry = { [weak telemetry] in telemetry?.receive($0) }
        engine.onClaim = { [weak telemetry] in telemetry?.claimed() }
    }

    deinit {
        keepaliveTimer?.cancel()
        engine.stop()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    // MARK: HubDevice

    var info: HubDeviceInfo { locked { cachedInfo } }
    var isIdentified: Bool { locked { identified } }
    var generation: UInt64 { locked { generationValue } }
    var isConnected: Bool {
        guard isIdentified else { return false }
        return liveness == .online || liveness == .degraded
    }

    var liveness: WiFiLiveness { engine.liveness }
    var livenessPublisher: AnyPublisher<WiFiLiveness, Never> { engine.livenessPublisher }
    var accessProblem: WiFiAccessProblem? { engine.accessProblem }
    var accessProblemPublisher: AnyPublisher<WiFiAccessProblem?, Never> { engine.accessProblemPublisher }

    var onNotification: ((LinkNotification) -> Void)? {
        get { locked { notificationHandler } }
        set { locked { notificationHandler = newValue } }
    }

    var wantsNotifications: Bool {
        get { locked { wants } }
        set {
            let changed: Bool = locked {
                defer { wants = newValue }
                return wants != newValue
            }
            guard changed else { return }
            if newValue {
                guard ensureEngine() else { return }
                sendHello()
            }
            updateKeepalive()
        }
    }

    // MARK: Lifecycle

    func start() {
        locked { stopped = false; started = true }
        ensureEngine()
        updateKeepalive()
    }

    func stop() { release(wait: 0) }

    func release(wait: TimeInterval) {
        locked { stopped = true; started = false; keepaliveOutstanding = false }
        updateKeepalive()
        telemetry.reset()
        engine.stop(releaseWait: wait)
    }

    func takeControl() { engine.takeControl() }
    func prepareToConnect() { engine.prepareToConnect() }

    /// Take a new token after re-adoption; clears a token refusal.
    func reset(token: Data) {
        locked { identified = false; generationValue &+= 1 }
        telemetry.reset()
        engine.reset(token: token)
    }

    /// Opens the engine unless stopped; each fresh start is a new generation.
    @discardableResult
    private func ensureEngine() -> Bool {
        guard !locked({ stopped }) else { return false }
        if engine.start() { locked { generationValue &+= 1 } }
        return true
    }

    private func updateKeepalive() {
        let active = locked { !stopped && (started || wants) }
        timerQueue.sync {
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
            guard active else { return }
            let t = DispatchSource.makeTimerSource(queue: timerQueue)
            let interval = tuning.helloInterval
            t.schedule(deadline: .now() + interval, repeating: interval)
            t.setEventHandler { [weak self] in self?.keepaliveTick() }
            keepaliveTimer = t
            t.resume()
        }
    }

    /// HELLO doubles as the keepalive while notifications are wanted; otherwise
    /// a cheap GET.  Either goes out only after a quiet interval: any answered
    /// request keeps the device's holder and notification peer.
    private func keepaliveTick() {
        if let age = engine.timeSinceLastReply, age < tuning.helloInterval { return }
        if wantsNotifications {
            sendHello()
            return
        }
        let go: Bool = locked {
            guard !keepaliveOutstanding else { return false }
            keepaliveOutstanding = true
            return true
        }
        guard go else { return }
        let probe = VC.SYS.PROTOCOL_INFO
        engine.send(.get, bRequest: probe.number, wIndex: WiFiWire.wireIndex(probe.usbIndex),
                    wLength: ProtocolProbe.replyLength) { [weak self] _ in
            self?.locked { self?.keepaliveOutstanding = false }
        }
    }

    private func sendHello() {
        engine.send(.hello) { _ in }
    }

    func probe(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let once = OnceBox()
        guard ensureEngine() else { completion(false); return }
        let cmd = VC.SYS.PROTOCOL_INFO
        engine.send(.get, bRequest: cmd.number, wIndex: WiFiWire.wireIndex(cmd.usbIndex),
                    wLength: ProtocolProbe.replyLength) { result in
            if case .success(let r) = result, WiFiWire.AccessStatus(rawValue: r.status) == nil {
                if once.claim() { completion(true) }
            } else if once.claim() {
                completion(false)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if once.claim() { completion(false) }
        }
    }

    // MARK: Execute

    /// A display poll: answered from the latest telemetry push when one covers
    /// it, else one datagram on the disposable lane, TIMEOUT when the reply is
    /// late or lost.  Anything that is not a plain GET runs reliably.
    func executePoll(_ request: LinkCmdRequest) -> LinkCmdResponse {
        let command = VendorCommand((request.wIndex & 0xFF00) | UInt16(request.bRequest))
        guard request.direction == .get, !WiFiWire.isRefusedOverWiFi(command, isSet: false),
              command != VC.STORE.ALL_PARAMS, command != VC.STORE.ALL_PARAMS_CHUNK else { return execute(request) }
        if !locked({ stopped }),
           let pushed = telemetry.serve(command, value: request.wValue, length: request.wLength) {
            return LinkCmdResponse(tag: request.tag, status: .ok, payload: pushed)
        }
        let key = WiFiTelemetry.Key(command: command, value: request.wValue)
        if tuning.pollFloor > 0, let last = locked({ lastPolls[key] }),
           Date().timeIntervalSince(last.at) < tuning.pollFloor {
            return answer(request, .success(last.reply))
        }
        let result = roundTrip(.get, bRequest: request.bRequest, wValue: request.wValue,
                               wIndex: request.wIndex, wLength: request.wLength,
                               payload: Data(), delivery: .disposable)
        if tuning.pollFloor > 0, case .success(let reply) = result, reply.status == 0 {
            locked { lastPolls[key] = (Date(), reply) }
        }
        return answer(request, result)
    }

    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
        let command = VendorCommand((request.wIndex & 0xFF00) | UInt16(request.bRequest))
        let isSet = request.direction == .set
        if WiFiWire.isRefusedOverWiFi(command, isSet: isSet) {
            return LinkCmdResponse(tag: request.tag, status: .vcBlocked)
        }
        if command == VC.STORE.ALL_PARAMS || command == VC.STORE.ALL_PARAMS_CHUNK {
            let restartable = command == VC.STORE.ALL_PARAMS
            let base = restartable ? 0 : Int(request.wValue)
            let result = isSet
                ? bulkSet(base: base, data: request.payload)
                : bulkGet(base: base, length: Int(request.wLength), restartable: restartable)
            switch result {
            case .success(let data): return LinkCmdResponse(tag: request.tag, status: .ok, payload: isSet ? Data() : data)
            case .failure(let status): return LinkCmdResponse(tag: request.tag, status: status)
            }
        }
        return answer(request, roundTrip(isSet ? .set : .get, bRequest: request.bRequest, wValue: request.wValue,
                                         wIndex: request.wIndex, wLength: request.wLength,
                                         payload: isSet ? request.payload : Data()))
    }

    private func answer(_ request: LinkCmdRequest, _ r: Result<UDPControlReply, LinkStatus>) -> LinkCmdResponse {
        let isSet = request.direction == .set
        switch r {
        case .success(let reply):
            let status = WiFiWire.linkStatus(reply.status)
            let raw: UInt8? = WiFiWire.AccessStatus(rawValue: reply.status) == nil ? reply.status : nil
            return LinkCmdResponse(tag: request.tag, status: status,
                                   payload: status == .ok && !isSet ? reply.payload : Data(), rawStatus: raw)
        case .failure(let status):
            return LinkCmdResponse(tag: request.tag, status: status)
        }
    }

    /// One request, blocking the caller until the engine answers.
    private func roundTrip(_ type: WiFiWire.PacketType, bRequest: UInt8, wValue: UInt16, wIndex: UInt16,
                           wLength: UInt16, payload: Data,
                           delivery: UDPDelivery = .reliable) -> Result<UDPControlReply, LinkStatus> {
        guard ensureEngine() else { return .failure(.noDevice) }
        let sem = DispatchSemaphore(value: 0)
        var out: Result<UDPControlReply, LinkStatus> = .failure(.timeout)
        engine.send(type, bRequest: bRequest, wValue: wValue, wIndex: WiFiWire.wireIndex(wIndex),
                    wLength: wLength, payload: payload, delivery: delivery) { result in
            out = result
            sem.signal()
        }
        // The engine always answers; this bound only guards against a wedged queue.
        let bound = tuning.reliableBudget + 5
        guard sem.wait(timeout: .now() + bound) == .success else { return .failure(.timeout) }
        return out
    }

    /// One chunk, retried while the device answers busy.
    private func chunk(_ type: WiFiWire.PacketType, offset: Int, length: Int, payload: Data) -> Result<UDPControlReply, LinkStatus> {
        let cmd = VC.STORE.ALL_PARAMS_CHUNK
        let deadline = Date().addingTimeInterval(tuning.busyRetryWindow)
        while true {
            let r = roundTrip(type, bRequest: cmd.number, wValue: UInt16(truncatingIfNeeded: offset),
                              wIndex: cmd.usbIndex, wLength: UInt16(length), payload: payload)
            if case .success(let reply) = r, [0x01, 0x04, LinkStatus.vcBusy.rawValue].contains(reply.status),
               Date() < deadline {
                Thread.sleep(forTimeInterval: tuning.busyRetryDelay)
                continue
            }
            return r
        }
    }

    /// A lost reply to the final chunk leaves the device's session closed, so
    /// its resend answers VC_ERR_STATE: the read starts over from offset 0.
    private func bulkGet(base: Int, length: Int, restartable: Bool) -> Result<Data, LinkStatus> {
        var restarts = 0
        restart: while true {
            var out = Data()
            while out.count < length {
                let want = min(tuning.chunkSize, length - out.count)
                switch chunk(.get, offset: base + out.count, length: want, payload: Data()) {
                case .failure(let status):
                    return .failure(status)
                case .success(let reply):
                    // Over BLE a 1 s resend can outlive the device's 500 ms chunk session too.
                    if reply.status == LinkStatus.vcState.rawValue, reply.sends > 1 || linkKind == .ble,
                       restartable, restarts < 2 {
                        restarts += 1
                        continue restart
                    }
                    guard reply.status == 0 else { return .failure(WiFiWire.linkStatus(reply.status)) }
                    out.append(reply.payload.prefix(want))
                    if reply.payload.count < want { return .success(out) }
                }
            }
            return .success(out)
        }
    }

    /// A whole-block write over BLE restarts from offset 0 when the device
    /// ended a stale chunk session (VC_ERR_STATE), as the BLE spec 13.2 asks.
    private func bulkSet(base: Int, data: Data) -> Result<Data, LinkStatus> {
        var offset = 0
        var restarts = 0
        while offset < data.count {
            let n = min(tuning.chunkSize, data.count - offset)
            let part = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + n))
            switch chunk(.set, offset: base + offset, length: n, payload: part) {
            case .failure(let status):
                return .failure(status)
            case .success(let reply):
                if reply.status == LinkStatus.vcState.rawValue, linkKind == .ble, base == 0, restarts < 2 {
                    restarts += 1
                    offset = 0
                    continue
                }
                guard reply.status == 0 else { return .failure(WiFiWire.linkStatus(reply.status)) }
            }
            offset += n
        }
        return .success(Data())
    }

    // MARK: Identity

    /// Read and check the board's identity, blocking; call off the main thread.
    /// The serial must equal `expectedSerial` exactly (default: `serial`).
    func readIdentity(expectedSerial: String? = nil) -> Result<HubDeviceInfo, WiFiIdentifyError> {
        func get(_ cmd: VendorCommand, _ length: Int) -> Result<Data, WiFiIdentifyError> {
            let r = execute(LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: cmd.number,
                                           wIndex: cmd.usbIndex, wLength: UInt16(length)))
            return r.status == .ok ? .success(r.payload) : .failure(.noAnswer(r.status))
        }
        let proto: Data
        switch get(VC.SYS.PROTOCOL_INFO, Int(ProtocolProbe.replyLength)) {
        case .success(let d): proto = d
        case .failure(let e): return .failure(e)
        }
        let pb = [UInt8](proto)
        guard pb.count >= 6, Array(pb[0..<4]) == ProtocolProbe.magic else { return .failure(.notDSPi) }
        guard pb[4] == VendorProtocolVersion.major else { return .failure(.unsupportedProtocol(major: pb[4])) }

        let serialData: Data
        switch get(VC.SYS.SERIAL, WiFiIdentityField.serialLength) {
        case .success(let d): serialData = d
        case .failure(let e): return .failure(e)
        }
        let readSerial = String(decoding: serialData.prefix(while: { $0 != 0 }), as: UTF8.self)
        guard readSerial == (expectedSerial ?? serial) else { return .failure(.serialMismatch) }

        let platform: Data
        switch get(VC.SYS.PLATFORM, 7) {
        case .success(let d): platform = d
        case .failure(let e): return .failure(e)
        }
        guard let reply = FirmwareVersion.fromPlatformReply([UInt8](platform)) else { return .failure(.badPlatformReply) }
        // A short or failed name read means firmware that stores none; one retry for a transient miss.
        var boardName: String?
        for _ in 0..<2 where boardName == nil {
            if case .success(let n) = get(VC.SYS.DEVICE_NAME, DEVICE_NAME_LEN), n.count == DEVICE_NAME_LEN {
                boardName = DSPViewModel.decodeInputSourceName(n)
            }
        }
        let v = reply.version
        let p = [UInt8](platform)
        let info = HubDeviceInfo(serial: readSerial, platform: reply.platform,
                                 firmware: "\(v.major).\(v.minor).\(v.patch)",
                                 firmwareBeta: p.count >= 7 ? Int(p[6]) : nil,
                                 outputs: Int(p[3]), inputs: nil, wireVersion: nil, link: linkKind,
                                 boardName: boardName,
                                 protocolVersion: LinkDeviceProtocol(major: Int(pb[4]), minor: Int(pb[5])))
        locked { cachedInfo = info; identified = true }
        return .success(info)
    }

    /// `readIdentity` on a background queue; `completion` runs there.
    func identify(expectedSerial: String? = nil,
                  completion: @escaping (Result<HubDeviceInfo, WiFiIdentifyError>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(self.readIdentity(expectedSerial: expectedSerial))
        }
    }
}

/// Lets exactly one of several racing callbacks through.
private final class OnceBox {
    private var done = false
    private let lock = NSLock()
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
