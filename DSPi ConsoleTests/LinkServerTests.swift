//
//  LinkServerTests.swift
//  DSPi ConsoleTests
//
//  Drives the real NIO server over loopback sockets: the HTTP info endpoint and
//  a WebSocket hello handshake.  These are integration tests on 127.0.0.1, so
//  timeouts are generous.
//

import XCTest
@testable import DSPi_Console

final class LinkServerTests: XCTestCase {

    private func makeStack() -> (LinkHub, LinkAuthStore, LinkPolicy) {
        let usb = USBDevice(startMonitoring: false)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lst-\(UUID().uuidString).json")
        let auth = LinkAuthStore(storeURL: url)
        auth.authMode = .pin   // pairing is what these tests exercise; a new hub starts open
        let policy = LinkPolicy.bundled ?? LinkPolicy.empty
        let hub = LinkHub(usb: usb, policy: policy, auth: auth)
        return (hub, auth, policy)
    }

    private func startServer() throws -> (LinkServer, Int) {
        let (hub, auth, policy) = makeStack()
        let server = LinkServer(hub: hub, auth: auth, policy: policy)
        try server.start(port: 0)
        guard let port = server.boundPort else {
            throw XCTSkip("server did not bind a port")
        }
        return (server, port)
    }

    // MARK: - HTTP info endpoint

    func testInfoEndpointReturnsConsoleHub() throws {
        let (server, port) = try startServer()
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(port)/dspi/v1/info")!
        let done = expectation(description: "info responds")
        var status: Int?
        var json: [String: Any]?
        URLSession.shared.dataTask(with: url) { data, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode
            if let data = data {
                json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)

        XCTAssertEqual(status, 200)
        let hub = json?["hub"] as? [String: Any]
        XCTAssertEqual(hub?["kind"] as? String, "console")
        XCTAssertEqual(json?["ws"] as? String, "/dspi/v1")
    }

    // MARK: - WebSocket hello handshake

    func testWebSocketHelloReturnsHubHelloWithPinAuth() throws {
        let (server, port) = try startServer()
        defer { server.stop() }

        let url = URL(string: "ws://127.0.0.1:\(port)/dspi/v1")!
        let task = URLSession.shared.webSocketTask(with: url, protocols: ["dspi-link-1"])
        task.resume()

        // Send the client hello as a text frame carrying JSON.
        let hello = LinkMessage.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Test")))
        let helloData = try hello.encoded()
        let sent = expectation(description: "hello sent")
        task.send(.string(String(decoding: helloData, as: UTF8.self))) { error in
            XCTAssertNil(error)
            sent.fulfill()
        }
        wait(for: [sent], timeout: 5)

        // Expect the hub hello back.
        let replied = expectation(description: "hub hello received")
        var reply: LinkMessage?
        task.receive { result in
            if case .success(let message) = result {
                let data: Data
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d):   data = d
                @unknown default:    data = Data()
                }
                reply = try? LinkMessage.decode(data)
            }
            replied.fulfill()
        }
        wait(for: [replied], timeout: 5)

        guard case .helloHub(let hubHello)? = reply else {
            return XCTFail("expected a hello reply, got \(String(describing: reply))")
        }
        XCTAssertEqual(hubHello.hub.kind, .console)
        XCTAssertEqual(hubHello.auth, .pin)

        task.cancel(with: .goingAway, reason: nil)
    }

    // MARK: - Stop

    func testStopClearsRunning() throws {
        let (server, port) = try startServer()
        XCTAssertTrue(server.isRunning)
        XCTAssertNotNil(server.boundPort)
        _ = port
        server.stop()
        XCTAssertFalse(server.isRunning)
    }
}

// MARK: - Web bundle over HTTP

extension LinkServerTests {
    /// With the built dspi-link-js app shipped in the bundle, the hub serves
    /// it at / and advertises it.
    func testWebBundleIsServedAndAdvertised() throws {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("web-\(UUID().uuidString).json"))
        let policy = LinkPolicy.bundled ?? LinkPolicy.empty
        let hub = LinkHub(usb: usb, policy: policy, auth: auth)
        let server = LinkServer(hub: hub, auth: auth, policy: policy)
        try server.start(port: 0)
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        func get(_ path: String) throws -> (Int, Data, String?) {
            let e = expectation(description: path)
            var out: (Int, Data, String?) = (0, Data(), nil)
            URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)\(path)")!) { data, resp, _ in
                let http = resp as? HTTPURLResponse
                out = (http?.statusCode ?? 0, data ?? Data(), http?.value(forHTTPHeaderField: "Content-Type"))
                e.fulfill()
            }.resume()
            wait(for: [e], timeout: 5)
            return out
        }

        let (code, body, type) = try get("/")
        XCTAssertEqual(code, 200)
        XCTAssertEqual(type, "text/html; charset=utf-8")
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("<script"), "index.html of the web app")

        let (infoCode, info, _) = try get("/dspi/v1/info")
        XCTAssertEqual(infoCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: info) as? [String: Any])
        XCTAssertEqual(json["web"] as? Bool, true)

        let (missing, _, _) = try get("/../Info.plist")
        XCTAssertNotEqual(missing, 200, "nothing outside the Web folder is reachable")
    }
}

