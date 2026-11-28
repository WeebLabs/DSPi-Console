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
        let marked = expectation(for: NSPredicate { _, _ in
            browser.hubs.first { $0.host == "127.0.0.1" }?.isSelf == true
        }, evaluatedWith: nil)
        wait(for: [marked], timeout: 2)
        XCTAssertEqual(browser.hubs.first { $0.host == "10.0.0.9" }?.isSelf, false)
    }

    // MARK: - Manual entry (spec 3.3)

    private func waitUntil(_ condition: @escaping () -> Bool) {
        let e = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        wait(for: [e], timeout: 2)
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
