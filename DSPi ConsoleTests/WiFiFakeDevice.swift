//
//  WiFiFakeDevice.swift
//  DSPi ConsoleTests
//
//  An in-process DSPi UDP control port on 127.0.0.1 that behaves like the
//  firmware's radio/ctrl_wire.c: token check, the one SET dedupe slot, HELLO
//  peer with expiry, and a STORE.ALL_PARAMS_CHUNK session.  Hooks drop and
//  delay traffic so the client's resend rules can be tested.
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

    func receptions(seq: UInt16) -> Int { locked { _received.filter { $0.request.seq == seq }.count } }
    func executions(seq: UInt16) -> Int { locked { _executed.filter { $0 == seq }.count } }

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
            _received.append(rx)
            if let a = _awaiting, a != req.seq { _violations += 1 }
            return process(rx, from: from)
        }
        guard let r = reply else { return }
        let drop: Bool = locked { takeRule(&_replyDrops, rx) != nil }
        if drop { return }
        let delay = replyDelay
        var to = from
        let send = { [weak self] in
            guard let self else { return }
            _ = self.sendRaw(r.encode(), to: &to)
            self.locked { if self._awaiting == r.seq { self._awaiting = nil } }
        }
        if delay > 0 {
            locked { _awaiting = req.seq }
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

    /// Called under the lock.  Mirrors ctrl_wire_rx's order: token, enable, peer, type.
    private func process(_ rx: Received, from: sockaddr_in) -> WiFiWire.Reply? {
        let q = rx.request
        func status(_ s: UInt8) -> WiFiWire.Reply { WiFiWire.Reply(type: q.type, seq: q.seq, status: s, payload: Data()) }
        guard q.type == .get || q.type == .set || q.type == .hello else { return nil }
        guard q.token == _token else { return _enabled ? status(WiFiWire.AccessStatus.auth.rawValue) : nil }
        guard _enabled else { return status(WiFiWire.AccessStatus.disabled.rawValue) }
        let now = Date()
        if peerValid(now), samePeer(from) { _peerUntil = now.addingTimeInterval(_peerExpiry) }
        if q.type == .hello {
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
        default:
            return (0, Data(count: want))
        }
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