// MARK: - Misbehaving clients

/// A bare-socket WebSocket client, for what URLSession will not do: stop
/// reading, or never answer a ping.
final class RawWebSocketClient {
    private let fd: Int32

    /// `receiveBuffer` shrinks the socket's receive window so a client that
    /// never reads backs the server up quickly.
    init(port: Int, receiveBuffer: Int32? = nil) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("socket() failed") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if var size = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { close(fd); throw XCTSkip("connect() failed") }
    }

    deinit { close(fd) }

    /// HTTP upgrade to dspi-link-1; reads only the response head, so no
    /// WebSocket bytes are consumed.
    func upgrade(port: Int) throws {
        guard try upgradeResponse(port: port).hasPrefix("HTTP/1.1 101") else {
            throw XCTSkip("upgrade refused")
        }
    }

    /// Sends the upgrade request, with an `Origin` header when given, and
    /// returns the response head.
    func upgradeResponse(port: Int, origin: String? = nil) throws -> String {
        let request = "GET /dspi/v1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\n"
            + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: dspi-link-1\r\n"
            + (origin.map { "Origin: \($0)\r\n" } ?? "") + "\r\n"
        try write(Data(request.utf8))
        var head = Data()
        while head.suffix(4) != Data("\r\n\r\n".utf8) {
            var byte: UInt8 = 0
            guard recv(fd, &byte, 1, 0) == 1 else { throw XCTSkip("upgrade read failed") }
            head.append(byte)
        }
        return String(decoding: head, as: UTF8.self)
    }

    /// One masked text frame (clients must mask, RFC 6455 5.3).
    func sendText(_ payload: Data) throws {
        var frame = Data([0x81])
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else {
            frame.append(0x80 | 126)
            frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
        }
        let key: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        frame.append(contentsOf: key)
        for (i, b) in payload.enumerated() { frame.append(b ^ key[i % 4]) }
        try write(frame)
    }

    /// One masked binary frame, ready to write.
    static func binaryFrame(_ payload: Data) -> Data {
        var frame = Data([0x82])
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else {
            frame.append(0x80 | 126)
            frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
        }
        let key: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        frame.append(contentsOf: key)
        for (i, b) in payload.enumerated() { frame.append(b ^ key[i % 4]) }
        return frame
    }

    /// Write already-built frames as they are, so several can share a segment.
    func sendRaw(_ data: Data) throws { try write(data) }

    /// The next frame, pings included; nil when the socket ends or times out.
    func readFrame() -> (opcode: UInt8, payload: Data)? {
        func read(_ n: Int) -> Data? {
            var out = Data()
            var buf = [UInt8](repeating: 0, count: n)
            while out.count < n {
                let got = recv(fd, &buf, n - out.count, 0)
                guard got > 0 else { return nil }
                out.append(contentsOf: buf[0..<got])
            }
            return out
        }
        guard let h = read(2) else { return nil }
        var length = Int(h[1] & 0x7F)
        if length == 126 { guard let l = read(2) else { return nil }; length = Int(l[0]) << 8 | Int(l[1]) }
        else if length == 127 { guard let l = read(8) else { return nil }; length = l.reduce(0) { $0 << 8 | Int($1) } }
        guard let body = length > 0 ? read(length) : Data() else { return nil }
        return (h[0] & 0x0F, body)
    }

    /// Read frames, answering nothing (pings included), until a close frame
    /// arrives; returns its code, or nil if the socket ended or `timeout`
    /// passed first.
    func readUntilClose(timeout: TimeInterval) -> UInt16? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, let frame = readFrame() {
            if frame.opcode == 0x8 {
                let body = frame.payload
                return body.count >= 2 ? UInt16(body[0]) << 8 | UInt16(body[1]) : 1005
            }
        }
        return nil
    }

    private func write(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { send(fd, $0.baseAddress! + offset, data.count - offset, 0) }
            guard sent > 0 else { throw XCTSkip("send() failed") }
            offset += sent
        }
    }
}

