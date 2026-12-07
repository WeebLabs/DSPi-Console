//
//  WiFiFakeDevice.swift
//  DSPi ConsoleTests
//
//  An in-process DSPi UDP control port on 127.0.0.1 that behaves like the
//  firmware's radio/ctrl_wire.c: token check, open mode, the one SET dedupe
//  slot, one network controller (HELLO identity, take, BYE, IN_USE, lapse,
//  the control-taken notice) and a STORE.ALL_PARAMS_CHUNK session that a
//  holder change aborts.  Reference: firmware tools/radio_test/ctrl_wire_test.c.
//  Hooks drop and delay traffic so the client's resend rules can be tested;
//  `conditions` injects seeded loss, delay, jitter and spikes (and so reordering).
//

import Foundation
@testable import DSPi_Console

final class WiFiFakeDevice {
    /// One request as the fake saw it.
    struct Received {
        var request: WiFiWire.Request
        var raw: Data
        var fromPort: UInt16
        var command: VendorCommand { VendorCommand((request.wIndex & 0xFF00) | UInt16(request.bRequest)) }
    }

    let port: UInt16

    // Behaviour, settable at any time.
    var token: Data { get { locked { _token } } set { locked { _token = newValue } } }
    var controlEnabled: Bool { get { locked { _enabled } } set { locked { _enabled = newValue } } }
    /// The notification peer lapses this long after its last request (firmware: 10 s).
    var peerExpiry: TimeInterval { get { locked { _peerExpiry } } set { locked { _peerExpiry = newValue } } }
    /// Answer nothing at all, as a device that left the network.
    var silent: Bool { get { locked { _silent } } set { locked { _silent = newValue } } }
    /// Delay before each reply goes out; requests keep being received meanwhile.
    var replyDelay: TimeInterval { get { locked { _replyDelay } } set { locked { _replyDelay = newValue } } }
    var serial: String { get { locked { _serial } } set { locked { _serial = newValue } } }
    /// SYS.PLATFORM reply: RP2350, 1.1.7 final, 8 outputs.
    var platformReply: Data { get { locked { _platform } } set { locked { _platform = newValue } } }
    var deviceName: String { get { locked { _name } } set { locked { _name = newValue } } }
    /// The STORE.ALL_PARAMS image served to chunk GETs, and the size a chunk SET completes at.
    var bulkBlob: Data { get { locked { _blob } } set { locked { _blob = newValue } } }
    /// Overrides for other commands: return nil to fall through to the default (OK, zeros).
    var getHandler: ((VendorCommand, UInt16, UInt16) -> (UInt8, Data)?)? {
        get { locked { _getHandler } } set { locked { _getHandler = newValue } }
    }
    var setHandler: ((VendorCommand, UInt16, Data) -> UInt8?)? {
        get { locked { _setHandler } } set { locked { _setHandler = newValue } }
    }

    // Observations.
    var received: [Received] { locked { _received } }
    var requestCount: Int { locked { _received.count } }
    /// Requests that reached the dispatcher (a dedupe answer is not one).
    var executedSeqs: [UInt16] { locked { _executed } }
    /// A request with a new seq arrived while an earlier reply was still held back.
    var overlapViolations: Int { locked { _violations } }
    /// The last completed chunk SET image.
    var committedBulkSet: Data? { locked { _committed } }
    var hasPeer: Bool { locked { peerValid(Date()) } }

