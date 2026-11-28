//
//  LinkClientSpecTests.swift
//  DSPi ConsoleTests
//
//  LinkClient against a scripted hub: a WebSocket server on loopback whose
//  every answer the test chooses, for the client duties of the DSPi Link spec
//  that the real hub cannot be made to exercise (a failed open-access pair, a
//  fixed PIN, held command answers, notification gaps, silence on pings,
//  close codes).
//

import XCTest
import Network
@testable import DSPi_Console

/// A minimal hub: completes the upgrade with the `dspi-link-1` sub-protocol,
/// sends `hello` when the client does, and answers each JSON request with
/// whatever `reply` returns.  Binary frames from the client are recorded.
final class ScriptedLinkHub {
    final class Peer {
        let connection: NWConnection
        init(_ connection: NWConnection) { self.connection = connection }

        func sendJSON(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            send(data, opcode: .text)
        }

        func sendFrame(_ frame: LinkFrame) { send(frame.encode(), opcode: .binary) }

        func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) {
            let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
            let context = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        }

        func close(code: UInt16) {
            let meta = NWProtocolWebSocket.Metadata(opcode: .close)
            // Network.framework names the codes it knows (1000, 1001, 1011
            // ...) and takes 4000-4999 as private ones; it cannot send 1013.
            guard let closeCode = try? NWProtocolWebSocket.CloseCode(rawValue: code) else {
                preconditionFailure("Network.framework cannot send close code \(code)")
            }
            meta.closeCode = closeCode
            let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
            connection.send(content: nil, contentContext: context, isComplete: true,
                            completion: .contentProcessed { [connection] _ in connection.cancel() })
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "scripted-link-hub")
    private let lock = NSLock()
    private var _peers: [Peer] = []
    private var _requests: [[String: Any]] = []
    private var _frames: [LinkCmdRequest] = []
    private var _pings = 0
    /// Client pings received (seen only when they are not auto-answered).
    var pings: Int { lock.lock(); defer { lock.unlock() }; return _pings }

    /// The hub's half of `hello`, minus `t`.
    var hello: [String: Any]
    /// The answer to a request, minus `t` and `id`; nil sends nothing.
    var reply: (Peer, [String: Any]) -> [String: Any]? = { _, _ in nil }
    /// Called for each CMD frame, on the hub's queue.
    var onCommand: (Peer, LinkCmdRequest) -> Void = { _, _ in }

    var port: Int { Int(listener.port?.rawValue ?? 0) }
    var peers: [Peer] { lock.lock(); defer { lock.unlock() }; return _peers }
    var requests: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _requests }
    var commands: [LinkCmdRequest] { lock.lock(); defer { lock.unlock() }; return _frames }
    var url: URL { URL(string: "ws://127.0.0.1:\(port)/dspi/v1")! }

    /// `answersPings` false leaves every client ping without a pong.
    init(hello: [String: Any], answersPings: Bool = true) throws {
        self.hello = hello
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = answersPings
        ws.setClientRequestHandler(queue) { _, _ in
            NWProtocolWebSocket.Response(status: .accept, subprotocol: "dspi-link-1")
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params, on: .any)

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            let peer = Peer(connection)
            self.lock.lock(); self._peers.append(peer); self.lock.unlock()
            connection.start(queue: self.queue)
            self.receive(peer)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() {
        peers.forEach { $0.connection.cancel() }
        listener.cancel()
    }

    private func receive(_ peer: Peer) {
        peer.connection.receiveMessage { [weak self] data, context, _, error in
            guard let self = self, error == nil else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .text?:
                if let data = data,
                   let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    self.handle(object, from: peer)
                }
            case .binary?:
                if let data = data, case .cmdRequest(let request)? = try? LinkFrame.decode(data) {
                    self.lock.lock(); self._frames.append(request); self.lock.unlock()
                    self.onCommand(peer, request)
                }
            case .ping?:
                self.lock.lock(); self._pings += 1; self.lock.unlock()
            default:
                break
            }
            self.receive(peer)
        }
    }

    private func handle(_ object: [String: Any], from peer: Peer) {
        lock.lock(); _requests.append(object); lock.unlock()
        if object["t"] as? String == "hello" {
            var out = hello
            out["t"] = "hello"
            peer.sendJSON(out)
            return
        }
        guard var out = reply(peer, object) else { return }
        if out["t"] == nil { out["t"] = "ok" }
        out["id"] = object["id"]
        peer.sendJSON(out)
    }

    /// A hub hello for `auth` with the usual fields.
    static func helloObject(id: String = "hub-scripted", auth: String,
                            pinSource: String? = nil, limits: [String: Any]? = nil) -> [String: Any] {
        var hello: [String: Any] = [
            "proto": ["major": 1, "minor": 3],
            "hub": ["id": id, "name": "Scripted", "kind": "bridge", "version": "1"],
            "auth": auth,
            "caps": ["cmd", "notify", "poll"],
        ]
        if let pinSource = pinSource { hello["pin_source"] = pinSource }
        if let limits = limits { hello["limits"] = limits }
        return hello
    }
}