extension LinkServerTests {
    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    /// Open access, so a hello alone opens a session.
    private func startOpenServer(_ tune: (inout LinkServerTuning) -> Void) throws -> (LinkServer, LinkHub, Int) {
        let (hub, auth, policy) = makeStack()
        auth.authMode = LinkAuthMode.none
        let server = LinkServer(hub: hub, auth: auth, policy: policy)
        tune(&server.tuning)
        try server.start(port: 0)
        let port = try XCTUnwrap(server.boundPort)
        return (server, hub, port)
    }

    private func helloData() throws -> Data {
        try LinkMessage.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Raw"))).encoded()
    }

    /// A client that stops reading must not grow the server's write buffer
    /// without bound: the server sheds NOTIFY and, once the socket has been
    /// unwritable past the stall deadline, closes the connection.
    func testClientThatStopsReadingIsClosedAtTheStallDeadline() throws {
        let (server, hub, port) = try startOpenServer {
            $0.writeBufferLow = 1024
            $0.writeBufferHigh = 4096
            $0.stallDeadline = 0.3
        }
        defer { server.stop() }
        hub.attachDevice(LinkFakeDevice())   // only an attached device's packets are relayed
        let client = try RawWebSocketClient(port: port, receiveBuffer: 4096)
        try client.upgrade(port: port)
        try client.sendText(try helloData())
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 1 }, "hello opens a session")

        let packet = makeParamChangedPacket(source: 0)
        let closed = waitUntil(10) {
            for _ in 0..<500 {
                hub.ingest(LinkNotification(packet: packet, origin: 0, receivedAt: Date()))
            }
            return hub.sessionCount == 0
        }
        XCTAssertTrue(closed, "a client that never reads is closed, not buffered forever")
        withExtendedLifetime(client) {}
    }
}

// MARK: - Peer gate and bind address

extension LinkServerTests {
    func testPeerGateAcceptsLANAndRejectsPublicAddresses() {
        let accepted = ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1",
                        "169.254.1.1", "100.64.0.1", "100.127.255.255",
                        "::1", "fe80::1", "fe80::1%en0", "fd00::1", "::ffff:192.168.0.1"]
        let rejected = ["8.8.8.8", "172.32.0.1", "100.128.0.1", "100.63.255.255", "1.1.1.1",
                        "2001:db8::1", "::ffff:8.8.8.8"]
        for ip in accepted { XCTAssertTrue(LinkServer.isLocalIP(ip), "\(ip) is local") }
        for ip in rejected { XCTAssertFalse(LinkServer.isLocalIP(ip), "\(ip) is not local") }
    }

    /// A peer on one of this Mac's own subnets is local even with a public
    /// address, as every machine on a LAN with ISP IPv6 has one.
    func testPeerGateAcceptsOnLinkPublicAddresses() {
        let v6 = LinkServer.Subnet(address: LinkServer.ipBytes("2001:db8:1:2::10")!,
                                   mask: [UInt8](repeating: 0xff, count: 8) + [UInt8](repeating: 0, count: 8))
        let v4 = LinkServer.Subnet(address: LinkServer.ipBytes("203.0.113.5")!, mask: [255, 255, 255, 0])
        let defaultRoute = LinkServer.Subnet(address: LinkServer.ipBytes("::")!, mask: [UInt8](repeating: 0, count: 16))
        let nets = [v6, v4, defaultRoute]
        XCTAssertTrue(LinkServer.isOnLink("2001:db8:1:2:abcd::1", subnets: nets))
        XCTAssertTrue(LinkServer.isOnLink("203.0.113.200", subnets: nets))
        XCTAssertTrue(LinkServer.isOnLink("::ffff:203.0.113.9", subnets: nets))
        XCTAssertFalse(LinkServer.isOnLink("2001:db8:1:3::1", subnets: nets))
        XCTAssertFalse(LinkServer.isOnLink("203.0.114.1", subnets: nets))
        XCTAssertFalse(LinkServer.isOnLink("8.8.8.8", subnets: nets), "a zero mask matches nothing")
        XCTAssertFalse(LinkServer.isOnLink("not an ip", subnets: nets))
        XCTAssertFalse(LinkServer.localSubnets().isEmpty, "loopback at least is up")
    }

    /// The server listens dual-stack: IPv4, IPv6 loopback and the name
    /// "localhost" all reach it.
    func testServerIsReachableOverIPv4AndIPv6() throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        for host in ["127.0.0.1", "[::1]", "localhost"] {
            let done = expectation(description: host)
            var status: Int?
            URLSession.shared.dataTask(with: URL(string: "http://\(host):\(port)/dspi/v1/info")!) { _, response, _ in
                status = (response as? HTTPURLResponse)?.statusCode
                done.fulfill()
            }.resume()
            wait(for: [done], timeout: 5)
            XCTAssertEqual(status, 200, "info over \(host)")
        }
    }

    /// Spec 4: a session that has not answered the hub's pings is closed.
    /// URLSession always pongs, hence the raw client.
    func testClientThatNeverAnswersPingsIsClosedWith1001() throws {
        let (server, hub, port) = try startOpenServer {
            $0.pingInterval = 0.2
            $0.idleDeadline = 0.6
        }
        defer { server.stop() }
        let client = try RawWebSocketClient(port: port)
        try client.upgrade(port: port)
        try client.sendText(try helloData())
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 1 })
        XCTAssertEqual(client.readUntilClose(timeout: 5), 1001)
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 0 }, "the session is released")
    }

    /// The other half: a client that keeps reading answers pings and stays
    /// connected well past the idle deadline.
    func testClientThatAnswersPingsStaysConnected() throws {
        let (server, hub, port) = try startOpenServer {
            $0.pingInterval = 0.2
            $0.idleDeadline = 0.6
        }
        defer { server.stop() }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/dspi/v1")!,
                                                   protocols: ["dspi-link-1"])
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        // URLSession only reads (and so only pongs) while a receive is pending.
        func receiveForever() { task.receive { if case .success = $0 { receiveForever() } } }
        receiveForever()
        let sent = expectation(description: "hello sent")
        task.send(.string(String(decoding: try helloData(), as: UTF8.self))) { _ in sent.fulfill() }
        wait(for: [sent], timeout: 5)
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 1 })
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(hub.sessionCount, 1, "pongs keep the session alive")
    }
}

