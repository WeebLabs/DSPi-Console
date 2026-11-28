//
//  HubBrowserSelfTests.swift
//  DSPi ConsoleTests
//
//  This Console's own hub is not an "other" hub: Bonjour returns our own
//  advertisement, and a typed address can point back at this Mac.
//

import XCTest
import Network
@testable import DSPi_Console

@MainActor
final class HubBrowserSelfTests: XCTestCase {

    private let ownID = "94146af2-2bc6-4bca-bb14-6bd911812737"

    private func txt(_ hid: String) -> NWTXTRecord {
        NWTXTRecord(["hid": hid, "kind": "console", "auth": "none", "n": "0"])
    }

    private func endpoint(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: .ipv4(IPv4Address("192.168.1.20")!), port: NWEndpoint.Port(rawValue: port)!)
    }

    func testOwnAdvertisementIsNotListed() {
        let browser = HubBrowser(ownHubID: ownID.uppercased())
        browser.ingest([(name: "This Mac", txt: txt(ownID), endpoint: endpoint(11915)),
                        (name: "Studio", txt: txt("other-hub"), endpoint: endpoint(11916))])
        XCTAssertEqual(browser.hubs.map { $0.name }, ["Studio"])
    }

    func testOwnHubLaterRecognisedIsDropped() {
        let browser = HubBrowser(ownHubID: nil)
        browser.ingest([(name: "This Mac", txt: txt(ownID), endpoint: endpoint(11915))])
        XCTAssertEqual(browser.hubs.count, 1, "without an own id every hub is someone else's")

        let filtering = HubBrowser(ownHubID: ownID)
        filtering.ingest([(name: "This Mac", txt: txt("not-yet"), endpoint: endpoint(11915))])
        XCTAssertEqual(filtering.hubs.count, 1)
        filtering.ingest([(name: "This Mac", txt: txt(ownID), endpoint: endpoint(11915))])
        XCTAssertTrue(filtering.hubs.isEmpty, "a listed hub that turns out to be ours goes")
    }

    func testManualAddressOfThisMacIsMarkedSelf() {
        var asked: [URL] = []
        let own = ownID
        let browser = HubBrowser(ownHubID: ownID) { url, done in
            asked.append(url)
            done(url.host == "127.0.0.1" ? Data(#"{"hub":{"id":"\#(own)","name":"Me"}}"#.utf8) : nil)
        }
        browser.addManual("127.0.0.1")
        browser.addManual("10.0.0.9:12000")
        XCTAssertEqual(asked.map { $0.absoluteString },
                       ["http://127.0.0.1:11915/dspi/v1/info", "http://10.0.0.9:12000/dspi/v1/info"])
        waitUntil { browser.hubs.first { $0.host == "127.0.0.1" }?.isSelf == true }
        XCTAssertEqual(browser.hubs.first { $0.host == "10.0.0.9" }?.isSelf, false)
    }

    // MARK: - Manual entry (spec 3.3)

    /// Spins the main run loop; an NSPredicate expectation polls only once a
    /// second, which left little of a short timeout.
    private func waitUntil(_ timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition never held", file: file, line: line) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// However often the connection to a down hub fails, its info endpoint
    /// is asked by one backoff chain: a refresh restarts that chain rather
    /// than adding one.
    func testRefreshingADownManualHubKeepsOneRetryChain() {
        var asks = 0
        let browser = HubBrowser(ownHubID: nil, fetchInfo: { _, done in asks += 1; done(nil) })
        browser.infoRetryBase = 0.3
        browser.addManual("10.0.0.7")
        waitUntil { browser.pendingInfoRetries == 1 }
        let id = browser.hubs[0].id
        for _ in 0..<5 {
            browser.refreshAddress(ofHub: id)
            waitUntil { browser.pendingInfoRetries == 1 }
        }
        XCTAssertEqual(asks, 6, "each refresh asks once, now")
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        XCTAssertEqual(asks, 7, "then one retry, not one per refresh")
        XCTAssertEqual(browser.pendingInfoRetries, 1)

        browser.removeManual(browser.hubs[0])
        XCTAssertEqual(browser.pendingInfoRetries, 0, "a removed entry is not asked again")
    }

    /// A typed address takes the hub's own id, name and WebSocket URL from the
    /// info endpoint, so its token is keyed by `hid` and its devices list.
    func testManualEntryTakesItsIdentityAndURLFromTheInfoEndpoint() {
        let doc = #"""
        {"proto":{"major":1,"minor":3},"hub":{"id":"abc-123","name":"Kitchen","kind":"bridge","version":"1"},
         "auth":"none","tls":false,"ws":"/dspi/v1/alt",
         "devices":[{"serial":"E46058388B1A2E2C","name":"Living room"},{"name":"no serial"}]}
        """#
        let browser = HubBrowser(ownHubID: nil) { _, done in done(Data(doc.utf8)) }
        browser.addManual("10.0.0.9:12000")
        waitUntil { browser.hubs.first?.id == "abc-123" }
        let hub = browser.hubs[0]
        XCTAssertEqual(hub.name, "Kitchen")
        XCTAssertEqual(hub.kind, "bridge")
        XCTAssertEqual(hub.authMode, "none")
        XCTAssertEqual(hub.serials, ["E46058388B1A2E2C"])
        XCTAssertEqual(hub.webSocketURL?.absoluteString, "ws://10.0.0.9:12000/dspi/v1/alt")
        XCTAssertEqual(hub.infoURL?.absoluteString, "http://10.0.0.9:12000/dspi/v1/info")
        XCTAssertTrue(hub.isManual)

        browser.removeManual(hub)
        XCTAssertTrue(browser.hubs.isEmpty, "removed by address, whatever its id became")
    }

    func testManualEntryFollowsTheInfoEndpointsTLS() {
        let doc = #"{"hub":{"id":"tls-hub","name":"Secure"},"auth":"pin","tls":true,"ws":"/dspi/v1"}"#
        let browser = HubBrowser(ownHubID: nil) { _, done in done(Data(doc.utf8)) }
        browser.addManual("hub.local")
        waitUntil { browser.hubs.first?.id == "tls-hub" }
        XCTAssertEqual(browser.hubs[0].webSocketURL?.absoluteString, "wss://hub.local:11915/dspi/v1")
        XCTAssertEqual(browser.hubs[0].infoURL?.absoluteString, "https://hub.local:11915/dspi/v1/info")
    }

    /// A hub that is down when added is asked again until it answers.
    func testManualEntryIsAskedAgainWhenTheHubWasDown() {
        var asks = 0
        let browser = HubBrowser(ownHubID: nil) { _, done in
            asks += 1
            done(asks < 3 ? nil : Data(#"{"hub":{"id":"late-hub","name":"Late"}}"#.utf8))
        }
        browser.infoRetryBase = 0.05
        browser.addManual("10.0.0.7")
        XCTAssertTrue(browser.hubs[0].id.hasPrefix("manual:"), "a stand-in until the hub answers")
        waitUntil { browser.hubs.first?.id == "late-hub" }
        XCTAssertEqual(asks, 3)
    }
}