final class LinkClientSpecTests: XCTestCase {

    private var hubs: [ScriptedLinkHub] = []
    private var clients: [LinkClient] = []

    override func tearDown() {
        clients.forEach { $0.disconnect() }
        clients = []
        hubs.forEach { $0.stop() }
        hubs = []
        super.tearDown()
    }

    private func makeHub(_ hello: [String: Any], answersPings: Bool = true) throws -> ScriptedLinkHub {
        let hub = try ScriptedLinkHub(hello: hello, answersPings: answersPings)
        hubs.append(hub)
        XCTAssertNotEqual(hub.port, 0)
        return hub
    }

    private func makeClient() -> LinkClient {
        let client = LinkClient()
        clients.append(client)
        return client
    }

    /// The usual answers: device.list lists `devices`, everything else is ok.
    private static func standardReply(devices: [[String: Any]] = [])
        -> (ScriptedLinkHub.Peer, [String: Any]) -> [String: Any]? {
        return { _, request in
            switch request["t"] as? String {
            case "device.list": return ["devices": devices]
            case "auth.pair": return ["session": 5, "role": "admin"]
            default: return [:]
            }
        }
    }

    private static let device0: [String: Any] = ["handle": 0, "serial": "AAAA", "state": "online",
                                                 "protocol": ["major": 1, "minor": 0]]
    private static let device1: [String: Any] = ["handle": 1, "serial": "BBBB", "state": "online",
                                                 "protocol": ["major": 1, "minor": 0]]

    /// Spins the main run loop until `condition` holds; an NSPredicate
    /// expectation polls only once a second.
    private func wait(_ timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                      _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition never held", file: file, line: line) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - Open access (spec 6.1)

    /// The courtesy auth.pair failing leaves the session open and admin; the
    /// client carries on without an id instead of failing and reconnecting.
    func testOpenAccessCarriesOnWhenTheCourtesyPairFails() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = { _, request in
            switch request["t"] as? String {
            case "auth.pair": return ["t": "err", "code": "bad_request", "msg": "no"]
            case "device.list": return ["devices": [Self.device0]]
            default: return [:]
            }
        }
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Open", token: nil)
        wait { client.state == .ready && client.devices.count == 1 }
        XCTAssertEqual(client.sessionID, 0, "no id to suppress echoes with")
        XCTAssertEqual(client.role, .admin)
        pause(0.3)
        XCTAssertEqual(client.state, .ready, "no failure, no reconnect loop")
        XCTAssertEqual(hub.peers.count, 1)
    }