    /// Firmware after 2026-12-06: one controller at a time.  False is the
    /// firmware before it: HELLO ignores its payload, BYE is dropped unanswered.
    var holderRules: Bool { get { locked { _holderRules } } set { locked { _holderRules = newValue } } }
    /// RADIO_CTRL_OPEN: no token check while control is on.
    var openMode: Bool { get { locked { _open } } set { locked { _open = newValue } } }
    /// Lose every control-taken notice, as a dropped datagram would.
    var dropNotices: Bool { get { locked { _dropNotices } } set { locked { _dropNotices = newValue } } }
    var holderName: String? { locked { peerValid(Date()) ? _holderName : nil } }
    var holderID: Data? { locked { peerValid(Date()) ? _holderID : nil } }
    var holderPort: UInt16? { locked { peerValid(Date()) ? _peer.map { UInt16(bigEndian: $0.sin_port) } : nil } }
    var takeovers: Int { locked { _takeovers } }
    var releases: Int { locked { _releases } }
    var inUseAnswers: Int { locked { _inUse } }
    var noticesSent: Int { locked { _noticesSent } }
    /// A reboot: no holder, no sessions.
    func reboot() { locked { _peer = nil; _peerUntil = .distantPast; holderClean(); _epoch = 0; _rtaRunning = false } }

    func receptions(seq: UInt16) -> Int { locked { _received.filter { $0.request.seq == seq }.count } }
    func executions(seq: UInt16) -> Int { locked { _executed.filter { $0 == seq }.count } }

    /// A lossy, slow radio, drawn from one seeded generator per fake.  nil: a clean link.
    struct LinkConditions {
        /// Chance a request is lost on the way in, and a reply on the way out.
        var requestLoss = 0.0
        var replyLoss = 0.0
        /// Reply delay: `meanDelay` plus or minus `jitter`, uniform; a spike replaces it.
        var meanDelay: TimeInterval = 0
        var jitter: TimeInterval = 0
        var spikeChance = 0.0
        var spikeDelay: TimeInterval = 0
        var seed: UInt64 = 1
    }
    var conditions: LinkConditions? {
        get { locked { _conditions } }
        set { locked { _conditions = newValue; rng = SeededGenerator(seed: newValue?.seed ?? 1) } }
    }
    /// Per-request reply delay, ahead of `conditions` and `replyDelay`; nil falls through.
    var delayRule: ((Received) -> TimeInterval?)? {
        get { locked { _delayRule } } set { locked { _delayRule = newValue } }
    }
    /// Datagrams `conditions` threw away, each way.
    var lostRequests: Int { locked { _lostRequests } }
    var lostReplies: Int { locked { _lostReplies } }

    // Scripting.
    /// Drop the next `n` requests unread, as if lost on the way in.
    func dropNextRequests(_ n: Int) { locked { _dropRequests += n } }
    /// Run the next `count` requests matching `match`, then lose their replies.
    func dropReply(count: Int = 1, where match: @escaping (Received) -> Bool) {
        locked { _replyDrops.append(Rule(remaining: count, match: match, status: 0)) }
    }
    /// The dispatcher answers the next `count` matching GETs or SETs with `status`
    /// instead of running them; dedupe still applies, as on the device.
    func forceStatus(_ status: UInt8, count: Int = 1, where match: @escaping (Received) -> Bool) {
        locked { _forced.append(Rule(remaining: count, match: match, status: status)) }
    }