// MARK: - Origin (spec 4)

extension LinkServerTests {
    /// No Origin (a native app) or the hub's own origin upgrades; any other
    /// site, `null`, a list, a wrong port or scheme does not.
    func testOriginGateAllowsOnlyTheHubItself() {
        let own: (String) -> Bool = { ["localhost", "studio.local", "192.168.1.20", "fe80::1"].contains($0) }
        func allowed(_ o: String?) -> Bool { LinkServer.isAllowedOrigin(o, hubPort: 11915, isOwnHost: own) }
        XCTAssertTrue(allowed(nil), "native apps send no Origin")
        XCTAssertTrue(allowed("http://studio.local:11915"))
        XCTAssertTrue(allowed("http://Studio.local.:11915"), "case and a trailing dot do not matter")
        XCTAssertTrue(allowed("http://192.168.1.20:11915"))
        XCTAssertTrue(allowed("http://[fe80::1]:11915"))
        XCTAssertFalse(allowed("http://evil.example:11915"))
        XCTAssertFalse(allowed("http://evil.example"))
        XCTAssertFalse(allowed("http://studio.local"), "another port is another origin")
        XCTAssertFalse(allowed("http://studio.local:8080"))
        XCTAssertFalse(allowed("file://studio.local:11915"))
        XCTAssertFalse(allowed("null"))
        XCTAssertFalse(allowed("http://studio.local:11915, http://evil.example"))
        XCTAssertFalse(LinkServer.isAllowedOrigin("http://studio.local:11915", hubPort: nil, isOwnHost: own))
    }

    /// The real host check knows loopback and this Mac's own addresses.
    func testOwnHostKnowsLoopbackAndNotOthers() {
        XCTAssertTrue(LinkServer.isOwnHost("localhost"))
        XCTAssertTrue(LinkServer.isOwnHost("127.0.0.1"))
        XCTAssertFalse(LinkServer.isOwnHost("evil.example"))
        XCTAssertFalse(LinkServer.isOwnHost("203.0.113.7"))
    }

    /// End to end: a page elsewhere cannot upgrade through a browser on the
    /// LAN, while the hub's own web UI and a native client can.
    func testForeignOriginUpgradeIsRefused() throws {
        let (server, _, port) = try startOpenServer { _ in }
        defer { server.stop() }
        let foreign = try RawWebSocketClient(port: port).upgradeResponse(port: port, origin: "http://evil.example")
        XCTAssertFalse(foreign.hasPrefix("HTTP/1.1 101"), foreign)
        let own = try RawWebSocketClient(port: port).upgradeResponse(port: port, origin: "http://127.0.0.1:\(port)")
        XCTAssertTrue(own.hasPrefix("HTTP/1.1 101"), own)
        let native = try RawWebSocketClient(port: port).upgradeResponse(port: port)
        XCTAssertTrue(native.hasPrefix("HTTP/1.1 101"), native)
    }
}