    func testOpenAccessReplyWithoutASessionIdIsReady() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = { _, request in
            request["t"] as? String == "auth.pair" ? ["session": 0, "role": "admin"] : ["devices": []]
        }
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Open", token: nil)
        wait { client.state == .ready }
        XCTAssertEqual(client.sessionID, 0)
        pause(0.3)
        XCTAssertEqual(client.state, .ready)
    }

    // MARK: - Pairing and tokens (spec 6.2)

    func testPinSourceComesFromHello() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "pin", pinSource: "fixed"))
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Fixed", token: nil)
        wait { client.state == .awaitingAuth(needsPairing: true) }
        XCTAssertEqual(client.pinSource, .fixed)

        let windowHub = try makeHub(ScriptedLinkHub.helloObject(auth: "pin"))
        let other = makeClient()
        other.connect(to: windowHub.url, clientName: "Window", token: nil)
        wait { other.state == .awaitingAuth(needsPairing: true) }
        XCTAssertEqual(other.pinSource, .window, "absent reads as window")
    }

    /// The token offered is the one stored for the hub id the hello reports,
    /// never one held for whatever used to answer at the address.
    func testTokenIsChosenForTheHubTheHelloNames() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(id: "hub-real", auth: "pin"))
        hub.reply = { _, request in
            switch request["t"] as? String {
            case "auth.token": return ["session": 9, "role": "control"]
            case "device.list": return ["devices": []]
            default: return [:]
            }
        }
        var asked: [String] = []
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Keyed",
                       tokenForHub: { id in asked.append(id); return id == "hub-real" ? "tok-real" : nil })
        wait { client.state == .ready }
        XCTAssertEqual(asked, ["hub-real"])
        XCTAssertEqual(hub.requests.first { $0["t"] as? String == "auth.token" }?["token"] as? String, "tok-real")

        let stranger = try makeHub(ScriptedLinkHub.helloObject(id: "hub-other", auth: "pin"))
        let second = makeClient()
        second.connect(to: stranger.url, clientName: "Keyed",
                       tokenForHub: { id in id == "hub-real" ? "tok-real" : nil })
        wait { second.state == .awaitingAuth(needsPairing: true) }
        XCTAssertFalse(stranger.requests.contains { $0["t"] as? String == "auth.token" },
                       "another hub's token is not offered")
    }

    /// The token lookup can block on the keychain; the client's state stays
    /// readable meanwhile, since the lookup runs outside its lock.
    func testTheTokenLookupDoesNotHoldTheClientsLock() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(id: "hub-slow", auth: "pin"))
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Slow", tokenForHub: { _ in
            entered.signal()
            _ = gate.wait(timeout: .now() + 5)
            return nil
        })
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = client.capabilities
            _ = client.hubInfo
            read.signal()
        }
        XCTAssertEqual(read.wait(timeout: .now() + 1), .success, "state reads do not wait for the keychain")
        gate.signal()
        wait { client.state == .awaitingAuth(needsPairing: true) }
    }

    // MARK: - Limits (spec 7.2)

    /// No more than `max_inflight` commands are outstanding; the rest wait in
    /// order and go out as answers free slots.
    func testCommandsBeyondMaxInflightWaitForAFreeSlot() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none", limits: ["max_inflight": 3, "max_payload": 8192]))
        hub.reply = Self.standardReply(devices: [Self.device0])
        var held: [(ScriptedLinkHub.Peer, LinkCmdRequest)] = []
        let heldLock = NSLock()
        hub.onCommand = { peer, request in heldLock.lock(); held.append((peer, request)); heldLock.unlock() }

        let client = makeClient()
        client.connect(to: hub.url, clientName: "Paced", token: nil)
        wait { client.state == .ready }

        var answered: [UInt16] = []
        for i in 0..<8 {
            client.command(LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                                          wValue: UInt16(i), wIndex: VC.MEAS.LEVELS.usbIndex, wLength: 4)) { r in
                XCTAssertEqual(r.status, .ok)
                answered.append(UInt16(i))
            }
        }
        wait { hub.commands.count == 3 }
        pause(0.2)
        XCTAssertEqual(hub.commands.count, 3, "the rest wait for a slot")
        XCTAssertEqual(client.commandsInFlight, 3)

        // Answer one at a time: each answer lets exactly one more out.
        for expected in 4...8 {
            heldLock.lock(); let (peer, request) = held.removeFirst(); heldLock.unlock()
            peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok, payload: Data([1, 2, 3, 4]))))
            wait { hub.commands.count == expected }
        }
        heldLock.lock(); let rest = held; held.removeAll(); heldLock.unlock()
        for (peer, request) in rest {
            peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok, payload: Data([1, 2, 3, 4]))))
        }
        wait { answered.count == 8 }
        XCTAssertEqual(hub.commands.map { $0.wValue }, Array(0..<8), "issued order kept")
        XCTAssertEqual(answered, Array(0..<8))
        XCTAssertEqual(client.commandsInFlight, 0)
    }

    /// A payload over `max_payload` is refused here, TOO_LARGE, and never sent.
    func testPayloadOverMaxPayloadIsRefusedLocally() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none", limits: ["max_inflight": 8, "max_payload": 16]))
        hub.reply = Self.standardReply(devices: [Self.device0])
        hub.onCommand = { peer, request in
            peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok)))
        }
        let client = makeClient()
        client.connect(to: hub.url, clientName: "Big", token: nil)
        wait { client.state == .ready }

        var statuses: [LinkStatus] = []
        let volume = VC.ROUTE.MASTER_VOLUME
        client.command(LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: volume.number,
                                      wIndex: volume.usbIndex, payload: Data(count: 17))) { statuses.append($0.status) }
        client.command(LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                                      wIndex: VC.MEAS.LEVELS.usbIndex, wLength: 17)) { statuses.append($0.status) }
        client.command(LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: volume.number,
                                      wIndex: volume.usbIndex, payload: Data(count: 16))) { statuses.append($0.status) }
        wait { statuses.count == 3 }
        XCTAssertEqual(statuses.sorted { $0.rawValue < $1.rawValue }, [.ok, .tooLarge, .tooLarge])
        XCTAssertEqual(hub.commands.count, 1, "only the one that fits went out")
    }

    func testPayloadLimitCoversBothDirections() {
        let limits = LinkLimits(maxPayload: 8)
        let set = LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: 1, payload: Data(count: 9))
        let get = LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: 1, wLength: 9)
        let fits = LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: 1, wLength: 8)
        XCTAssertTrue(LinkClient.exceedsPayloadLimit(set, limits))
        XCTAssertTrue(LinkClient.exceedsPayloadLimit(get, limits))
        XCTAssertFalse(LinkClient.exceedsPayloadLimit(fits, limits))
        XCTAssertFalse(LinkClient.exceedsPayloadLimit(set, nil), "no limit advertised, none applied")
    }

    /// A ready, open-access session on a hub that holds every command until
    /// the test answers it, with `max_inflight` 1.
    private func heldCommandSession(name: String) throws
        -> (hub: ScriptedLinkHub, client: LinkClient, held: () -> [(ScriptedLinkHub.Peer, LinkCmdRequest)]) {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none", limits: ["max_inflight": 1]))
        hub.reply = Self.standardReply(devices: [Self.device0])
        var held: [(ScriptedLinkHub.Peer, LinkCmdRequest)] = []
        let lock = NSLock()
        hub.onCommand = { peer, request in lock.lock(); held.append((peer, request)); lock.unlock() }
        let client = makeClient()
        client.connect(to: hub.url, clientName: name, token: nil)
        wait { client.state == .ready }
        return (hub, client, { lock.lock(); defer { lock.unlock() }; return held })
    }

    private func levelsRequest(_ value: UInt16) -> LinkCmdRequest {
        LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                       wValue: value, wIndex: VC.MEAS.LEVELS.usbIndex, wLength: 4)
    }

    private func volumeWrite(_ byte: UInt8, address: UInt16 = 0) -> LinkCmdRequest {
        LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: VC.ROUTE.MASTER_VOLUME.number,
                       wValue: address, wIndex: VC.ROUTE.MASTER_VOLUME.usbIndex, payload: Data([0, 0, 0, byte]))
    }

    /// Time waiting for a slot does not count against a command: its timeout
    /// starts when it is sent.
    func testAQueuedCommandsTimeoutStartsWhenItIsSent() throws {
        let (hub, client, held) = try heldCommandSession(name: "Timer")
        client.commandTimeout = 0.6
        var first: LinkStatus?
        var second: LinkStatus?
        client.command(levelsRequest(1)) { first = $0.status }
        client.command(levelsRequest(2)) { second = $0.status }
        wait { first != nil }
        XCTAssertEqual(first, .timeout, "the hub never answered the first")
        wait { hub.commands.count == 2 }   // its slot freed, the second goes out
        pause(0.3)
        XCTAssertNil(second, "0.9 s since it was issued, but only 0.3 s since it was sent")
        let (peer, request) = try XCTUnwrap(held().last)
        peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok, payload: Data([1, 2, 3, 4]))))
        wait { second != nil }
        XCTAssertEqual(second, .ok)
    }

    /// A write still waiting for a slot gives way to a newer write to the
    /// same command and address; the older one is answered with the newer
    /// one's status.  Writes elsewhere, and payload-less actions, all go.
    func testANewerWriteReplacesAQueuedOneToTheSameAddress() throws {
        let (hub, client, held) = try heldCommandSession(name: "Drag")
        var statuses: [String: LinkStatus] = [:]
        client.command(levelsRequest(0)) { statuses["get"] = $0.status }          // holds the slot
        client.command(volumeWrite(1)) { statuses["v1"] = $0.status }
        client.command(volumeWrite(2)) { statuses["v2"] = $0.status }
        client.command(volumeWrite(3, address: 1)) { statuses["other"] = $0.status }
        let action = LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: VC.STORE.PRESET_SAVE.number,
                                    wValue: 0, wIndex: VC.STORE.PRESET_SAVE.usbIndex)
        client.command(action) { statuses["save1"] = $0.status }
        client.command(action) { statuses["save2"] = $0.status }
        wait { hub.commands.count == 1 }

        // Answer everything as it arrives from here on.
        for expected in 2...5 {
            let (peer, request) = try XCTUnwrap(held().last)
            peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok, payload: Data([1, 2, 3, 4]))))
            wait { hub.commands.count == expected }
        }
        let (peer, request) = try XCTUnwrap(held().last)
        peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: request.tag, status: .ok)))
        wait { statuses.count == 6 }
        pause(0.2)

        let writes = hub.commands.filter { $0.commandID == VC.ROUTE.MASTER_VOLUME.id }
        XCTAssertEqual(writes.map { $0.payload.last }, [2, 3], "the superseded value never went out")
        XCTAssertEqual(hub.commands.filter { $0.commandID == VC.STORE.PRESET_SAVE.id }.count, 2,
                       "actions are never merged")
        XCTAssertEqual(statuses["v1"], .ok, "answered with the newer write's status")
        XCTAssertEqual(statuses.values.filter { $0 == .ok }.count, 6)
        XCTAssertEqual(client.commandsInFlight, 0)
    }

    /// An answer for a tag that is still queued (a confused hub) takes it off
    /// the queue: it is never sent afterwards and the count stays right.
    func testAnAnswerForAQueuedTagRemovesItFromTheQueue() throws {
        let (hub, client, held) = try heldCommandSession(name: "Confused")
        var answers: [UInt16: LinkStatus] = [:]
        client.command(levelsRequest(1)) { answers[1] = $0.status }
        client.command(levelsRequest(2)) { answers[2] = $0.status }
        wait { hub.commands.count == 1 }
        let (peer, sent) = try XCTUnwrap(held().first)
        let queuedTag = sent.tag &+ 1
        peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: queuedTag, status: .ok, payload: Data([9, 9, 9, 9]))))
        wait { answers[2] != nil }
        XCTAssertEqual(client.commandsInFlight, 1, "the first is still out")

        peer.sendFrame(.cmdResponse(LinkCmdResponse(tag: sent.tag, status: .ok, payload: Data([1, 2, 3, 4]))))
        wait { answers[1] != nil }
        pause(0.2)
        XCTAssertEqual(hub.commands.count, 1, "the answered command was never sent")
        XCTAssertEqual(client.commandsInFlight, 0)
    }

    // MARK: - Notification gaps (spec 8.3)

    private func notify(tag: UInt16, handle: UInt8, seq: UInt8) -> LinkFrame {
        .notify(LinkNotifyFrame(tag: tag, handle: handle, origin: 0,
                                packet: makeParamChangedPacket(source: 4, seq: seq)))
    }

    /// A gap in the Link tags re-reads every device; a gap in one device's
    /// firmware `seq` re-reads that device; consecutive numbers re-read none.
    func testSequenceGapsTriggerARereadLikeResync() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = Self.standardReply(devices: [Self.device0, Self.device1])
        let client = makeClient()
        var resyncs: [LinkResyncFrame] = []
        var notified: [UInt16] = []
        client.onResync = { resyncs.append($0) }
        client.onNotify = { notified.append($0.tag) }
        client.connect(to: hub.url, clientName: "Gaps", token: nil)
        wait { client.state == .ready && client.devices.count == 2 }
        let peer = try XCTUnwrap(hub.peers.first)

        peer.sendFrame(notify(tag: 40, handle: 0, seq: 10))   // baseline
        peer.sendFrame(notify(tag: 41, handle: 0, seq: 11))
        peer.sendFrame(notify(tag: 42, handle: 1, seq: 200))  // device 1's own baseline
        wait { notified.count == 3 }
        XCTAssertTrue(resyncs.isEmpty, "no gap, no re-read")

        peer.sendFrame(notify(tag: 44, handle: 0, seq: 12))   // tag 43 missed
        wait { notified.count == 4 }
        XCTAssertEqual(Set(resyncs.map { $0.handle }), [0, 1], "a tag gap could be any device's")
        XCTAssertTrue(resyncs.allSatisfy { $0.reason == 0 })

        resyncs.removeAll()
        peer.sendFrame(notify(tag: 45, handle: 0, seq: 14))   // firmware seq 13 missed
        peer.sendFrame(notify(tag: 46, handle: 1, seq: 201))
        peer.sendFrame(notify(tag: 47, handle: 1, seq: 202))
        wait { notified.count == 7 }
        XCTAssertEqual(resyncs.map { $0.handle }, [0], "only the device whose seq jumped")

        // The tag wraps at 16 bits and the firmware seq at 8 without a gap.
        resyncs.removeAll()
        peer.sendFrame(notify(tag: 0xFFFF, handle: 1, seq: 255))  // tag gap: re-reads both
        wait { notified.count == 8 }
        resyncs.removeAll()
        peer.sendFrame(notify(tag: 0, handle: 1, seq: 0))
        wait { notified.count == 9 }
        XCTAssertTrue(resyncs.isEmpty, "wrap-around is not a gap")
    }

    /// The macOS hub opens a session at hello and another on the courtesy
    /// auth.pair, whose NOTIFY tags start again: no re-read for that.
    func testTagsRestartingWhenTheSessionIsReadyAreNoGap() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = { [unowned self] peer, request in
            switch request["t"] as? String {
            case "auth.pair":
                peer.sendFrame(self.notify(tag: 7, handle: 0, seq: 9))   // on the hello's session
                return ["session": 5, "role": "admin"]
            case "device.list": return ["devices": [Self.device0]]
            default: return [:]
            }
        }
        let client = makeClient()
        var resyncs: [LinkResyncFrame] = []
        var notified = 0
        client.onResync = { resyncs.append($0) }
        client.onNotify = { _ in notified += 1 }
        client.connect(to: hub.url, clientName: "Restart", token: nil)
        wait { client.state == .ready && client.devices.count == 1 && notified == 1 }
        try XCTUnwrap(hub.peers.first).sendFrame(notify(tag: 0, handle: 0, seq: 1))
        wait { notified == 2 }
        XCTAssertTrue(resyncs.isEmpty, "a new session's numbering is not a gap")
    }

    /// After a RESYNC (a reattached device restarts its `seq`) the next
    /// packet is a fresh baseline, not a second re-read.
    func testAResyncResetsTheDevicesSequence() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = Self.standardReply(devices: [Self.device0])
        let client = makeClient()
        var resyncs: [LinkResyncFrame] = []
        var notified = 0
        client.onResync = { resyncs.append($0) }
        client.onNotify = { _ in notified += 1 }
        client.connect(to: hub.url, clientName: "Reattach", token: nil)
        wait { client.state == .ready && client.devices.count == 1 }
        let peer = try XCTUnwrap(hub.peers.first)
        peer.sendFrame(notify(tag: 0, handle: 0, seq: 120))
        peer.sendFrame(.resync(LinkResyncFrame(handle: 0, reason: 1)))
        peer.sendFrame(notify(tag: 1, handle: 0, seq: 1))   // the rebooted board's first
        wait { notified == 2 && !resyncs.isEmpty }
        pause(0.1)
        XCTAssertEqual(resyncs, [LinkResyncFrame(handle: 0, reason: 1)], "only the hub's own RESYNC")
    }

    /// The re-read reaches the view model as the bulk invalidation it already
    /// handles, ahead of the packet that revealed the gap.
    func testNetworkTransportTurnsAGapIntoABulkReread() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
        hub.reply = Self.standardReply(devices: [Self.device0])
        let client = makeClient()
        let transport = NetworkTransport(client: client, hubID: "hub-scripted", hubName: "Scripted",
                                         tokens: LinkTokenStore(service: "t-\(UUID())"), clientName: "T")
        var events: [UInt8] = []
        let token = transport.addNotificationObserver { events.append($0.packet[1]) }
        defer { token.cancel() }
        transport.bind(serial: "AAAA")
        transport.connect(to: hub.url)
        wait { transport.isConnected }
        let peer = try XCTUnwrap(hub.peers.first)
        peer.sendFrame(notify(tag: 1, handle: 0, seq: 1))
        peer.sendFrame(notify(tag: 2, handle: 0, seq: 3))
        wait { events.count == 3 }
        XCTAssertEqual(events, [0x02, 0x03, 0x02], "PARAM_CHANGED, BULK_INVALIDATED, PARAM_CHANGED")
        transport.disconnect()
    }

    // MARK: - Keepalive (spec 4)

    func testAnUnansweredPingFailsTheSession() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"), answersPings: false)
        hub.reply = Self.standardReply()
        let client = makeClient()
        client.pingInterval = 0.3
        client.pongTimeout = 0.3
        client.connect(to: hub.url, clientName: "Silent", token: nil)
        wait { client.state == .ready }
        wait(3) { if case .failed = client.state { return true }; return false }
        XCTAssertGreaterThan(hub.pings, 0, "the hub saw the pings it left unanswered")
        XCTAssertNil(client.lastCloseCode, "a lost hub, not a close: the transport reconnects")
    }

    func testAnsweredPingsKeepTheSession() throws {
        let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"), answersPings: true)
        hub.reply = Self.standardReply()
        let client = makeClient()
        client.pingInterval = 0.2
        client.pongTimeout = 0.3
        client.connect(to: hub.url, clientName: "Chatty", token: nil)
        wait { client.state == .ready }
        pause(1.0)
        XCTAssertEqual(client.state, .ready)
    }

    // MARK: - Close codes (spec 5)

    /// 1013 is left to `testCloseDispositionFollowsTheSpec`: Network.framework,
    /// which the scripted hub is built on, cannot send it.
    func testCloseCodesAreReported() throws {
        for code: UInt16 in [1000, 1001, 1011, 4000, 4001, 4002, 4003] {
            let hub = try makeHub(ScriptedLinkHub.helloObject(auth: "none"))
            hub.reply = Self.standardReply()
            let client = makeClient()
            client.connect(to: hub.url, clientName: "Closed", token: nil)
            wait { client.state == .ready }
            try XCTUnwrap(hub.peers.first).close(code: code)
            wait { if case .failed = client.state { return true }; return false }
            XCTAssertEqual(client.lastCloseCode, Int(code))
        }
    }

    func testCloseDispositionFollowsTheSpec() {
        XCTAssertEqual(LinkCloseDisposition(closeCode: nil), .reconnect)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 1001), .reconnect)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 1011), .reconnect)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 1013), .reconnect)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 4003), .reconnect)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 1000), .final)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 4000), .final)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 4001), .authEnded)
        XCTAssertEqual(LinkCloseDisposition(closeCode: 4002), .revoked)
    }
}
