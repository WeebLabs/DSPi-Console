//
//  WiFiTokenStoreTests.swift
//  DSPi ConsoleTests
//
//  Keychain round trips under a test-only service name, deleted in tearDown.
//

import XCTest
@testable import DSPi_Console

final class WiFiTokenStoreTests: XCTestCase {
    private var store: WiFiTokenStore!
    private let serialA = "0123456789ABCDEF"
    private let serialB = "FEDCBA9876543210"

    override func setUp() {
        super.setUp()
        store = WiFiTokenStore(service: "com.weeblabs.dspi-console.tests.wifi-token.\(UUID().uuidString)")
    }

    override func tearDown() {
        store.removeToken(forSerial: serialA)
        store.removeToken(forSerial: serialB)
        store = nil
        super.tearDown()
    }

    func testRoundTrip() {
        let token = store.makeToken()
        XCTAssertTrue(store.store(token, forSerial: serialA))
        XCTAssertTrue(store.hasToken(forSerial: serialA))
        XCTAssertEqual(store.token(forSerial: serialA), token)
    }

    func testReplaceKeepsOneItem() {
        let first = store.makeToken(), second = store.makeToken()
        XCTAssertTrue(store.store(first, forSerial: serialA))
        XCTAssertTrue(store.store(second, forSerial: serialA))
        XCTAssertEqual(store.token(forSerial: serialA), second)
    }

    func testTokensAreEightBytesDistinctAndNeverAllZero() {
        var seen = Set<Data>()
        for _ in 0..<200 {
            let t = store.makeToken()
            XCTAssertEqual(t.count, 8)
            XCTAssertFalse(t.allSatisfy { $0 == 0 })
            seen.insert(t)
        }
        XCTAssertEqual(seen.count, 200)
    }

    func testRemove() {
        store.store(store.makeToken(), forSerial: serialA)
        store.removeToken(forSerial: serialA)
        XCTAssertFalse(store.hasToken(forSerial: serialA))
        XCTAssertNil(store.token(forSerial: serialA))
    }

    func testKeyedBySerial() {
        let a = store.makeToken(), b = store.makeToken()
        store.store(a, forSerial: serialA)
        store.store(b, forSerial: serialB)
        XCTAssertEqual(store.token(forSerial: serialA), a)
        XCTAssertEqual(store.token(forSerial: serialB), b)
        store.removeToken(forSerial: serialA)
        XCTAssertEqual(store.token(forSerial: serialB), b)
    }

    func testRejectsWrongLength() {
        XCTAssertFalse(store.store(Data([1, 2, 3]), forSerial: serialA))
        XCTAssertFalse(store.hasToken(forSerial: serialA))
    }

    func testSavedStateRestoresAndHidesTheToken() {
        let a = store.makeToken()
        store.store(a, forSerial: serialA)
        let saved = store.saveState(forSerial: serialA)
        store.store(store.makeToken(), forSerial: serialA)
        store.restore(saved)
        XCTAssertEqual(store.token(forSerial: serialA), a)
        let hex = a.map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(String(describing: saved).contains(hex))
        XCTAssertFalse(String(reflecting: saved).contains(hex))

        let empty = store.saveState(forSerial: serialB)
        store.store(store.makeToken(), forSerial: serialB)
        store.restore(empty)
        XCTAssertFalse(store.hasToken(forSerial: serialB))
    }

    func testOtherServiceDoesNotSeeTheToken() {
        store.store(store.makeToken(), forSerial: serialA)
        let other = WiFiTokenStore(service: "com.weeblabs.dspi-console.tests.wifi-token.\(UUID().uuidString)")
        XCTAssertFalse(other.hasToken(forSerial: serialA))
    }
}
