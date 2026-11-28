//
//  LinkClientProtocol.swift
//  DSPi Console
//
//  What a DSPi Link client connection offers the rest of the app: one hub,
//  one WebSocket, the protocol's session lifecycle, and the command,
//  notification and poll channels.  NetworkTransport builds on this; the
//  concrete LinkClient (WebSocket over URLSession) implements it.  Fixed here
//  so the two can be written and tested independently.  See spec sections
//  5, 7 and 8.
//

import Foundation
import Combine

enum LinkClientState: Equatable {
    case disconnected
    case connecting
    /// The hub answered hello and wants authentication.  `needsPairing` is
    /// true when the client holds no token for this hub (or the hub rejected
    /// it), so the UI must ask for a PIN.
    case awaitingAuth(needsPairing: Bool)
    case ready
    /// The hub closed the session (its code is `lastCloseCode`, spec 5), the
    /// socket failed, or the hub stopped answering keepalive pings.
    case failed(String)
}

enum LinkClientError: Error, Equatable {
    case notConnected
    case unauthenticated
    case rejected(code: String, message: String?)   // an `err` reply
    case timeout
    case protocolError(String)
}

/// What a hub's close code asks the client to do next (spec 5).
enum LinkCloseDisposition: Equatable {
    /// Come back with backoff: a lost socket, a keepalive failure (1001,
    /// 1011, 1013), the hub shutting down (4003), or a code this build does
    /// not know.
    case reconnect
    /// Do not come back on its own: a normal close (1000) or a protocol
    /// error (4000), which the same client would only repeat.
    case final
    /// The hub's auth deadline passed, or its failure limit (4001).  Not
    /// retried blindly; a PIN the user is still typing reopens the session.
    case authEnded
    /// The token was revoked (4002): forget it and ask to pair again.
    case revoked

    init(closeCode code: Int?) {
        switch code {
        case 1000, 4000: self = .final
        case 4001:       self = .authEnded
        case 4002:       self = .revoked
        default:         self = .reconnect
        }
    }
}

/// What the pairing prompt needs to word itself (spec 6.2).
struct LinkPairingRequest: Equatable {
    let hubName: String
    let pinSource: LinkPinSource
}

/// One connection to one hub.  All callbacks and publishers deliver on the
/// main thread.  Requests may be issued from any thread.
protocol LinkClientProtocol: AnyObject {
    var state: LinkClientState { get }
    var statePublisher: AnyPublisher<LinkClientState, Never> { get }

    /// From the hub's hello, once received.
    var hubInfo: LinkHubInfo? { get }
    /// The spec version the hub's hello announced; nil before hello.
    var hubProto: LinkProtoVersion? { get }
    var capabilities: [String] { get }
    var limits: LinkLimits? { get }
    /// Where a `pin` hub's PIN comes from; `.window` until hello says otherwise.
    var pinSource: LinkPinSource { get }
    /// The close code of the hub's last close, when the session failed with
    /// one; nil for a lost socket or a missed keepalive.  Reset on connect.
    var lastCloseCode: Int? { get }

    /// From the auth ok: this connection's session id (0 until ready, and 0
    /// on an open-access hub that would not name it) and role.
    var sessionID: LinkSessionID { get }
    var role: LinkRole? { get }

    /// The hub's device inventory, kept current from device.added/changed/
    /// removed events after the initial device.list.
    var devices: [LinkDeviceInfo] { get }
    var devicesPublisher: AnyPublisher<[LinkDeviceInfo], Never> { get }

    /// Open the socket, send hello, and authenticate with the token
    /// `tokenForHub` returns for the hub id the hello reports (spec 6.2): a
    /// token is keyed by hub, so a different hub answering at this address is
    /// never offered another's.  With no token, or a rejected one, the state
    /// settles on `.awaitingAuth(needsPairing: true)` and the caller pairs.
    func connect(to url: URL, clientName: String, tokenForHub: @escaping (String) -> String?)

    /// Pair with the PIN the hub is showing.  On success the returned token
    /// is what to store for next time, and the state becomes `.ready`.
    func pair(pin: String, clientName: String, role: LinkRole,
              completion: @escaping (Result<String, LinkClientError>) -> Void)

    func disconnect()

    /// Tunnel one vendor command.  The tag is assigned by the client; the
    /// caller's `tag` field is ignored.
    func command(_ request: LinkCmdRequest, completion: @escaping (LinkCmdResponse) -> Void)

    func snapshot(handle: UInt8,
                  completion: @escaping (Result<LinkSnapshotBody, LinkClientError>) -> Void)

    func subscribePolls(handle: UInt8, polls: [LinkPollSpec],
                        completion: @escaping (Result<[LinkPollGrant], LinkClientError>) -> Void)
    func unsubscribePolls(handle: UInt8, slots: [Int])

    func acquireLock(handle: UInt8, reason: String?, timeoutMs: Int?,
                     completion: @escaping (Result<Void, LinkClientError>) -> Void)
    func releaseLock(handle: UInt8)

    /// Data-plane pushes from the hub.
    var onNotify: ((LinkNotifyFrame) -> Void)? { get set }
    var onPoll: ((LinkPollFrame) -> Void)? { get set }
    var onResync: ((LinkResyncFrame) -> Void)? { get set }
}

extension LinkClientProtocol {
    /// Offer `token` to whichever hub answers.  For tests and tools that
    /// already know which hub is at the address.
    func connect(to url: URL, clientName: String, token: String?) {
        connect(to: url, clientName: clientName, tokenForHub: { _ in token })
    }
}