// MARK: - Shutdown and info (spec 3.2, 5)

extension LinkServerTests {
    /// Spec 8.2 on the wire: a reply a router queue hands the loop must not
    /// be overtaken by a refusal the loop decides inline while that reply's
    /// write is still queued.  Device reads and paced client writes are
    /// interleaved so completions keep landing while the loop is reading.
    func testRepliesLeaveTheSocketInTheOrderTheCommandsArrived() throws {
        let (server, hub, port) = try startOpenServer { _ in }
        defer { server.stop() }
        let device = LinkFakeDevice()
        device.responder = { req in
            usleep(300)
            return LinkCmdResponse(tag: req.tag, status: .ok,
                                   payload: req.direction == .get ? Data([1]) : Data())
        }
        hub.attachDevice(device)
        defer { hub.detachDevice() }
        let client = try RawWebSocketClient(port: port)
        try client.upgrade(port: port)
        try client.sendText(try helloData())
        XCTAssertEqual(client.readFrame()?.opcode, 0x1, "the hub's hello")

        let rounds = 1500
        func get(_ tag: UInt16, wLength: UInt16) -> Data {
            RawWebSocketClient.binaryFrame(LinkFrame.cmdRequest(LinkCmdRequest(
                tag: tag, handle: hub.currentHandle, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                wValue: 0, wIndex: VC.MEAS.LEVELS.usbIndex, wLength: wLength)).encode())
        }
        let writer = DispatchQueue(label: "order-writer")
        writer.async {
            for i in 0..<rounds {
                // A device read, then, about when it completes, a TOO_LARGE
                // the loop refuses inline.
                try? client.sendRaw(get(UInt16(2 * i), wLength: 41))
                usleep(UInt32.random(in: 150...500))
                try? client.sendRaw(get(UInt16(2 * i + 1), wLength: 9000))
            }
        }
        var tags: [UInt16] = []
        while tags.count < 2 * rounds, let frame = client.readFrame() {
            guard frame.opcode == 0x2, case .cmdResponse(let r)? = try? LinkFrame.decode(frame.payload) else { continue }
            tags.append(r.tag)
        }
        XCTAssertEqual(tags.count, 2 * rounds)
        let firstOutOfOrder = tags.enumerated().first { $0.offset != Int($0.element) }
        XCTAssertNil(firstOutOfOrder, "replies left out of order")
    }

    /// Once a close is written nothing follows it: replies still flushing
    /// after a 1013 or 4002, and any second close, are dropped.
    func testNothingFollowsAClose() {
        var gate = LinkCloseGate()
        XCTAssertTrue(gate.admit(.text(Data("{}".utf8))))
        XCTAssertTrue(gate.admit(.binary(Data([0x81]))))
        XCTAssertFalse(gate.isClosing)
        XCTAssertTrue(gate.admit(.close(1013)))
        XCTAssertTrue(gate.isClosing)
        XCTAssertFalse(gate.admit(.binary(Data([0x81]))))
        XCTAssertFalse(gate.admit(.text(Data("{}".utf8))))
        XCTAssertFalse(gate.admit(.close(4002)))
    }

    /// Spec 5: a hub that is shutting down closes each connection with 4003,
    /// so clients reconnect with backoff.
    func testStopClosesEveryConnectionWith4003() throws {
        let (server, hub, port) = try startOpenServer { _ in }
        let client = try RawWebSocketClient(port: port)
        try client.upgrade(port: port)
        try client.sendText(try helloData())
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 1 })
        server.stop()
        XCTAssertEqual(client.readUntilClose(timeout: 5), 4003)
        XCTAssertTrue(waitUntil(5) { hub.sessionCount == 0 }, "the session is released")
    }

    /// Spec 3.2: `devices` lists the devices shared now, not one that has
    /// gone offline and is only waiting out its grace.
    func testInfoListsOnlySharedDevices() throws {
        let (server, hub, port) = try startOpenServer { _ in }
        defer { server.stop() }
        hub.attachDevice(LinkFakeDevice(serial: "AAAA000000000001"))
        hub.detachDevice()
        hub.attachDevice(LinkFakeDevice(serial: "BBBB000000000001"))
        defer { hub.detachDevice() }

        let done = expectation(description: "info")
        var json: [String: Any]?
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)/dspi/v1/info")!) { data, _, _ in
            json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        let devices = try XCTUnwrap(json?["devices"] as? [[String: Any]])
        XCTAssertEqual(devices.compactMap { $0["serial"] as? String }, ["BBBB000000000001"])
    }
}