    // Telemetry push (firmware ctrl_wire.c telem_poll), off unless `telemetrySupported`.
    /// RADIO.TELEMETRY is built: listed in SYS.PAGE_COMMANDS and its SET runs.
    var telemetrySupported: Bool { get { locked { _telemSupported } } set { locked { _telemSupported = newValue } } }
    /// Stop sending pushes while staying subscribed, as a radio that went quiet.
    var telemetryPaused: Bool { get { locked { _telemPaused } } set { locked { _telemPaused = newValue } } }
    /// Section bytes one datagram may carry; firmware 568 (580 less the 12 B header).
    var telemetryMaxBody: Int { get { locked { _telemMaxBody } } set { locked { _telemMaxBody = newValue } } }
    /// Lose every part 1 of 2.
    var telemetryDropPart1: Bool { get { locked { _telemDropPart1 } } set { locked { _telemDropPart1 = newValue } } }
    /// The SET payload in effect, nil while unsubscribed.
    var telemetrySubscription: Data? { locked { _telem?.raw } }
    /// Every RADIO.TELEMETRY SET payload that ran, in order.
    var telemetrySets: [Data] { locked { _telemSets } }
    /// Push datagrams put on the wire.
    var telemetrySent: Int { locked { _telemSent } }
    /// The device's subscription epoch (GET byte 11); set it to test the u8 wrap.
    var telemetryEpoch: UInt8 { get { locked { _epoch } } set { locked { _epoch = newValue } } }
    /// The analyser runs: armed by a RTA_BANDS GET or RTA_START, idled by RTA_STOP.
    /// Pushes leave section 2 out while it is idle and never arm it.
    var analyserRunning: Bool { get { locked { _rtaRunning } } set { locked { _rtaRunning = newValue } } }
    /// GETs of `cmd` that reached the dispatcher.
    func gets(of cmd: VendorCommand, value: UInt16? = nil) -> Int {
        locked { _received.filter { $0.request.type == .get && $0.command == cmd && (value == nil || $0.request.wValue == value) }.count }
    }

    /// One crafted datagram to the holder, bypassing the schedule.
    @discardableResult
    func sendTelemetry(_ t: WiFiWire.Telemetry) -> Bool {
        let peer: sockaddr_in? = locked { peerValid(Date()) ? _peer : nil }
        guard var to = peer else { return false }
        return sendRaw(t.encode(), to: &to)
    }

    /// Device time for pushes, µs since the fake started, wrapping like time_us_32().
    var deviceTimeUs: UInt32 { UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince(started) * 1_000_000)) }

    /// The reply a GET of a telemetry command gets, which is also its section.
    func telemetryReply(_ cmd: VendorCommand, value: UInt16) -> Data? {
        locked { runGet(cmd, wValue: value, want: WiFiTuning.chunkSize).1 }
    }

    /// Send one notification packet to the registered peer.  False when there is none.
    @discardableResult
    func sendNotification(_ packet: Data) -> Bool {
        let peer: sockaddr_in? = locked { peerValid(Date()) ? _peer : nil }
        guard var to = peer else { return false }
        var d = Data([WiFiWire.sync, WiFiWire.PacketType.notify.rawValue, 0, 0,
                      UInt8(packet.count & 0xFF), UInt8(packet.count >> 8)])
        d.append(packet)
        return sendRaw(d, to: &to)
    }

    // MARK: Private state

    private struct Rule {
        var remaining: Int
        var match: (Received) -> Bool
        var status: UInt8
    }

    private let lock = NSLock()
    private let fd: Int32
    private var running = true
    private var thread: Thread?
    private let replyQueue = DispatchQueue(label: "wifi.fake.reply")

    private var _token: Data
    private var _enabled = true
    private var _peerExpiry: TimeInterval = 10
    private var _silent = false
    private var _replyDelay: TimeInterval = 0
    private var _conditions: LinkConditions?
    private var _delayRule: ((Received) -> TimeInterval?)?
    private var rng = SeededGenerator(seed: 1)
    private var _lostRequests = 0, _lostReplies = 0
    private var _serial = "0123456789ABCDEF"
    private var _platform = Data([1, 1, 0x17, 8, 1, 7, 0])
    private var _name = "Fake DSPi"
    private var _blob = Data()
    private var _getHandler: ((VendorCommand, UInt16, UInt16) -> (UInt8, Data)?)?
    private var _setHandler: ((VendorCommand, UInt16, Data) -> UInt8?)?
    private var _received: [Received] = []
    private var _executed: [UInt16] = []
    private var _violations = 0
    private var _awaiting: UInt16?
    private var _dropRequests = 0
    private var _replyDrops: [Rule] = []
    private var _forced: [Rule] = []
    private var _peer: sockaddr_in?
    private var _peerUntil = Date.distantPast
    private var ded: (port: UInt16, seq: UInt16, status: UInt8)?
    private var getSessionOpen = false
    private var getServed = 0
    private var setImage = Data()
    private var _committed: Data?
    private var _holderRules = true
    private var _open = false
    private var _dropNotices = false
    private var _holderID = Data(count: 8)
    private var _holderName = ""
    private var _takeovers = 0, _releases = 0, _inUse = 0, _noticesSent = 0
    /// Owed after a takeover: (address of the displaced holder, the new holder's name).
    private var _noticeOwed: (to: sockaddr_in, name: String)?
    private struct Telem {
        var raw: Data
        var intervalMs: UInt16, mask: UInt16, rta: UInt16, slow: UInt16, div: UInt8
        var seq: UInt16 = 0
        var slowN: UInt8 = 0
    }
    private var _telemSupported = false
    private var _telemPaused = false
    private var _telemMaxBody = 568
    private var _telemDropPart1 = false
    private var _telem: Telem?
    private var _telemSets: [Data] = []
    private var _telemSent = 0
    private var _epoch: UInt8 = 0
    private var _rtaRunning = false
    private var _tick: UInt8 = 0
    private var telemTimer: DispatchSourceTimer?
    private let telemQueue = DispatchQueue(label: "wifi.fake.telemetry")
    private let started = Date()

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    init(token: Data) throws {
        _token = token
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(sock); throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
        }
        var tv = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        fd = sock
        port = UInt16(bigEndian: addr.sin_port)
        let t = Thread { [weak self] in self?.loop() }
        thread = t
        t.start()
    }

    /// Must be called: the receive thread keeps the fake alive until then.
    func stop() {
        let wasRunning: Bool = locked { defer { running = false }; return running }
        guard wasRunning else { return }
        telemQueue.sync { telemTimer?.cancel(); telemTimer = nil }
        while thread?.isFinished == false { usleep(10_000) }
        close(fd)
    }

    deinit { stop() }

    // MARK: Loop

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while locked({ running }) {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            guard n > 0 else { continue }
            handle(Data(buf[0..<n]), from: from)
        }
    }

    private func handle(_ raw: Data, from: sockaddr_in) {
        guard let req = WiFiWire.Request.decode(raw) else { return }
        let rx = Received(request: req, raw: raw, fromPort: UInt16(bigEndian: from.sin_port))
        let reply: WiFiWire.Reply? = locked {
            if _silent { return nil }
            if _dropRequests > 0 { _dropRequests -= 1; return nil }
            if let c = _conditions, c.requestLoss > 0, rng.unit() < c.requestLoss { _lostRequests += 1; return nil }
            _received.append(rx)
            if let a = _awaiting, a != req.seq { _violations += 1 }
            return process(rx, from: from)
        }
        let notice: (to: sockaddr_in, name: String)? = locked {
            defer { _noticeOwed = nil }
            return _dropNotices ? nil : _noticeOwed
        }
        defer {
            // The firmware's next poll sends it, after this reply.
            if var n = notice {
                var d = Data([WiFiWire.sync, WiFiWire.controlTakenType, 0, 0, UInt8(WiFiWire.holderNameLength), 0])
                var name = Data(n.name.utf8.prefix(WiFiWire.holderNameLength))
                name.append(Data(count: WiFiWire.holderNameLength - name.count))
                d.append(name)
                replyQueue.asyncAfter(deadline: .now() + replyDelay + 0.01) { [weak self] in
                    if self?.sendRaw(d, to: &n.to) == true { self?.locked { self?._noticesSent += 1 } }
                }
            }
        }
        guard let r = reply else { return }
        let drop: Bool = locked { takeRule(&_replyDrops, rx) != nil }
        if drop { return }
        let (lost, delay): (Bool, TimeInterval) = locked {
            if let d = _delayRule?(rx) { return (false, d) }
            guard let c = _conditions else { return (false, _replyDelay) }
            let lost = c.replyLoss > 0 && rng.unit() < c.replyLoss
            let spike = c.spikeChance > 0 && rng.unit() < c.spikeChance
            let d = spike ? c.spikeDelay : max(0, c.meanDelay + (rng.unit() * 2 - 1) * c.jitter)
            if lost { _lostReplies += 1 }
            return (lost, d)
        }
        if lost { return }
        var to = from
        let send = { [weak self] in
            guard let self else { return }
            _ = self.sendRaw(r.encode(), to: &to)
            self.locked { if self._awaiting == r.seq { self._awaiting = nil } }
        }
        if delay > 0 {
            locked { if _conditions == nil && _delayRule == nil { _awaiting = req.seq } }
            replyQueue.asyncAfter(deadline: .now() + delay, execute: send)
        } else {
            send()
        }
    }

    private func takeRule(_ rules: inout [Rule], _ rx: Received) -> Rule? {
        guard let i = rules.firstIndex(where: { $0.remaining > 0 && $0.match(rx) }) else { return nil }
        rules[i].remaining -= 1
        let r = rules[i]
        if rules[i].remaining == 0 { rules.remove(at: i) }
        return r
    }

    private func peerValid(_ now: Date) -> Bool { _peer != nil && now < _peerUntil }

    private func samePeer(_ a: sockaddr_in) -> Bool {
        guard let p = _peer else { return false }
        return p.sin_addr.s_addr == a.sin_addr.s_addr && p.sin_port == a.sin_port
    }

    /// Called under the lock.  Mirrors ctrl_wire_rx's order: token, enable, holder, type.
    private func process(_ rx: Received, from: sockaddr_in) -> WiFiWire.Reply? {
        let q = rx.request
        func status(_ s: UInt8) -> WiFiWire.Reply { WiFiWire.Reply(type: q.type, seq: q.seq, status: s, payload: Data()) }
        let known: Set<WiFiWire.PacketType> = _holderRules ? [.get, .set, .hello, .bye] : [.get, .set, .hello]
        guard known.contains(q.type) else { return nil }
        guard (_holderRules && _open && _enabled) || q.token == _token else {
            return _enabled ? status(WiFiWire.AccessStatus.auth.rawValue) : nil
        }
        guard _enabled else { return status(WiFiWire.AccessStatus.disabled.rawValue) }
        let now = Date()
        let mine = peerValid(now) && samePeer(from)
        if mine { _peerUntil = now.addingTimeInterval(_peerExpiry) }
        if _holderRules {
            if !mine || q.type == .hello || q.type == .bye {
                if _peer != nil, !peerValid(now) { _peer = nil; holderClean() }   // lapse
                if q.type == .hello || q.type == .bye { return helloBye(q, from: from, mine: mine, now: now) }
                if _peer == nil {
                    holderClaim(from, id: Data(count: 8), name: "", now: now)   // an anonymous claim, then it runs
                } else {
                    _inUse += 1
                    return status(WiFiWire.AccessStatus.inUse.rawValue)
                }
            }
        } else if q.type == .hello {
            _peer = from
            _peerUntil = now.addingTimeInterval(_peerExpiry)
            return status(0)
        }
        if q.type == .get {
            guard q.payload.isEmpty else { return status(0x07) }
            _executed.append(q.seq)
            if let rule = takeRule(&_forced, rx) { return status(rule.status) }
            var want = Int(q.wLength)
            if want == 0 || want > WiFiTuning.chunkSize { want = WiFiTuning.chunkSize }
            if rx.command == VC.MEAS.RTA_BANDS { _rtaRunning = true }
            let (st, data) = runGet(rx.command, wValue: q.wValue, want: want)
            return WiFiWire.Reply(type: .get, seq: q.seq, status: st, payload: st == 0 ? data.prefix(want) : Data())
        }
        guard q.payload.count == Int(q.wLength) else { return status(0x07) }
        let srcPort = UInt16(bigEndian: from.sin_port)
        if let d = ded, d.port == srcPort, d.seq == q.seq { return status(d.status) }
        _executed.append(q.seq)
        let st = takeRule(&_forced, rx)?.status ?? runSet(rx.command, wValue: q.wValue, payload: q.payload)
        // Transient statuses are not saved, as in ctrl_wire.c, so a resend reruns.
        if ![0x01, 0x04, 0x17].contains(st) { ded = (srcPort, q.seq, st) }
        return status(st)
    }

    // MARK: Holder (ctrl_wire.c hello_bye, holder_claim, holder_clean)

    private func holderClean() {
        _telem = nil   // a holder change ends the subscription
        ded = nil
        getSessionOpen = false
        setImage = Data()
    }

    private func holderClaim(_ from: sockaddr_in, id: Data, name: String, now: Date) {
        holderClean()
        _peer = from
        _peerUntil = now.addingTimeInterval(_peerExpiry)
        _holderID = id
        _holderName = name
    }

    private func helloBye(_ q: WiFiWire.Request, from: sockaddr_in, mine: Bool, now: Date) -> WiFiWire.Reply {
        func reply(_ s: UInt8, _ p: Data = Data()) -> WiFiWire.Reply {
            WiFiWire.Reply(type: q.type, seq: q.seq, status: s, payload: p)
        }
        if q.type == .bye {
            if mine { _peer = nil; holderClean(); _releases += 1 }
            return reply(0)
        }
        let p = [UInt8](q.payload)
        if !p.isEmpty && p.count < WiFiWire.helloPayloadSize { return reply(0x07) }
        let id = p.isEmpty ? Data(count: 8) : Data(p[0..<8])
        let name = p.isEmpty ? "" : WiFiWire.holderName(Array(p[8..<32]))
        let take = !p.isEmpty && p[32] & 1 != 0
        let named = id.contains { $0 != 0 }
        if _peer == nil {
            holderClaim(from, id: id, name: name, now: now)
        } else if mine {
            if !p.isEmpty { _holderID = id; _holderName = name }
        } else if named && id == _holderID {
            holderClaim(from, id: id, name: name, now: now)   // the same client from a new socket
        } else if take {
            _noticeOwed = (_peer!, name)
            holderClaim(from, id: id, name: name, now: now)
            _takeovers += 1
        } else {
            _inUse += 1
            var n = Data(_holderName.utf8.prefix(WiFiWire.holderNameLength))
            n.append(Data(count: WiFiWire.holderNameLength - n.count))
            return reply(WiFiWire.AccessStatus.inUse.rawValue, n)
        }
        return reply(0)
    }

    private func runGet(_ cmd: VendorCommand, wValue: UInt16, want: Int) -> (UInt8, Data) {
        if let h = _getHandler, let r = h(cmd, wValue, UInt16(want)) { return r }
        switch cmd {
        case VC.SYS.PROTOCOL_INFO:
            var d = Data(ProtocolProbe.magic + [VendorProtocolVersion.major, 0])
            d.append(Data(count: 10))
            return (0, d)
        case VC.SYS.SERIAL:
            return (0, Data(_serial.utf8))
        case VC.SYS.PLATFORM:
            return (0, _platform)
        case VC.SYS.DEVICE_NAME:
            var d = Data(_name.utf8.prefix(DEVICE_NAME_LEN - 1))
            d.append(Data(count: DEVICE_NAME_LEN - d.count))
            return (0, d)
        case VC.STORE.ALL_PARAMS_CHUNK:
            return chunkGet(offset: Int(wValue), want: want)
        case VC.RADIO.TELEMETRY where _telemSupported:
            var d = [UInt8](repeating: 0, count: 24)
            d[0] = _telem == nil ? 0 : 1
            if let t = _telem { d[2] = UInt8(t.intervalMs & 0xFF); d[3] = UInt8(t.intervalMs >> 8); d[12] = UInt8(t.seq & 0xFF); d[13] = UInt8(t.seq >> 8) }
            d[11] = _epoch
            return (0, Data(d))
        case VC.SYS.PAGE_COMMANDS where wValue == UInt16(VC.RADIO.TELEMETRY.page) && _telemSupported:
            var map = [UInt8](repeating: 0, count: 64)
            let n = Int(VC.RADIO.TELEMETRY.number)
            map[n >> 3] |= 1 << (n & 7)
            map[32 + (n >> 3)] |= 1 << (n & 7)
            return (0, Data(map))
        default:
            if _telemSupported, let d = telemetryGet(cmd, wValue: wValue) { return (0, d.prefix(want)) }
            return (0, Data(count: want))
        }
    }

    /// RP2350-sized replies whose bytes move with `_tick`, so a stale copy shows.
    private func telemetryGet(_ cmd: VendorCommand, wValue: UInt16) -> Data? {
        let size: Int
        switch cmd {
        case VC.MEAS.LEVELS: size = 39
        case VC.MEAS.RTA_BANDS:
            guard wValue < 16 else { return nil }
            var f = [UInt8](repeating: _tick, count: 82)
            f[0] = UInt8(RTA_CFG_VERSION); f[1] = UInt8(wValue); f[2] = _tick; f[3] = 10; f[4] = 5; f[5] = 0
            return Data(f)
        case VC.MEAS.RTA_STATUS: size = 24
        case VC.DYN.LIMITER_METERS, VC.FX.SUBHARM_METER, VC.SYS.SYSTEM_STATUS, VC.MEAS.SIGGEN_STATUS: size = 16
        case VC.FX.UPMIX_STATUS: size = 32
        default: return nil
        }
        return Data((0..<size).map { UInt8(truncatingIfNeeded: Int(_tick) &+ $0 &* 3 &+ Int(cmd.number)) })
    }

    /// ctrl_wire_telem_set, under the lock.
    private func telemetrySet(_ p: Data) -> UInt8 {
        guard _telemSupported else { return LinkStatus.vcUnknown.rawValue }
        guard p.count == 10 else { return LinkStatus.vcLength.rawValue }
        let b = [UInt8](p)
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
        var ms = u16(0)
        let mask = u16(2), slow = u16(6)
        if ms == 0 { _telem = nil; _telemSets.append(p); return 0 }
        let valid: UInt16 = 0x1FE
        if mask == 0 || mask & ~valid != 0 || slow & ~valid != 0 { return LinkStatus.vcValue.rawValue }
        guard _peer != nil else { return LinkStatus.vcState.rawValue }
        ms = max(33, min(5000, ms))
        _telemSets.append(p)
        let restart = _telem == nil || _telem?.intervalMs != ms
        if _telem == nil { _epoch &+= 1 }
        var t = _telem ?? Telem(raw: p, intervalMs: ms, mask: mask, rta: 0, slow: 0, div: 1)
        t.raw = p; t.intervalMs = ms; t.mask = mask; t.rta = u16(4); t.slow = slow; t.div = b[8] == 0 ? 1 : b[8]
        if t.slowN >= t.div { t.slowN = 0 }
        _telem = t
        if restart { scheduleTelemetry(intervalMs: ms) }
        return 0
    }

    private func scheduleTelemetry(intervalMs: UInt16) {
        telemQueue.async { [weak self] in
            guard let self, self.locked({ self.running }) else { return }
            let t = DispatchSource.makeTimerSource(queue: self.telemQueue)
            t.schedule(deadline: .now(), repeating: Double(intervalMs) / 1000)
            t.setEventHandler { [weak self] in self?.pushRefresh() }
            self.telemTimer?.cancel()
            self.telemTimer = t
            t.resume()
        }
    }

    /// One refresh: sections in firmware order, split at `telemetryMaxBody`, never a third part.
    private func pushRefresh() {
        let out: (sockaddr_in, [Data])? = locked {
            guard var t = _telem, !_telemPaused, peerValid(Date()), let peer = _peer else { return nil }
            _tick &+= 1
            let slowNow = t.slowN == 0
            t.slowN = slowNow ? t.div - 1 : t.slowN - 1
            var items: [(UInt8, UInt16)] = []
            if t.mask & 2 != 0 { items.append((1, 0)) }
            if t.mask & 4 != 0 { for ch in 0..<16 where t.rta & (1 << ch) != 0 { items.append((2, UInt16(ch))) } }
            for sec in UInt8(3)...8 where t.mask & (1 << sec) != 0 { items.append((sec, 0)) }
            items = items.filter { (slowNow || t.slow & (1 << $0.0) == 0) && ($0.0 != 2 || _rtaRunning) }
            var parts: [[WiFiWire.Telemetry.Section]] = [[]]
            var used = 0
            for (sec, wv) in items {
                guard let cmd = WiFiTelemetry.commandOf[sec] else { continue }
                let (st, payload) = runGet(cmd, wValue: wv, want: WiFiTuning.chunkSize)
                guard st == 0 else { continue }
                if used + 3 + payload.count > _telemMaxBody {
                    guard parts.count == 1 else { break }
                    parts.append([])
                    used = 0
                }
                parts[parts.count - 1].append(WiFiWire.Telemetry.Section(id: sec, payload: payload))
                used += 3 + payload.count
            }
            let time = deviceTimeUs
            var datagrams: [Data] = []
            for (i, sections) in parts.enumerated() {
                let d = WiFiWire.Telemetry(seq: t.seq, deviceTimeUs: time &+ UInt32(i * 100), part: UInt8(i),
                                           partCount: UInt8(parts.count), epoch: _epoch, sections: sections).encode()
                t.seq &+= 1
                if i == 1 && _telemDropPart1 { continue }
                datagrams.append(d)
            }
            _telem = t
            _telemSent += datagrams.count
            return (peer, datagrams)
        }
        guard let out else { return }
        var to = out.0
        for d in out.1 { _ = sendRaw(d, to: &to) }
    }

    /// The session opens at offset 0 and closes once its final chunk is served.
    private func chunkGet(offset: Int, want: Int) -> (UInt8, Data) {
        if offset == 0 { getSessionOpen = true; getServed = 0 }
        guard getSessionOpen, offset <= getServed, offset < _blob.count else { return (0x18, Data()) }
        let end = min(offset + want, _blob.count)
        let part = _blob.subdata(in: offset..<end)
        getServed = max(getServed, end)
        if end >= _blob.count { getSessionOpen = false }
        return (0, part)
    }

    private func runSet(_ cmd: VendorCommand, wValue: UInt16, payload: Data) -> UInt8 {
        if let h = _setHandler, let st = h(cmd, wValue, payload) { return st }
        if cmd == VC.RADIO.TELEMETRY { return telemetrySet(payload) }
        if cmd == VC.MEAS.RTA_START { _rtaRunning = true }
        if cmd == VC.MEAS.RTA_STOP { _rtaRunning = false }
        guard cmd == VC.STORE.ALL_PARAMS_CHUNK else { return 0 }
        let offset = Int(wValue)
        if offset == 0 { setImage = Data() }
        guard offset == setImage.count else { return 0x18 }
        setImage.append(payload)
        if setImage.count >= _blob.count { _committed = setImage; setImage = Data() }
        return 0
    }

    private func sendRaw(_ d: Data, to: inout sockaddr_in) -> Bool {
        let sent = d.withUnsafeBytes { bytes in
            withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == d.count
    }
}

extension WiFiFakeDevice {
    /// A random 8-byte token for a test.
    static func randomToken() -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<WiFiWire.tokenLength).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    /// A blob of `count` bytes no two chunks of which are alike.
    static func patternBlob(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8) })
    }
}

/// SplitMix64: a small generator whose stream is fixed by its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
